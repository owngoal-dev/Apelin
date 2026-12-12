#!/usr/bin/env python3
"""Drive Apelin on a vphone or jailbroken device over SSH.

Target (first match wins): --machine/VPHONE, --host/VPHONE_HOST (port 22),
DEVICE_HOST (DEVICE_PORT, default 2333), or the sole running vphone.
DEVICE_USER (mobile) and DEVICE_PASSWORD (alpine; empty for SSH keys) log in.
"""
from __future__ import annotations

import argparse, base64, contextlib, datetime, itertools, json, os, plistlib
import re, shlex, shutil, socket, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONSOLE = ROOT / 'Documents' / 'Console'
SCRIPTS, DEMO, MANIFEST = CONSOLE / 'scripts', CONSOLE / 'demo', CONSOLE / 'device-harness.json'
PACKAGES, RESULTS, PACKAGING = ROOT / 'build' / 'Packages', ROOT / 'build' / 'Device', ROOT / 'Packaging'
LAUNCHPAD = Path('/Applications/vphone-launchpad.app/Contents/MacOS/vphone-launchpad-cli')
BUNDLE_ID, APP_GROUP, APP_PROCESS, WIDGET_APPEX = 'wiki.qaq.apelin', 'group.wiki.qaq.apelin', 'Apelin', 'ApelinWidgets.appex'
CRASH_PREFIXES = ('Apelin', 'apelind', 'apelin-', 'panic-')
REMOTE_PATH = 'PATH="$PATH:/var/jb/usr/bin:/var/jb/usr/sbin:/var/jb/bin:/var/jb/sbin:/usr/bin:/usr/sbin:/bin:/sbin"'
CONTROL_DIR = Path('/private/tmp') / f'apelin-device-ssh-{os.getuid()}'
SSH_BASE_OPTS = (
    '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null', '-o', 'LogLevel=ERROR',
    '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=10',
    '-o', 'ControlMaster=auto', '-o', f'ControlPath={CONTROL_DIR}/%C', '-o', 'ControlPersist=300',
)
SSH_PASS_OPTS = ('-o', 'PubkeyAuthentication=no', '-o', 'PreferredAuthentications=keyboard-interactive,password', '-o', 'NumberOfPasswordPrompts=1')
ACTIONS, DEFAULT_TIMEOUT = ('killSessionHost', 'killApp'), 900
SCRIPT_KEYS = {'needs', 'before', 'during', 'verify', 'after', 'expectOutput', 'timeout', 'manual', 'note'}
APP_REQUIRED_TRUE = (
    'wiki.qaq.apelin.client', 'platform-application', 'com.apple.private.security.no-sandbox',
    'com.apple.private.security.storage.AppBundles', 'com.apple.private.security.storage.AppDataContainers',
)
APP_FORBIDDEN = (
    'com.apple.private.security.no-container', 'wiki.qaq.irisin.client',
    'com.apple.private.security.container-required', 'com.apple.private.skip-library-validation',
)
WIDGET_FORBIDDEN = APP_FORBIDDEN + APP_REQUIRED_TRUE + (
    'com.apple.security.exception.mach-lookup.global-name', 'com.apple.security.iokit-user-client-class',
)


class HarnessError(Exception):
    """A problem with the target or the harness itself, not a test result."""


# MARK: Output

class Style:
    enabled = sys.stdout.isatty() and os.environ.get('NO_COLOR') is None
    @classmethod
    def wrap(cls, code, text): return f'\033[{code}m{text}\033[0m' if cls.enabled else text
    ok, bad, warn, dim, bold = (classmethod(lambda cls, s, c=c: cls.wrap(c, s)) for c in ('32', '31', '33', '2', '1'))

def status_colour(status): return {'PASS': Style.ok, 'SKIP': Style.warn}.get(status, Style.bad)
def say(text=''): print(text, flush=True)
def note(text): print(Style.dim(text), flush=True)
def warn(text): print(Style.warn(f'warning: {text}'), file=sys.stderr, flush=True)
def seconds(v): return f'{v * 1000:.0f} ms' if v < 1 else (f'{v:.1f} s' if v < 120 else f'{int(v // 60)} min {int(v % 60)} s')

def compact(value, limit=160):
    text = json.dumps(value, separators=(',', ':'), ensure_ascii=False)
    return text if len(text) <= limit else text[:limit - 1] + '…'


# MARK: Debian versions (dpkg verrevcmp)

def compare_versions(left, right):
    def split(v):
        e, _, r = v.partition(':') if ':' in v else ('0', '', v)
        u, _, rev = r.rpartition('-') if '-' in r else (r, '', '0')
        return int(e or 0), u, rev
    def order(c):
        return 0 if not c else -1 if c == '~' else (ord(c) if c.isascii() and c.isalpha() else ord(c) + 256)
    def cmp_part(a, b):
        for (na, da), (nb, db) in itertools.zip_longest(re.findall(r'(\D*)(\d*)', a), re.findall(r'(\D*)(\d*)', b), fillvalue=('', '')):
            for ca, cb in itertools.zip_longest(na, nb, fillvalue=''):
                if ca != cb:
                    return order(ca) - order(cb)
            if (diff := int(da or 0) - int(db or 0)):
                return diff
        return 0
    a, b = split(left), split(right)
    return (a[0] - b[0]) or cmp_part(a[1], b[1]) or cmp_part(a[2], b[2])


# MARK: Manifest & lint

NEED = re.compile(r'^(!?)(package):([A-Za-z0-9.+-]+?)(?:(>=|<=|>>|<<|=)(\S+))?$|^(!?)(toolchain|installed-toolchain|toolchain-in-use|sdk|sdk-source)$|^(project):(.+)$')
VERSION_OPS = {'>=': lambda c: c >= 0, '<=': lambda c: c <= 0, '>>': lambda c: c > 0, '<<': lambda c: c < 0, '=': lambda c: c == 0}

def load_manifest(): return json.loads(MANIFEST.read_text())
def script_names(): return sorted(p.stem for p in SCRIPTS.glob('*.json'))
def step_index(steps, label): return next((i for i, s in enumerate(steps) if s.get('label') == label), None)

def resolve_script(name):
    p = Path(name)
    if p.suffix == '.json' and p.exists(): return p.resolve()
    for folder in (SCRIPTS, DEMO):
        if (cand := folder / (name if name.endswith('.json') else f'{name}.json')).exists(): return cand
    raise HarnessError(f'no script named {name} in Documents/Console/scripts/ or demo/, and no such file')

def read_script(path):
    script = json.loads(path.read_text())
    return script, (script if isinstance(script, list) else script.get('steps', []))

def parse_need(text):
    if not (m := NEED.match(text)): raise HarnessError(f'cannot read the need "{text}"')
    if m.group(2): return {'kind': 'package', 'negated': bool(m.group(1)), 'id': m.group(3), 'op': m.group(4), 'version': m.group(5)}
    if m.group(7): return {'kind': m.group(7), 'negated': bool(m.group(6))}
    return {'kind': 'project', 'negated': False, 'name': m.group(9)}

def need_met(need, facts):
    kind = need['kind']
    if kind == 'package':
        ver = facts['packages'].get(need['id'])
        return False if ver is None else (True if not need['op'] else VERSION_OPS[need['op']](compare_versions(ver, need['version'])))
    checks = {
        'toolchain': bool(facts['toolchains']), 'installed-toolchain': any(t.get('installationID') for t in facts['toolchains']),
        'toolchain-in-use': bool(facts['toolchainProjects']), 'sdk': bool(facts['sdks']), 'sdk-source': bool(facts['sdks']) or 'iPhoneOS.sdk' in facts['inbox'],
        'project': need.get('name') in facts['projects'],
    }
    if kind not in checks: raise HarnessError(f'unknown need {kind}')
    return checks[kind]

def unmet_needs(needs, facts):
    return [t for t in needs if need_met(n := parse_need(t), facts) != (not n['negated'])]

def action_problem(action):
    if not isinstance(action, dict) or len(action) not in (1, 2): return f'cannot read {compact(action)}'
    if 'root' in action or 'mobile' in action: return None if len(action) == 1 else f'cannot read {compact(action)}'
    if 'push' in action:
        if set(action) != {'push', 'to'}: return 'push takes "push" (a repository path) and "to" (a path in the data folder)'
        return None if (ROOT / action['push']).is_file() else f'{action["push"]} does not exist'
    if 'removeProject' in action:
        n = action['removeProject']
        return None if n and '/' not in n and n not in ('.', '..') else f'not a project name: {n}'
    if 'stageSDK' in action: return None if '/' not in action['stageSDK'] else 'stageSDK names a folder in the inbox'
    return f'unknown action {compact(action)}'

def lint(manifest=None):
    manifest = manifest or load_manifest()
    entries, suites, names = manifest.get('scripts', {}), manifest.get('suites', {}), script_names()
    problems = [f'scripts/{n}.json has no entry in device-harness.json ▸ scripts' for n in names if n not in entries]
    for name, entry in entries.items():
        if name not in names:
            problems.append(f'device-harness.json names {name}, which scripts/ does not have'); continue
        if (unknown := set(entry) - SCRIPT_KEYS): problems.append(f'{name}: unknown keys {sorted(unknown)}')
        _, steps = read_script(SCRIPTS / f'{name}.json')
        for need in entry.get('needs', []):
            try: parse_need(need)
            except HarnessError as err: problems.append(f'{name}: {err}')
        for phase in ('before', 'verify', 'after'):
            problems.extend(f'{name} ▸ {phase}: {p}' for a in entry.get(phase, []) if (p := action_problem(a)))
        for hook in entry.get('during', []):
            when = hook.get('when', {})
            if len(when) != 1 or next(iter(when)) not in ('start', 'result', 'task'):
                problems.append(f'{name} ▸ during: "when" is one of start, result or task, naming a step label')
            elif step_index(steps, next(iter(when.values()))) is None:
                problems.append(f'{name} ▸ during: no step labelled {next(iter(when.values()))}')
            if hook.get('do') not in ACTIONS: problems.append(f'{name} ▸ during: "do" is one of {", ".join(ACTIONS)}')
        for exp in entry.get('expectOutput', []):
            if 'step' in exp and step_index(steps, exp['step']) is None:
                problems.append(f'{name} ▸ expectOutput: no step labelled {exp["step"]}')
            if not (('event' in exp) ^ ('line' in exp)):
                problems.append(f'{name} ▸ expectOutput: each holds an "event" (with "step") or a "line" (with "min")')
    regression = set(suites.get('regression', []))
    for suite, members in suites.items():
        for m in members:
            if m not in entries: problems.append(f'suite {suite} names {m}, which has no entry')
            elif entries[m].get('manual'): problems.append(f'suite {suite} names {m}, which is manual')
    problems.extend(f'{n} is not manual and not in the regression suite' for n, e in entries.items() if not e.get('manual') and n not in regression)
    return problems


# MARK: vphone-launchpad

def launchpad(*arguments, timeout=60):
    if not LAUNCHPAD.exists(): return None
    try:
        res = subprocess.run([str(LAUNCHPAD), *arguments], capture_output=True, text=True, timeout=timeout)
        return json.loads(res.stdout) if res.returncode == 0 else None
    except (subprocess.TimeoutExpired, json.JSONDecodeError):
        return None

def machines(): return listed if isinstance(listed := launchpad('vm', 'list'), list) else []

def guest_rpc(machine, method, parameters=None, timeout=60):
    reply = launchpad('guest', 'rpc', machine, method, *([json.dumps(parameters)] if parameters is not None else []), timeout=timeout)
    return reply.get('result') if isinstance(reply, dict) and reply.get('ok') else None

def machine_address(machine):
    addrs = [(iface != 'en0', addr) for e in (guest_rpc(machine, 'device.network') or {}).get('addresses', [])
             for iface, _, addr in [e.partition(' ')]
             if re.fullmatch(r'\d+\.\d+\.\d+\.\d+', addr) and not addr.startswith(('127.', '169.254.'))]
    return min(addrs)[1] if addrs else None


# MARK: Target

class Target:
    def __init__(self, label, host, port, user, password, machine=None):
        self.label, self.host, self.port = label, host, port
        self.user, self.password, self.machine, self.facts = user, password, machine, None

    @classmethod
    def resolve(cls, arguments):
        user, password = os.environ.get('DEVICE_USER') or 'mobile', os.environ.get('DEVICE_PASSWORD', 'alpine')
        if (machine := getattr(arguments, 'machine', None) or os.environ.get('VPHONE')): return cls.for_machine(machine, user, password)
        if (host := getattr(arguments, 'host', None) or os.environ.get('VPHONE_HOST')):
            known = next((m['name'] for m in machines() if m.get('state') == 'running' and machine_address(m['name']) == host), None)
            return cls(known or host, host, 22, user, password, known)
        if (dev_host := os.environ.get('DEVICE_HOST')):
            return cls(dev_host, dev_host, int(os.environ.get('DEVICE_PORT') or '2333'), user, password)
        listed = machines(); running = [m['name'] for m in listed if m.get('state') == 'running']
        if len(running) == 1: return cls.for_machine(running[0], user, password)
        if running: raise HarnessError(f'several vphones are running ({", ".join(running)}): pick one with --machine or VPHONE=<name>')
        if listed: raise HarnessError(f'no vphone is running (known: {", ".join(m["name"] for m in listed)}). Start one with\n  {LAUNCHPAD} vm start <name> --wait\nor name a device with --host / DEVICE_HOST')
        raise HarnessError('no target: pass --machine, --host, or set VPHONE, VPHONE_HOST or DEVICE_HOST')

    @classmethod
    def for_machine(cls, name, user, password):
        if not (listed := {m['name']: m for m in machines()}): raise HarnessError(f'vphone-launchpad-cli is not answering, so {name} cannot be found; pass --host instead')
        if name not in listed: raise HarnessError(f'no vphone named {name} (known: {", ".join(sorted(listed))})')
        if listed[name].get('state') != 'running': raise HarnessError(f'{name} is {listed[name].get("state")}. Start it with\n  {LAUNCHPAD} vm start {name} --wait')
        if not (addr := machine_address(name)): raise HarnessError(f'{name} is running but its address cannot be read (is vphoned up? try `vm wait {name}`)')
        return cls(name, addr, 22, user, password, name)

    def describe(self): return f'{self.label} ({self.host}:{self.port})' if self.label != self.host else f'{self.host}:{self.port}'
    @property
    def results_folder(self): return RESULTS / re.sub(r'[^A-Za-z0-9._-]', '_', self.label)

    def ensure_reachable(self):
        try: socket.create_connection((self.host, self.port), timeout=10).close()
        except OSError: raise HarnessError(f'nothing is listening on {self.host}:{self.port}.\n       Start the usbmuxd forward first:  iproxy {self.port} 22')

    def ssh_command(self, extra=()):
        CONTROL_DIR.mkdir(mode=0o700, exist_ok=True)
        cmd = ['ssh', *SSH_BASE_OPTS, *extra, '-p', str(self.port), f'{self.user}@{self.host}']
        if not self.password: return cmd
        if not shutil.which('sshpass'):
            raise HarnessError('DEVICE_PASSWORD is set but sshpass is not installed; install it with your preferred package manager, or set DEVICE_PASSWORD= to use ssh keys')
        return ['sshpass', '-e', 'ssh', *SSH_PASS_OPTS, *cmd[1:]]

    def ssh_environment(self): return {**os.environ, 'SSHPASS': self.password, 'SSH_AUTH_SOCK': ''} if self.password else dict(os.environ)

    def _remote_shell(self, script, root=False):
        exports = f'export DATA={shlex.quote(self.facts["data"])} JB={shlex.quote(self.facts["jb"])}; ' if self.facts else ''
        body = f'export {REMOTE_PATH}; {exports}{script}'
        if not root: return f'sh -c {shlex.quote(body)}'
        return f'export {REMOTE_PATH}; {"sudo -S -p \'\'" if self.password else "sudo -n"} sh -c {shlex.quote(body)}'

    def run(self, script, root=False, stdin=b'', check=True, timeout=120, capture=True):
        remote = self._remote_shell(script, root=root)
        kwargs = {'capture_output': capture, 'env': self.ssh_environment(), 'timeout': timeout}
        if isinstance(stdin, (bytes, bytearray)): kwargs['input'] = (self.password.encode() + b'\n' + stdin) if (root and self.password) else stdin
        else: kwargs['stdin'] = stdin
        try: res = subprocess.run(self.ssh_command() + [remote], **kwargs)
        except subprocess.TimeoutExpired: raise HarnessError(f'{self.describe()} did not answer within {timeout} s')
        stderr = (res.stderr or b'').decode(errors='replace').strip()
        if res.returncode == 255: raise HarnessError(f'ssh to {self.describe()} failed: {stderr or "exit 255"}')
        if check and res.returncode != 0:
            raise HarnessError(f'on {self.describe()}{" as root" if root else ""}: `{script.strip()[:200]}` exited {res.returncode}{": " + stderr if stderr else ""}')
        return res.stdout if check else res

    def upload_tar(self, staging_dir, member, remote_path, timeout=600):
        tar = subprocess.Popen(['tar', '--no-xattrs', '--no-mac-metadata', '--no-acls', '--no-fflags', '-C', str(staging_dir), '-cf', '-', member],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={**os.environ, 'COPYFILE_DISABLE': '1'})
        ssh = subprocess.Popen(self.ssh_command() + [self._remote_shell(f'cat > {shlex.quote(remote_path)}')],
                               stdin=tar.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.ssh_environment())
        tar.stdout.close()
        try: _, ssh_err = ssh.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            for p in (ssh, tar): p.kill(); p.communicate()
            raise HarnessError(f'{self.describe()} did not answer within {timeout} s')
        if (tar_rc := tar.wait()): raise HarnessError(f'tar failed (exit {tar_rc}): {tar.stderr.read().decode(errors="replace").strip()}')
        if ssh.returncode: raise HarnessError(f'upload to {self.describe()} failed (exit {ssh.returncode}): {ssh_err.decode(errors="replace").strip()}')

    def text(self, script, root=False, check=True, **options):
        res = self.run(script, root=root, check=check, **options)
        return (res if check else res.stdout).decode(errors='replace')

    def interactive(self, command=None, root=False):
        remote = (['sudo', '-i'] if not command else ['sudo', 'sh', '-c', command]) if root else (['sh', '-c', command] if command else [])
        return subprocess.call(self.ssh_command(['-t']) + ([' '.join(shlex.quote(p) for p in remote)] if remote else []), env=self.ssh_environment())

    def remote_plist(self, path): return plistlib.loads(self.run(f'cat {shlex.quote(path)}', timeout=30))

    def gather(self):
        output = self.text(r'''data="$HOME/Documents/wiki.qaq.apelin"; sec() { printf '\n@@%s\n' "$1"; }
sec home; printf '%s\n' "$HOME"; sec arch; dpkg --print-architecture 2>/dev/null
sec root; d=$(dpkg -L wiki.qaq.apelin 2>/dev/null | grep '/usr/libexec/apelind$' | head -1); [ -n "$d" ] && (cd -P "${d%/usr/libexec/apelind}/" 2>/dev/null && pwd -P)
sec app; dpkg -L wiki.qaq.apelin 2>/dev/null | grep '/Applications/Apelin.app$' | head -1
sec packages; dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\t${Provides}\n' 2>/dev/null | grep '^ii'
sec toolchains; cat "$data/Environment/Toolchains/registry.json" 2>/dev/null
sec toolchain-projects; grep -l '"toolchain"' "$data"/Projects/*/apelin-project.json 2>/dev/null
for k in "sdks:SDKs" "sdk-records:SDKs/.registry" "inbox:inbox" "projects:Projects" "running:console/running"; do sec "${k%%:*}"; ls -A "$data/${k#*:}" 2>/dev/null; done
sec console; for f in inbox running done out; do printf '%s %s\n' "$f" "$(ls -A "$data/console/$f" 2>/dev/null | grep -c '\.json')"; done
sec running-app; killall -0 Apelin 2>/dev/null && echo yes; sec uname; uname -srm''', timeout=60)
        sec, cur = {}, None
        for line in output.splitlines():
            if line.startswith('@@'): cur = line[2:]; sec[cur] = []
            elif cur: sec[cur].append(line)
        one = lambda k: next((l.strip() for l in sec.get(k, []) if l.strip()), '')
        if not (home := one('home')): raise HarnessError(f'could not read the shell environment on {self.describe()}')
        packages, provides = {}, set()
        for parts in (l.split('\t') for l in sec.get('packages', [])):
            if len(parts) >= 3: packages[parts[1]] = parts[2]
            if len(parts) == 4: provides.update(re.split(r'[\s(]', n.strip(), maxsplit=1)[0] for n in parts[3].split(',') if n.strip())
        try: registry = json.loads('\n'.join(sec.get('toolchains', [])) or '{}')
        except json.JSONDecodeError: registry = {}
        sdk_recs, install_root = {n[:-5] for n in sec.get('sdk-records', []) if not n.startswith('.') and n.endswith('.json')}, one('root')
        self.facts = {
            'home': home, 'data': f'{home}/Documents/wiki.qaq.apelin', 'arch': one('arch'), 'root': install_root,
            'jb': install_root.rstrip('/'), 'app': one('app'), 'packages': packages, 'provides': provides,
            'toolchains': registry.get('toolchains', []) if isinstance(registry, dict) else [],
            'sdks': sorted(sdk_recs), 'orphanSDKs': sorted(n for n in sec.get('sdks', []) if n and not n.startswith('.') and n not in sdk_recs),
            'inbox': [n for n in sec.get('inbox', []) if n], 'projects': [n for n in sec.get('projects', []) if n],
            'toolchainProjects': [Path(n).parent.name for n in sec.get('toolchain-projects', []) if n],
            'console': {f: int(c or 0) for l in sec.get('console', []) for f, _, c in [l.partition(' ')]},
            'running': [n for n in sec.get('running', []) if n.endswith('.json')],
            'appRunning': one('running-app') == 'yes', 'uname': one('uname'),
        }
        return self.facts

    def require_apelin(self):
        if not (facts := self.facts or self.gather())['root']:
            raise HarnessError(f'Apelin is not installed on {self.describe()}. Install it once with your preferred package manager; `device.py install` updates it from then on')
        return facts

    def app_running(self): return self.run(f'killall -0 {APP_PROCESS} 2>/dev/null', check=False).returncode == 0
    def frontmost(self): return None if (res := guest_rpc(self.machine, 'apps.foreground') if self.machine else None) is None else res.get('bundle_id') == BUNDLE_ID

    def stop_app(self, force=False):
        if force:
            self.run(f'killall -TERM {APP_PROCESS} 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10; do killall -0 {APP_PROCESS} 2>/dev/null || exit 0; sleep 0.5; done; killall -9 {APP_PROCESS} 2>/dev/null; sleep 0.5', check=False)
            return
        self.run(f'if killall -0 {APP_PROCESS} 2>/dev/null; then killall -TERM {APP_PROCESS} || exit; n=0; '
                 f'while killall -0 {APP_PROCESS} 2>/dev/null; do n=$((n + 1)); [ "$n" -ge 20 ] && {{ echo "Apelin did not quit; close it on the device and try again" >&2; exit 1; }}; sleep 0.25; done; fi')

    def open_app(self, fresh=False):
        if self.machine: launchpad('guest', 'unlock', self.machine, timeout=30)
        if fresh and self.app_running(): self.stop_app(force=True)
        if self.machine and guest_rpc(self.machine, 'apps.launch', {'bundle_id': BUNDLE_ID}, timeout=30) is not None: return True
        return self.run(f'uiopen --bundleid {BUNDLE_ID} >/dev/null 2>&1', check=False).returncode == 0

    def reopen_app(self, deadline=120):
        end = time.time() + deadline; time.sleep(3)
        while time.time() < end:
            self.open_app(); time.sleep(2)
            if self.app_running(): return True
            time.sleep(2)
        return False

    def kill_session_host(self):
        pid_file = f'{self.facts["jb"]}/var/lib/apelin/session.pid'
        if not (old := self.text(f'cat {shlex.quote(pid_file)} 2>/dev/null', root=True).strip()): raise HarnessError('no session host is running (no session.pid)')
        self.run(f'kill -9 {int(old)}', root=True)
        for _ in range(40):
            time.sleep(0.25)
            if (new := self.text(f'cat {shlex.quote(pid_file)} 2>/dev/null || true', root=True).strip()) and new != old: return int(old), int(new)
        return int(old), None


# MARK: Running a script

class Run:
    """One console script run on the target, or an offline viewer when path is None."""

    def __init__(self, target=None, name='', path=None, entry=None, options=None):
        self.target, self.name, self.path, self.entry = target, name, path, entry or {}
        self.options = options or argparse.Namespace(verbose=False)
        self.script, self.steps = read_script(path) if path is not None else ({}, [])
        self.lines, self.hooks, self.quarters, self.staged = [], [], {}, []
        self.run_id = self.status = self.reason = self.failure = self.local_output = None
        self.started, self.returns = time.time(), 0

    def act(self, action):
        target = self.target
        if 'root' in action: target.run(action['root'], root=True)
        elif 'mobile' in action: target.run(action['mobile'])
        elif 'push' in action:
            dest = f'$DATA/{action["to"]}'
            target.run(f'mkdir -p "{dest.rsplit("/", 1)[0]}" && cat > "{dest}.part" && mv -f "{dest}.part" "{dest}"', stdin=(ROOT / action['push']).read_bytes())
        elif 'removeProject' in action:
            if not (name := action['removeProject']) or '/' in name: raise HarnessError(f'removeProject needs a folder name, not {name!r}')
            target.run(f'rm -rf "${{DATA:?}}/Projects/"{shlex.quote(name)}')
        elif 'stageSDK' in action:
            raw = action['stageSDK']; q = shlex.quote(raw)
            out = target.run(f'cd "$DATA" || exit 1; [ -e inbox/{q} ] && exit 0\n'
                             'src=$(for r in SDKs/.registry/*.json; do [ -e "$r" ] || continue; id=${r##*/}; id=${id%.json}; [ -d "SDKs/$id" ] && echo "SDKs/$id" && break; done)\n'
                             f'[ -n "$src" ] || {{ echo "no registered SDK to copy into the inbox" >&2; exit 1; }}\n'
                             f'mkdir -p inbox && cp -R "$src" inbox/.{q}.part && mv inbox/.{q}.part inbox/{q} && echo staged', timeout=600)
            if b'staged' in out: self.staged.append(raw)
        else: raise HarnessError(f'unknown action {compact(action)}')

    def start_hooks(self, tag):
        for i, hook in enumerate(self.entry.get('during', [])):
            (kind, label), = hook['when'].items()
            needles = (('"type":"step.task"', f'"index":{step_index(self.steps, label)},"kind"') if kind == 'task'
                       else (f'"type":"step.{kind}"', f'"label":{json.dumps(label)}'))
            act = ('pid=$(cat "$JB/var/lib/apelin/session.pid") && kill -9 "$pid" && echo "killed the session host, pid $pid"'
                   if hook['do'] == 'killSessionHost' else 'killall -9 Apelin && echo "killed the app"')
            stem = f'/tmp/.apelin-harness-{tag}-{i}'
            body = (f'tag={shlex.quote(tag)}; first={shlex.quote(needles[0])}; second={shlex.quote(needles[1])}; '
                    f'deadline=$(( $(date +%s) + {int(self.timeout()) + 120} )); out=\n'
                    'while [ -z "$out" ]; do for c in "$DATA"/console/running/*-"$tag" "$DATA"/console/done/*-"$tag"; do '
                    '[ -e "$c" ] || continue; n=${c##*/}; out="$DATA/console/out/${n%-$tag}.jsonl"; done; '
                    '[ "$(date +%s)" -lt "$deadline" ] || { echo "gave up: the run never started"; exit 1; }; [ -n "$out" ] || sleep 0.05; done\n'
                    f'until grep -F -- "$first" "$out" 2>/dev/null | grep -qF -- "$second"; do '
                    f'[ "$(date +%s)" -lt "$deadline" ] || {{ echo "gave up: no {kind} line for {label}"; exit 1; }}; sleep 0.05; done\n'
                    f'echo "saw the {kind} line of {label} at $(date +%H:%M:%S.%N | cut -c1-12)"; sleep {float(hook.get("delay", 0))}\n'
                    f'{act}\necho "fired at $(date +%H:%M:%S.%N | cut -c1-12)"\n')
            self.target.run(f'cat > {stem}.sh', root=True, stdin=body.encode())
            pid = self.target.text(f'export DATA JB; nohup sh {stem}.sh > {stem}.log 2>&1 < /dev/null & echo $!', root=True).strip()
            self.hooks.append((hook, stem, pid))

    def finish_hooks(self):
        reports = [(h, self.target.text(f'kill {p} 2>/dev/null; cat {s}.log 2>/dev/null; rm -f {s}.sh {s}.log', root=True, check=False).strip()) for h, s, p in self.hooks]
        self.hooks = []
        return reports

    def timeout(self): return self.options.timeout or self.entry.get('timeout', DEFAULT_TIMEOUT)

    def execute(self):
        target = self.target; target.gather(); facts = target.require_apelin()
        say(Style.bold(f'▸ {self.name}') + Style.dim(f'  {target.describe()}'))
        if self.entry.get('manual') and not self.options.explicit: return self.done('SKIP', f'manual: {self.entry["manual"]}')
        # A project this script removes first does not hold a toolchain.
        removed = {a['removeProject'] for a in self.entry.get('before', []) if 'removeProject' in a}
        facts['toolchainProjects'] = [p for p in facts['toolchainProjects'] if p not in removed]
        if not self.options.force and (unmet := unmet_needs(self.entry.get('needs', []), facts)): return self.done('SKIP', 'needs ' + ', '.join(unmet))
        if facts['orphanSDKs'] and not self.options.force:
            raise HarnessError(f'{", ".join(f"SDKs/{n}" for n in facts["orphanSDKs"])} has no record, and apelin-environment deletes every unregistered folder in SDKs/ when it starts (SDKStore.sweepOrphans). '
                               f'Move it into the inbox to import it:\n  device.py exec -- mv "$DATA/SDKs/{facts["orphanSDKs"][0]}" "$DATA/inbox/iPhoneOS.sdk"\nor pass --force to let it go')
        self.wait_for_idle()
        if not self.options.no_setup:
            for a in self.entry.get('before', []): self.act(a)
        tag = f'dh{int(time.time())}-{self.path.stem}.json'
        try:
            self.start_hooks(tag)
            # Closed first: an app still open could claim the script, then be closed with the run half done.
            if target.app_running(): target.stop_app(force=True)
            target.run(f'mkdir -p "$DATA/console/inbox" && cat > "$DATA/console/inbox/.{tag}" && mv "$DATA/console/inbox/.{tag}" "$DATA/console/inbox/{tag}"', stdin=self.path.read_bytes())
            self.started = time.time(); target.open_app(); self.find_run(tag); self.follow()
        finally:
            hook_reports = self.finish_hooks(); self.save()
        for hook, log in hook_reports:
            note(f'  hook {hook["do"]}: {log.splitlines()[-1] if log else "no output"}')
            if 'fired' not in log: self.fail('a hook did not fire: ' + (log or 'no output'))
        if self.status is None: self.check_output()
        if self.status is None and not self.options.no_setup:
            for a in self.entry.get('verify', []):
                try: self.act(a)
                except HarnessError as err: self.fail(f'verify: {err}'); break
        if not (self.options.keep or self.options.no_setup):
            for a in self.entry.get('after', []):
                try: self.act(a)
                except HarnessError as err: warn(f'cleanup after {self.name}: {err}')
            for name in self.staged:
                if name and '/' not in name: target.run(f'rm -rf "${{DATA:?}}/inbox/"{shlex.quote(name)}', check=False)
        return self.done(self.status or 'PASS', self.reason)

    def wait_for_idle(self):
        facts = self.target.facts
        if facts['console'].get('inbox'): warn(f'{facts["console"]["inbox"]} script(s) already wait in the inbox and run first')
        if not facts['running']: return
        note(f'  an earlier run is still in console/running/ ({", ".join(facts["running"])}); waiting for it')
        self.target.open_app(); end = time.time() + 180
        while time.time() < end:
            time.sleep(3)
            if not self.target.gather()['running']: return
        raise HarnessError('an earlier run is still in console/running/; see `device.py out` and finish or clear it')

    def find_run(self, tag):
        end, nudged = time.time() + 60, False
        while time.time() < end:
            if (claimed := self.target.text(f'ls "$DATA/console/running" "$DATA/console/done" 2>/dev/null | grep -F -- "-{tag}" | head -1 || true').strip()):
                self.run_id = claimed[:-len(tag) - 1]; note(f'  run {self.run_id}'); return
            if not nudged and time.time() - self.started > 15:
                note('  the app has not picked the script up; bringing it to the front again'); self.target.open_app(); nudged = True
            time.sleep(0.5)
        running = self.target.app_running()
        self.target.run(f'rm -f "$DATA/console/inbox/{tag}"', check=False)
        raise HarnessError(f'the app did not pick the script up within 60 s ({"it is running" if running else "it is not running"}; '
                           'a locked screen or a crash at launch both look like this — try `device.py open`, `device.py screenshot` or `device.py crashes`)')

    def follow(self):
        target, out = self.target, f'"$DATA/console/out/{self.run_id}.jsonl"'
        offset, pending, last_growth, last_alive, relaunches, deadline = 0, b'', time.time(), 0, 0, self.started + self.timeout()
        while True:
            if (chunk := target.run(f'tail -c +{offset + 1} {out} 2>/dev/null || true', timeout=60)):
                offset += len(chunk); *complete, pending = (pending + chunk).split(b'\n')
                for raw in complete:
                    if raw.strip(): self.take(raw)
                last_growth = time.time()
                if self.ended(): return
            now = time.time()
            if now > deadline: return self.fail(f'no run.end within {seconds(self.timeout())}')
            if now - last_growth > 5 and now - last_alive > 5:
                last_alive = now
                if not target.app_running():
                    if relaunches >= 4: return self.fail('the app went away four times; not opening it again')
                    relaunches += 1; note('  the app went away (a respring or a kill); opening it again')
                    if not target.reopen_app(): return self.fail('the app could not be opened again within 2 min')
                elif target.frontmost() is False:
                    self.returns += 1; note(Style.warn('  the app is not in front, so its run cannot go on; bringing it back')); target.open_app()
            time.sleep(self.options.poll)

    def ended(self): return any(l.get('type') == 'run.end' for l in self.lines[-2:])

    def take(self, raw):
        try: line = json.loads(raw)
        except json.JSONDecodeError: return note(f'  (unreadable line: {raw[:120]!r})')
        self.lines.append(line); kind, verbose = line.get('type'), self.options.verbose
        if kind == 'step.result': self.print_result(line)
        elif kind == 'step.task' and verbose: note(f'  ⋯ {line.get("index"):>3} task {line.get("kind")} {line.get("taskID")}')
        elif kind == 'step.event':
            ev = line.get('event', {}); payload = ev.get('payload'); pdict = payload if isinstance(payload, dict) else {}
            if not verbose and ev.get('kind') == 'progress' and pdict.get('total'):
                q, key = int(4 * pdict.get('completed', 0) / pdict['total']), (line.get('index'), pdict.get('stage'))
                if q > self.quarters.get(key, 0):
                    self.quarters[key] = q
                    note(f'  ⋯ {line.get("index"):>3} {ev.get("seq"):>4} {pdict.get("stage", "progress")} {25 * q}% of {pdict["total"] / 1e6:.0f} MB')
            elif verbose or ev.get('kind') in ('stage', 'resumed', 'unreadable', 'approvalRequested'):
                detail = pdict['stage'] if 'stage' in pdict else compact(payload, 100)
                note(f'  ⋯ {line.get("index"):>3} {ev.get("seq"):>4} {ev.get("kind")} {detail}')
        elif kind == 'step.note': note(f'  note: {line.get("message")}')
        elif kind == 'run.resumed': note(f'  run resumed at step {line.get("fromStep")}' + (f', re-attached after event {line.get("afterSeq")}' if line.get('taskID') else ''))
        elif kind == 'run.interrupted': say(Style.bad(f'  run interrupted after step {line.get("lastStep")}'))
        elif kind == 'run.invalid': say(Style.bad(f'  the script did not read: {line.get("error")}'))
        elif kind == 'run.end' and not line.get('ok'): self.fail(self.failure or f'failed at step {line.get("failedStep")}')

    def print_result(self, line):
        index = line.get('index')
        step = self.steps[index] if isinstance(index, int) and index < len(self.steps) else {}
        name = line.get('op', '?') + (f' {line["label"]}' if line.get('label') else '')
        mark, detail = (Style.ok('✓') if line.get('ok') else Style.bad('✗')), (line.get('state') or '')
        if not line.get('ok'):
            err = line.get('error') or {}; msg = str(err.get('message', ''))
            if len(msg) > 300 and not self.options.verbose: msg = msg[:299] + '…'
            detail = f'{err.get("code", "?")}: {msg}' + (f'  {compact(step.get("request", {}), 140)}' if step.get('op') == 'expect' else '')
            if step.get('allowError'): mark, detail = Style.dim('~'), Style.dim('allowed: ') + detail
            elif not self.failure: self.failure = f'step {index} {name}: {detail}'
        elif step.get('op') == 'expect' and not self.options.verbose: return
        timing = Style.dim(f'{seconds(line.get("durationMs", 0) / 1000):>9}')
        say(f'  {mark} {index:>3} {name:<34} {timing}  {detail}'.rstrip())

    def check_output(self):
        if not any(l.get('type') == 'run.end' for l in self.lines): return self.fail(self.failure or 'the run did not end')
        for exp in self.entry.get('expectOutput', []):
            if 'line' in exp:
                if (count := sum(1 for l in self.lines if l.get('type') == exp['line'])) < exp.get('min', 1):
                    return self.fail(f'expected at least {exp.get("min", 1)} {exp["line"]} line(s), saw {count}')
            else:
                idx = step_index(self.steps, exp['step'])
                kinds = ([l['event'].get('kind') for l in self.lines if l.get('type') == 'step.event' and l.get('index') == idx]
                         + [e.get('kind') for l in self.lines if l.get('type') == 'step.result' and l.get('index') == idx
                            for e in (l.get('response') or {}).get('events', []) if isinstance(e, dict)])
                if exp['event'] not in kinds:
                    return self.fail(f'no {exp["event"]} event in step {exp["step"]} (for a resume test: the kill came too late or too early)')

    def fail(self, reason):
        if self.status is None: self.status, self.reason = 'FAIL', reason

    def save(self):
        if not self.lines or not self.run_id: return
        self.target.results_folder.mkdir(parents=True, exist_ok=True)
        self.local_output = self.target.results_folder / f'{self.run_id}-{self.path.stem}.jsonl'
        self.local_output.write_text(''.join(json.dumps(l, separators=(',', ':'), ensure_ascii=False) + '\n' for l in self.lines))

    def done(self, status, reason=None):
        self.status = status
        if self.returns: reason = ((reason + '; ') if reason else '') + f'the app was brought back to the front {self.returns} time(s)'
        self.reason = reason
        say(f'{status_colour(status)(status)} {self.name} {Style.dim(seconds(time.time() - self.started))}{"  " + reason if reason else ""}')
        if self.local_output: note(f'     {self.local_output.relative_to(ROOT)}')
        say(); return self

def run_scripts(target, names, options):
    entries, results = load_manifest().get('scripts', {}), []
    target.require_apelin()
    for name in names:
        path = resolve_script(name)
        run = Run(target, path.stem, path, entries.get(path.stem, {}), options)
        try: run.execute()
        except HarnessError as err: run.status, run.reason = 'ERROR', str(err); say(f'{Style.bad("ERROR")} {path.stem}  {err}\n')
        results.append(run)
        if options.stop and run.status in ('FAIL', 'ERROR'): break
    if len(results) > 1:
        say(Style.bold('Summary') + Style.dim(f'  {target.describe()}'))
        for r in results: say(f'  {status_colour(r.status)(f"{r.status:<5}")} {r.name:<24} {r.reason or ""}'.rstrip())
        say('  ' + ', '.join(f'{c} {s.lower()}' for s in ('PASS', 'FAIL', 'ERROR', 'SKIP') if (c := sum(1 for r in results if r.status == s))))
    return 0 if all(r.status in ('PASS', 'SKIP') for r in results) else 1


# MARK: Install (packages and --app overlay)

def _run_local(cmd, ctx):
    res = subprocess.run(cmd, capture_output=True)
    if res.returncode:
        msg = res.stderr.decode(errors='replace').strip()
        raise HarnessError(f'{ctx} failed (exit {res.returncode}){": " + msg if msg else ""}')
    return res.stdout

def _read_plist(path):
    try: return plistlib.loads(Path(path).read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError) as err: raise HarnessError(f'cannot read plist {path}: {err}')

def _strip_sig(bundle_dir):
    shutil.rmtree(bundle_dir / '_CodeSignature', ignore_errors=True)
    (bundle_dir / 'embedded.mobileprovision').unlink(missing_ok=True)

def _verify_entitlements(binary, label, required_true=(), forbidden=(), is_app=False):
    try: ent = plistlib.loads(_run_local(['ldid', '-e', str(binary)], f'ldid -e {label}'))
    except (plistlib.InvalidFileException, ValueError): raise HarnessError(f'{label}: could not read signed entitlements')
    checks = [
        *((ent.get(k) is True, f'{label} is missing entitlement: {k}') for k in required_true),
        *((k not in ent, f'{label} must not carry {k}') for k in forbidden),
        (ent.get('com.apple.security.application-groups') == [APP_GROUP], f'{label} must carry exactly the App Group {APP_GROUP}'),
    ] + ([] if not is_app else [
        (bool(ent.get('com.apple.security.iokit-user-client-class')), f'{label} is missing the GPU iokit-user-client-class list'),
        ((ent.get('com.apple.security.exception.mach-lookup.global-name') or [None])[0] == 'wiki.qaq.apelin.service', f'{label} is missing the daemon mach lookup entitlement'),
        ((ent.get('com.apple.private.usernotifications.bundle-identifiers') or [None])[0] == BUNDLE_ID, f'{label} is missing the usernotifications bundle-identifiers entitlement for {BUNDLE_ID}'),
        ({'spi', 'data-allowed-write'}.issubset(ent.get('com.apple.CommCenter.fine-grained') or ()), f'{label} is missing com.apple.CommCenter.fine-grained spi/data-allowed-write'),
    ])
    for ok, msg in checks:
        if not ok: raise HarnessError(msg)

def _stage_and_sign_app(bundle, staging):
    if not (bundle / 'Info.plist').is_file(): raise HarnessError(f'{bundle} is not an app bundle')
    if not shutil.which('ldid'): raise HarnessError('ldid is not installed; install it with your preferred package manager')
    app_ent, widget_ent = PACKAGING / 'Apelin.entitlements', PACKAGING / 'ApelinWidgets.entitlements'
    if not app_ent.is_file(): raise HarnessError(f'missing entitlements file: {app_ent}')
    sign = lambda b, ent=None: _run_local(['ldid', f'-S{ent}' if ent else '-S', '-Cadhoc', str(b)], f'ldid signing {b.name}')
    bexec = lambda d: d / _read_plist(d / 'Info.plist')['CFBundleExecutable']
    staged = staging / 'Apelin.app'
    _run_local(['/usr/bin/ditto', str(bundle), str(staged)], 'ditto'); _strip_sig(staged)
    if (fw_dir := staged / 'Frameworks').is_dir():
        for entry in sorted(fw_dir.glob('*.dylib')) + sorted(fw_dir.glob('*.framework')):
            if entry.is_dir(): _strip_sig(entry); sign(bexec(entry))
            else: sign(entry)
    if (widget := staged / 'PlugIns' / WIDGET_APPEX).is_dir():
        if not widget_ent.is_file(): raise HarnessError(f'missing entitlements file: {widget_ent}')
        _strip_sig(widget); wbin = bexec(widget)
        sign(wbin, widget_ent); _verify_entitlements(wbin, WIDGET_APPEX, forbidden=WIDGET_FORBIDDEN)
    info = _read_plist(staged / 'Info.plist')
    if info.get('CFBundleIdentifier') != BUNDLE_ID: raise HarnessError(f'{bundle} is not {BUNDLE_ID} (got {info.get("CFBundleIdentifier")!r})')
    abin = staged / info['CFBundleExecutable']
    sign(abin, app_ent); _verify_entitlements(abin, 'the app', required_true=APP_REQUIRED_TRUE, forbidden=APP_FORBIDDEN, is_app=True)
    return str(info.get('CFBundleShortVersionString', '')), str(info.get('CFBundleVersion', ''))

@contextlib.contextmanager
def _remote_install_dir(target):
    rdir = target.text(r'''set -eu
daemon="$(dpkg -L wiki.qaq.apelin | grep "/usr/libexec/apelind$")" && [ -f "$daemon" ] || { echo "cannot locate the installed Apelin daemon; install Apelin before using this updater" >&2; exit 1; }
case "$daemon" in /*) ;; *) echo "installed Apelin daemon path is not absolute" >&2; exit 1 ;; esac
root="$(cd -P "${daemon%/usr/libexec/apelind}" && pwd -P)"
dir="$(mktemp -d "${root%/}/.apelin-install.XXXXXXXX")"; trap 'rmdir "$dir"' EXIT
chown "${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}" "$dir" && chmod 0700 "$dir"
printf "%s\n" "$dir"; trap - EXIT''', root=True).strip()
    if not rdir or rdir == '/': raise HarnessError(f'invalid remote install directory: {rdir!r}')
    try: yield rdir
    finally:
        # Remove uploaded files only, never Apelin.app.previous (rollback copy).
        if target.run(f'd={shlex.quote(rdir)}; rm -rf "${{d:?}}/Apelin.app" && rm -f "$d/package.deb" "$d/app.tar" && rmdir "$d"', root=True, check=False).returncode:
            warn(f'could not remove installation temporary: {rdir}')

def _deb_fields(deb):
    try:
        out = subprocess.run(['dpkg-deb', '-f', str(deb), 'Package', 'Version', 'Depends'], capture_output=True, text=True, check=True).stdout
        return {k.strip(): v.strip() for l in out.splitlines() if ':' in l for k, v in [l.split(':', 1)]}
    except (OSError, subprocess.CalledProcessError):
        return {}

def _install_apelin_payload(target, *, bundle=None, deb=None, launch=False):
    exp_ver = exp_build = exp_dpkg = None
    with contextlib.ExitStack() as stack:
        if bundle is not None:
            tmp = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='apelin-app-')))
            exp_ver, exp_build = _stage_and_sign_app(bundle, tmp)
            target.ensure_reachable()
        else:
            exp_dpkg = _deb_fields(deb).get('Version')
        with _remote_install_dir(target) as rdir:
            if bundle is not None:
                say(f'==> copying Apelin.app to {target.user}@{target.host}:{target.port}')
                target.upload_tar(tmp, 'Apelin.app', f'{rdir}/app.tar')
                target.stop_app(force=False); say('==> installing')
                target.run(f'directory={shlex.quote(rdir)}; ' + r'''set -eu
app="$(dpkg -L wiki.qaq.apelin | grep "/Applications/Apelin.app$")"
cd "$directory" && tar -xf app.tar && rm -f app.tar && chown -R 0:0 Apelin.app && chmod -R u=rwX,go=rX Apelin.app
mv "$app" Apelin.app.previous && { mv Apelin.app "$app" || { mv Apelin.app.previous "$app"; exit 1; }; } && rm -rf Apelin.app.previous''', root=True, timeout=300)
            else:
                remote_pkg = f'{rdir}/package.deb'
                say(f'==> copying {deb.name} to {target.user}@{target.host}:{target.port}')
                with deb.open('rb') as fh: target.run(f'cat > {shlex.quote(remote_pkg)}', stdin=fh, timeout=600)
                if launch: target.stop_app(force=False)
                say('==> installing')
                target.run(f'irisin-cli install --yes {shlex.quote(remote_pkg)}', root=True, timeout=600, capture=False)
            say('==> installed; removing the copy')
    say('==> registering the app')
    app_path = target.text('set -eu; app="$(dpkg -L wiki.qaq.apelin | grep "/Applications/Apelin.app$")"; [ -n "$app" ] && uicache -p "$app" && printf "%s\n" "$app"', root=True).strip()
    info = target.remote_plist(f'{app_path}/Info.plist')
    got_ver, got_build = str(info.get('CFBundleShortVersionString', '')), str(info.get('CFBundleVersion', ''))
    if exp_ver and got_ver != exp_ver: raise HarnessError(f'installed Apelin version mismatch: expected {exp_ver}, found {got_ver}')
    if exp_build and got_build != exp_build: raise HarnessError(f'installed Apelin build mismatch: expected {exp_build}, found {got_build}')
    if exp_dpkg and (got_dpkg := target.text(f"dpkg-query -W -f='${{Version}}' {BUNDLE_ID} 2>/dev/null || true").strip()) and got_dpkg != exp_dpkg:
        raise HarnessError(f'installed dpkg version mismatch: expected {exp_dpkg}, found {got_dpkg}')
    say(f'==> confirmed Apelin {got_ver or "?"} (build {got_build or "?"})')
    if launch:
        say('==> opening Apelin')
        if target.machine: launchpad('guest', 'unlock', target.machine, timeout=30)
        target.run(f'uiopen --bundleid {BUNDLE_ID}')

def missing_depends(deb, installed, alongside):
    beside = {n.split('_', 1)[0] for n in alongside}
    return [c for c in filter(None, (p.strip() for p in _deb_fields(deb).get('Depends', '').split(',')))
            if (names := [re.split(r'[\s(:]', o.strip(), maxsplit=1)[0] for o in c.split('|')]) != ['firmware']
            and not any(n in installed or n in beside for n in names)]

def command_install(target, arguments):
    if arguments.app:
        if arguments.debs or arguments.all or arguments.extensions or arguments.agent_tools:
            raise HarnessError('--app cannot be combined with .deb packages or --all/--extensions/--agent-tools')
        _install_apelin_payload(target, bundle=Path(arguments.app).resolve(), launch=bool(arguments.launch)); return 0
    target.ensure_reachable()
    chosen = [Path(d).resolve() for d in arguments.debs]
    for deb in chosen:
        if not deb.is_file(): raise HarnessError(f'{deb} does not exist')
    if arguments.all: arguments.extensions = arguments.agent_tools = True
    facts = target.gather() if (not chosen or arguments.extensions or arguments.agent_tools) else None
    arch = (facts['arch'] if facts else '') or 'iphoneos-arm64e'
    if not chosen:
        if not (apps := sorted(PACKAGES.glob(f'{BUNDLE_ID}_*_{arch}.deb'), key=lambda p: p.stat().st_mtime)):
            raise HarnessError(f'no {BUNDLE_ID}_*_{arch}.deb in build/Packages/: run `make deb-{"roothide" if arch.endswith("e") else "rootless"}` first')
        chosen.append(apps[-1])
    if arguments.extensions: chosen += sorted(PACKAGES.glob(f'{BUNDLE_ID}.dev.*_{arch}.deb'))
    if arguments.agent_tools: chosen += sorted(PACKAGES.glob(f'{BUNDLE_ID}.agent-tools.*_{arch}.deb'))
    if not (chosen := list(dict.fromkeys(chosen))): raise HarnessError('nothing to install')
    app_debs = [d for d in chosen if (_deb_fields(d).get('Package') or d.name.split('_', 1)[0]) == BUNDLE_ID]
    other_debs = [d for d in chosen if d not in app_debs]
    if other_debs:
        facts = facts or target.gather()
        installed, alongside = set(facts['packages']) | facts['provides'], {p.name for p in chosen}
        other_debs = [d for d in other_debs if not (m := missing_depends(d, installed, alongside)) or
                      warn(f'skipping {d.name}: it depends on {", ".join(m)}, which the device does not have (install it with your preferred package manager)')]
    should_launch = True if arguments.launch is None else arguments.launch
    for deb in app_debs: _install_apelin_payload(target, deb=deb, launch=should_launch)
    if other_debs:
        say(f'==> installing {", ".join(d.name for d in other_debs)}')
        target.run('rm -rf /tmp/.apelin-harness-debs && mkdir -p /tmp/.apelin-harness-debs')
        for deb in other_debs:
            with deb.open('rb') as fh: target.run(f'cat > /tmp/.apelin-harness-debs/{shlex.quote(deb.name)}', stdin=fh, timeout=600)
        res = target.run('irisin-cli install --yes /tmp/.apelin-harness-debs/*.deb 2>&1; s=$?; rm -rf /tmp/.apelin-harness-debs; exit $s', root=True, check=False, timeout=600)
        if res.returncode:
            for line in res.stdout.decode(errors='replace').splitlines(): note(f'    {line}')
            raise HarnessError(f'irisin-cli install exited {res.returncode} (above)')
    if arguments.launch and not app_debs and other_debs: target.run(f'uiopen --bundleid {BUNDLE_ID}')
    return 0


# MARK: Commands

def installed_build(target, facts):
    if not facts.get('app'): return None
    try: return str(target.remote_plist(f'{facts["app"]}/Info.plist').get('CFBundleVersion', ''))
    except (HarnessError, plistlib.InvalidFileException, ValueError): return None

def command_status(target, arguments):
    facts = target.gather()
    machine = next((m for m in machines() if m['name'] == target.machine), None) if target.machine else None
    say(Style.bold('Target    ') + target.describe() + (f', iOS {machine.get("ios")}' if machine and machine.get('ios') else '')
        + (f', {facts["arch"]}' if facts['arch'] else '') + Style.dim(f'  {facts["uname"]}'))
    if not facts['root']:
        say(Style.bad('Apelin    not installed') + ' — install it once with your preferred package manager'); return 1
    jb = (guest_rpc(target.machine, 'device.info') or {}).get('jailbreak') if target.machine else None
    root = (f'{jb["jbroot"]} ({jb.get("layout")}; the ssh shell sees it as {facts["root"]})' if jb and jb.get('jbroot')
            else f'{facts["root"]} ({"rootless" if facts["root"] == "/var/jb" or facts["root"].startswith("/private/preboot") else "roothide"}, as the ssh shell sees it)')
    build, local = installed_build(target, facts), subprocess.run(['git', '-C', str(ROOT), 'rev-list', '--count', 'HEAD'], capture_output=True, text=True).stdout.strip()
    same = Style.ok('  (this checkout)') if build == local else Style.warn(f'  (this checkout builds {local})')
    interesting = [(p, v) for p, v in sorted(facts['packages'].items())
                   if p.startswith(('wiki.qaq.apelin.', 'local.apelin.')) or p in ('wiki.qaq.irisin', 'ellekit', 'wiki.qaq.icli', 'com.example.apelin-smoke')]
    daemon = target.text(r'''launchctl print system/wiki.qaq.apelind 2>/dev/null | awk -F' = ' '/^\t(state|pid) = /{printf "%s %s ", $1, $2}' | tr -d '\t'
pid=$(cat "$JB/var/lib/apelin/session.pid" 2>/dev/null) && kill -0 "$pid" 2>/dev/null && echo "session-host $pid"''', root=True, check=False)
    c = facts['console']
    for k, v in (
        ('Root', f'{root}; data {facts["data"]}'),
        ('Apelin', f'{facts["packages"].get(BUNDLE_ID, "?")}, build {build or "?"}{same if build and local else ""}; app {"running" if facts["appRunning"] else "not running"}'),
        ('Packages', ', '.join(f'{p} {v}' for p, v in interesting) or 'none beside Apelin'),
        ('Daemon', ' '.join(daemon.split()) or 'not running (it starts on demand)'),
        ('Toolchain', ', '.join(t.get('id', '?')[:12] for t in facts['toolchains']) or 'none'),
        ('SDKs', (', '.join(facts['sdks']) or 'none registered') + (f'; inbox: {", ".join(facts["inbox"])}' if facts['inbox'] else '')),
        ('Projects', ', '.join(facts['projects']) or 'none'),
        ('Console', f'inbox {c.get("inbox", 0)}, running {c.get("running", 0)}, done {c.get("done", 0)}, runs {c.get("out", 0)}'),
    ): say(f'{Style.bold(f"{k:<10}")}{v}')
    if facts['orphanSDKs']:
        say(Style.warn(f'warning   SDKs/{", SDKs/".join(facts["orphanSDKs"])} has no record: apelin-environment deletes it when it starts. Move it to inbox/iPhoneOS.sdk to import it.'))
    if facts['running']: say(Style.warn(f'warning   a run is left in console/running/: {", ".join(facts["running"])}'))
    return 0

def command_run(target, arguments): arguments.explicit = True; return run_scripts(target, arguments.scripts, arguments)

def command_suite(target, arguments):
    suites = load_manifest().get('suites', {})
    if arguments.suite not in suites: raise HarnessError(f'no suite {arguments.suite}; there are {", ".join(suites)}')
    arguments.explicit = False; return run_scripts(target, suites[arguments.suite], arguments)

def command_call(target, arguments):
    try: request = json.loads(arguments.request) if arguments.request else {}
    except json.JSONDecodeError as err: raise HarnessError(f'the request is not JSON: {err}')
    step = {'op': arguments.op, 'request': request, 'label': 'call', **({'follow': arguments.follow} if arguments.follow is not None else {})}
    folder = RESULTS / '.calls'; folder.mkdir(parents=True, exist_ok=True)
    path = folder / f'call-{arguments.op}.json'; path.write_text(json.dumps({'name': f'call {arguments.op}', 'steps': [step]}))
    arguments.explicit = True
    run = Run(target, f'call {arguments.op}', path, {}, arguments); run.execute()
    events = [l['event'] for l in run.lines if l.get('type') == 'step.event']
    for line in (l for l in run.lines if l.get('type') == 'step.result'):
        say(json.dumps(line.get('response') if line.get('ok') else line.get('error'), indent=2, ensure_ascii=False))
        if events: note(f'{len(events)} event(s); the last:'); say(json.dumps(events[-1], indent=2, ensure_ascii=False))
    return 0 if run.status == 'PASS' else 1

def command_list(target, arguments):
    manifest = load_manifest(); entries, membership = manifest.get('scripts', {}), {}
    for suite, members in manifest.get('suites', {}).items():
        if suite != 'regression':
            for m in members: membership.setdefault(m, []).append(suite)
    facts = target.gather() if target else None
    for name in script_names():
        entry = entries.get(name, {}); needs = entry.get('needs', [])
        state = (Style.warn('manual') if entry.get('manual') else
                 (Style.ok('ready') if not (u := unmet_needs(needs, facts)) else Style.warn('needs ' + ', '.join(u))) if facts is not None
                 else Style.dim(', '.join(needs)))
        suites_col = ','.join(membership.get(name, []))
        say(f'  {name:<24} {Style.dim(f"{suites_col:<24}")} {state}')
    say()
    for suite, members in manifest.get('suites', {}).items(): say(f'  {Style.bold(f"{suite:<12}")} {" ".join(members)}')
    return 0

def command_out(target, arguments):
    target.require_apelin()
    if not arguments.run:
        for name in target.text(f'cd "$DATA/console/out" 2>/dev/null && ls -t | head -n {arguments.last}').split():
            q = shlex.quote(name)
            head = target.text(f'head -c 4096 "$DATA/console/out/"{q}; echo; tail -n 1 "$DATA/console/out/"{q}')
            script, ended = re.search(r'"script":"([^"]*)"', head), re.search(r'"type":"run.end"', head)
            ok = re.search(r'"ok":(true|false),"runID":"[^"]*","time":"[^"]*","type":"run.end"', head)
            state = Style.ok('ok') if ok and ok.group(1) == 'true' else Style.bad('failed') if ended else Style.warn('unfinished')
            say(f'  {name[:-6]}  {state:<10}  {script.group(1) if script else "?"}')
        return 0
    raw = target.run(f'cat "$DATA/console/out/"{shlex.quote(arguments.run)}.jsonl')
    if arguments.raw: sys.stdout.write(raw.decode(errors='replace')); return 0
    viewer = Run(options=argparse.Namespace(verbose=arguments.verbose))
    for line in raw.splitlines():
        if line.strip(): viewer.take(line)
    say(Style.ok('ok') if viewer.ended() and viewer.status is None else Style.bad(viewer.reason or 'unfinished'))
    return 0

def command_open(target, arguments):
    target.require_apelin(); target.open_app(fresh=arguments.fresh)
    say('opened' if target.app_running() else Style.bad('the app is not running after the launch')); return 0

def command_kill_host(target, arguments):
    target.require_apelin(); old, new = target.kill_session_host()
    say(f'killed the session host {old}; ' + (f'the proxy started {new}' if new else 'no new one yet (it starts again when it has work)')); return 0

def command_exec(target, arguments):
    words = arguments.words[1:] if arguments.words[:1] == ['--'] else arguments.words
    if not words: raise HarnessError('usage: device.py exec [--root] -- <command>')
    target.gather()
    res = target.run(' '.join(words), root=arguments.root, check=False, timeout=arguments.timeout)
    sys.stdout.write(res.stdout.decode(errors='replace')); sys.stderr.write(res.stderr.decode(errors='replace'))
    return res.returncode

def command_shell(target, arguments): return target.interactive(root=arguments.root)

def command_crashes(target, arguments):
    target.gather()
    folder = '$( [ -d /rootfs/private/var/mobile/Library/Logs/CrashReporter ] && echo /rootfs/private/var/mobile/Library/Logs/CrashReporter || echo /private/var/mobile/Library/Logs/CrashReporter )'
    names = target.text(f'dir={folder}; cd "$dir" && ls -t 2>/dev/null | grep -E "^({"|".join(re.escape(p) for p in CRASH_PREFIXES)})" | head -n {arguments.last}', root=True, check=False).split()
    if not names: say('no crash reports from Apelin, apelind, its workers, or the kernel'); return 0
    dest = target.results_folder / 'crashes'
    for name in names:
        extra = ''
        if arguments.pull:
            dest.mkdir(parents=True, exist_ok=True)
            (dest / name).write_bytes(target.run(f'dir={folder}; cat "$dir/"{shlex.quote(name)}', root=True))
            extra = Style.dim(f'  → {(dest / name).relative_to(ROOT)}')
        say(f'  {name}{extra}')
    if not arguments.pull: note('pass --pull to copy them to the Mac; match the dSYM by UUID (dwarfdump --uuid), then atos -o <dSYM DWARF> -l 0x100000000 <0x100000000 + imageOffset>')
    return 0

def command_screenshot(target, arguments):
    if not target.machine: raise HarnessError('screenshots come from vphone-launchpad; this target is not a known vphone')
    res = guest_rpc(target.machine, 'screen.screenshot', timeout=60) or {}
    if not (encoded := res.get('image') or res.get('data') or res.get('base64') or res.get('jpeg')): raise HarnessError('the guest answered no image')
    target.results_folder.mkdir(parents=True, exist_ok=True)
    path = Path(arguments.output) if arguments.output else target.results_folder / f'screen-{datetime.datetime.now():%Y%m%d-%H%M%S}.jpg'
    path.write_bytes(base64.b64decode(encoded)); say(str(path)); return 0

def command_logs(target, arguments):
    if not target.machine: raise HarnessError('a bounded log capture comes from vphone-launchpad; this target is not a known vphone')
    params = {'seconds': arguments.seconds, 'max_lines': arguments.lines, **({'process': arguments.process} if arguments.process else {})}
    res = guest_rpc(target.machine, 'logs.syslog', params, timeout=arguments.seconds + 30) or {}
    lines = res.get('lines') or res.get('entries') or []
    for line in lines: say(line if isinstance(line, str) else compact(line, 400))
    if not lines: note('nothing logged in that window')
    return 0

def command_address(target, arguments): print(target.host); return 0

def command_lint(_, arguments):
    problems = lint()
    for p in problems: print(f'error: Documents/Console/device-harness.json: {p}', file=sys.stderr)
    if not problems: print(f'ok: device-harness.json covers the {len(script_names())} scripts in Documents/Console/scripts/')
    return 1 if problems else 0


# MARK: CLI

_flag, _opt = (lambda *a, **k: (a, {'action': 'store_true', **k})), (lambda *a, **k: (a, k))
RUNNER_ARGS = (
    _flag('-v', '--verbose', help='every event and expect, not just the outline'),
    _opt('--timeout', type=float, help='seconds a script may run (default: its entry, else 900)'),
    _flag('--keep', help="skip each script's cleanup"),
    _flag('--no-setup', help='skip setup, checks and cleanup: drop the script as it is'),
    _flag('--force', help='run whatever the device lacks'),
    _flag('--stop', help='stop at the first failure'),
    _opt('--poll', type=float, default=0.5, help=argparse.SUPPRESS),
)
SUBCOMMANDS = (
    ('status', command_status, 'what is installed, registered and running', False, ()),
    ('run', command_run, 'run console scripts by name or path', True, (_opt('scripts', nargs='+'),)),
    ('suite', command_suite, 'run a suite from device-harness.json', True, (_opt('suite', nargs='?', default='smoke'),)),
    ('call', command_call, 'one operation; prints its response', True, (_opt('op'), _opt('request', nargs='?', help='the request as JSON'), _opt('--follow', dest='follow', action='store_true', default=None), _opt('--no-follow', dest='follow', action='store_false'))),
    ('list', command_list, 'the scripts, their needs and suites (--check: against the device)', False, (_flag('--check'),)),
    ('out', command_out, 'the latest runs on the device, or one run', False, (_opt('run', nargs='?', help='a runID'), _opt('--last', type=int, default=10), _flag('--raw'), _flag('-v', '--verbose'))),
    ('install', command_install, 'install built packages or overlay Apelin.app over ssh', False, (
        _opt('debs', nargs='*'), _opt('--app', metavar='BUNDLE', help='sign, verify, and overlay Apelin.app onto the installed app'),
        _flag('--extensions', help='the development extensions'), _flag('--agent-tools', help='the agent tool extensions'),
        _flag('--all', help='Apelin and every extension'),
        _opt('--launch', dest='launch', action='store_true', default=None, help='launch Apelin after installing'),
        _opt('--no-launch', dest='launch', action='store_false', help='do not launch Apelin after installing'),
    )),
    ('open', command_open, 'bring Apelin to the front (it reads its inbox)', False, (_flag('--fresh', help='quit it first, so the launch reads the inbox'),)),
    ('kill-host', command_kill_host, 'kill the session host by its pid, as a resume test does', False, ()),
    ('exec', command_exec, 'run a command (DATA and JB are set)', False, (_flag('--root'), _opt('--timeout', type=float, default=300), _opt('words', nargs=argparse.REMAINDER, metavar='command'))),
    ('shell', command_shell, 'an interactive shell', False, (_flag('--root'),)),
    ('crashes', command_crashes, "Apelin's crash reports and kernel panics", False, (_flag('--pull', help='copy them to build/Device/<target>/crashes/'), _opt('--last', type=int, default=10))),
    ('screenshot', command_screenshot, "the vphone's screen, to build/Device/<target>/", False, (_opt('-o', '--output'),)),
    ('logs', command_logs, "a bounded capture of the vphone's log", False, (_opt('--seconds', type=int, default=10), _opt('--process', help='apelind, Apelin, apelin-build, …'), _opt('--lines', type=int, default=500))),
    ('address', command_address, "print the target's address (for make vphone)", False, ()),
    ('lint', command_lint, 'check device-harness.json against the scripts (make check)', False, ()),
)

def build_parser():
    parser = argparse.ArgumentParser(
        prog='device.py', description='Drive Apelin on a vphone or a device: run console scripts and suites, install, inspect.',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog='examples:\n  device.py status / suite smoke / run i1-smoke terminal / call toolchainStatus\n'
               '  device.py install --all | install <pkg.deb> --launch | install --app Apelin.app --launch\n  device.py out')
    parser.add_argument('--machine', help='a vphone by name (or VPHONE)')
    parser.add_argument('--host', help='a vphone or device on port 22 (or VPHONE_HOST)')
    commands = parser.add_subparsers(dest='command', required=True)
    for name, handler, help_text, is_runner, args in SUBCOMMANDS:
        sub = commands.add_parser(name, help=help_text)
        for flags, kwargs in (*args, *(RUNNER_ARGS if is_runner else ())): sub.add_argument(*flags, **kwargs)
        sub.set_defaults(handler=handler)
    return parser

def main():
    arguments = build_parser().parse_args()
    try:
        offline = arguments.command == 'lint' or (arguments.command == 'list' and not arguments.check)
        return arguments.handler(None if offline else Target.resolve(arguments), arguments)
    except HarnessError as error: print(Style.bad(f'error: {error}'), file=sys.stderr); return 2
    except KeyboardInterrupt: return 130

if __name__ == '__main__': sys.exit(main())
