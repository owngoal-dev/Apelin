#!/usr/bin/env python3
"""Validate entitlements (GPU list, keychain isolation, forbidden keys) and LaunchDaemon root placeholders.

Usage:
  check-plists.py gpu <entitlements.plist>...
  check-plists.py entitlements <entitlements.plist>...
  check-plists.py launchd <daemon.plist>... [--substituted-by <script>]...
"""

import argparse
import os
import plistlib
import subprocess
import sys

GPU_KEYS = ("com.apple.security.iokit-user-client-class", "com.apple.security.exception.iokit-user-client-class")
GPU_REQUIRED = (
    "AGXCommandQueue", "AGXDevice", "AGXDeviceUserClient", "AGXSharedUserClient",
    "AGXGLContext", "AppleParavirtDeviceUserClient", "IOAccelerator", "IOAccelContext",
    "IOAccelContext2", "IOAccelDevice", "IOAccelDevice2", "IOAccelSharedUserClient",
    "IOAccelSharedUserClient2", "IOAccelSubmitter2", "IOGPUDeviceUserClient",
    "IOSurfaceRootUserClient", "IOSurfaceAcceleratorClient", "IOSurfaceAcceleratorParavirtClient",
    "IOMobileFramebufferUserClient", "AppleJPEGDriverUserClient", "H11ANEInDirectPathClient",
    "AppleVirtIONeuralEngineDeviceUserClient", "IOHIDLibUserClient", "IOHIDEventServiceFastPathUserClient",
)
FORBIDDEN_ENTITLEMENTS = {
    "com.apple.system-task-ports.read": (
        "reading process image lists via task ports panicked iOS 27.0.1 (vm_entry_lock.c:168); keep removed"
    ),
    "com.apple.keystore.device": (
        "device unlock must go through the icli CLI only, never in-process keybag access"
    ),
}
KEYCHAIN_GROUP_ALLOWLIST = {
    "apelin-agent": ["wiki.qaq.apelin.agent"],
    "apelin-environment": ["wiki.qaq.apelin.git"],
    "apelin-diagnostics": ["wiki.qaq.apelin.device-passcode"],
}
PREFIX, ROOTFS = "@PREFIX@/", "@ROOTFS@/"
PATH_KEYS = ("RootDirectory", "WorkingDirectory", "StandardInPath", "StandardOutPath", "StandardErrorPath")
PATH_LIST_KEYS = ("WatchPaths", "QueueDirectories")
ENV_PATH_KEYS = ("CFFIXED_USER_HOME", "HOME", "TMPDIR")


def load_plist(path):
    with open(path, "rb") as f:
        raw = f.read()
    if not raw.strip():
        return {}
    try:
        return plistlib.loads(raw)
    except Exception:
        # Apple's plutil accepts XML comments containing '--' (e.g. `--session`),
        # which Python's strict Expat XML parser rejects.
        res = subprocess.run(["plutil", "-convert", "binary1", "-o", "-", path], capture_output=True, check=False)
        if res.returncode == 0:
            return plistlib.loads(res.stdout)
        raise


def entitlement_role(path):
    name = os.path.basename(path)
    for suffix in ("-entitlements.plist", ".entitlements", ".plist"):
        if name.endswith(suffix):
            return name[: -len(suffix)]
    return name


def check_entitlement_dict(path, ent, role=None):
    if not isinstance(ent, dict):
        return [f"{path}: entitlements root is not a dictionary"]
    role = entitlement_role(path) if role is None else role
    problems = []
    for key, why in FORBIDDEN_ENTITLEMENTS.items():
        if key in ent:
            problems.append(f"{path}: carries forbidden entitlement {key} — {why}")
    actual = ent.get("keychain-access-groups")
    expected = KEYCHAIN_GROUP_ALLOWLIST.get(role)
    if expected is not None:
        if actual != expected:
            problems.append(
                f"{path}: keychain-access-groups must be exactly {expected} for {role}, got {actual!r} "
                f"(each credential group is isolated to its single worker)"
            )
    elif actual is not None:
        problems.append(
            f"{path}: {role} must not carry keychain-access-groups (found {actual!r}); "
            f"only {', '.join(sorted(KEYCHAIN_GROUP_ALLOWLIST))} hold their respective keychain groups"
        )
    return problems


def cmd_entitlements(paths):
    if not paths:
        print("usage: check-plists.py entitlements <entitlements.plist>...", file=sys.stderr)
        return 64
    failed = False
    for path in paths:
        try:
            ent = load_plist(path)
        except Exception as err:
            print(f"error: {path}: could not parse plist: {err}", file=sys.stderr)
            return 66
        for msg in check_entitlement_dict(path, ent):
            print(f"error: {msg}", file=sys.stderr)
            failed = True
    if failed:
        return 65
    print(f"ok: entitlements isolation and forbidden-key checks clean across {len(paths)} plist(s)")
    return 0


def cmd_gpu(paths):
    if not paths:
        print("usage: check-plists.py gpu <entitlements.plist>...", file=sys.stderr)
        return 64
    failed = False
    for path in paths:
        ent = load_plist(path)
        for key in GPU_KEYS:
            val = ent.get(key)
            if not isinstance(val, list):
                msg = f"{key} is missing"
            elif missing := [c for c in GPU_REQUIRED if c not in val]:
                msg = f"{key} is missing {', '.join(missing)}"
            else:
                continue
            print(f"error: {path}: {msg} — required for GPU/IOSurface access", file=sys.stderr)
            failed = True
    if failed:
        return 65
    print(f"ok: the GPU list is whole in {len(paths)} entitlements file(s)")
    return 0


def launchd_paths(job):
    if "Program" in job:
        yield "Program", job["Program"]
    elif isinstance(job.get("ProgramArguments"), list) and job["ProgramArguments"]:
        yield "ProgramArguments[0]", job["ProgramArguments"][0]
    for key in PATH_KEYS:
        if key in job: yield key, job[key]
    for key in PATH_LIST_KEYS:
        for i, val in enumerate(job.get(key) or []): yield f"{key}[{i}]", val
    if isinstance(env := job.get("EnvironmentVariables"), dict):
        for key in ENV_PATH_KEYS:
            if key in env: yield f"EnvironmentVariables.{key}", env[key]
    if isinstance(ka := job.get("KeepAlive"), dict) and isinstance(ka.get("PathState"), dict):
        for p in ka["PathState"]: yield "KeepAlive.PathState", p
    if isinstance(socks := job.get("Sockets"), dict):
        for name, val in socks.items():
            for s in (val if isinstance(val, list) else [val]):
                if isinstance(s, dict) and "SockPathName" in s: yield f"Sockets.{name}.SockPathName", s["SockPathName"]
    if isinstance(ev := job.get("LaunchEvents"), dict) and isinstance(fs := ev.get("com.apple.fsevents.matching"), dict):
        for name, item in fs.items():
            if isinstance(item, dict) and "Path" in item: yield f"LaunchEvents.com.apple.fsevents.matching.{name}.Path", item["Path"]


def cmd_launchd(plists, scripts):
    substituted = False
    for s in scripts:
        with open(s, encoding="utf-8") as f:
            if "@ROOTFS@" in f.read():
                substituted = True
                break
    failed = False
    for path in plists:
        job = load_plist(path)
        found, uses_rootfs = ([] if isinstance(job, dict) else ["is not a launchd job dictionary"]), False
        if isinstance(job, dict):
            for where, val in launchd_paths(job):
                if not isinstance(val, str):
                    found.append(f"{where} is not a string")
                elif where in ("Program", "ProgramArguments[0]"):
                    if not val.startswith(PREFIX): found.append(f"{where} '{val}' must start with {PREFIX}")
                elif val.startswith(ROOTFS):
                    uses_rootfs = True
                elif not val.startswith(PREFIX):
                    found.append(f"{where} '{val}' names no root; use {ROOTFS}... or {PREFIX}...")
        if uses_rootfs and not substituted:
            found.append("uses @ROOTFS@ and no --substituted-by script fills it")
        for msg in found:
            print(f"error: {path}: {msg}", file=sys.stderr)
            failed = True
    return 1 if failed else 0


def main(argv=None):
    ap = argparse.ArgumentParser(description="Check entitlements and LaunchDaemon plists.")
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("gpu").add_argument("plists", nargs="*")
    sub.add_parser("entitlements").add_argument("plists", nargs="*")
    ld = sub.add_parser("launchd")
    ld.add_argument("plists", nargs="+")
    ld.add_argument("--substituted-by", action="append", default=[], dest="scripts")
    args = ap.parse_args(argv)
    if args.command == "gpu":
        return cmd_gpu(args.plists)
    if args.command == "entitlements":
        return cmd_entitlements(args.plists)
    return cmd_launchd(args.plists, args.scripts)


if __name__ == "__main__":
    sys.exit(main())
