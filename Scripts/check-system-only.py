#!/usr/bin/env python3
"""Fail when non-system code can reach root processes (apelind, apelin-log-reader).

Usage: check-system-only.py <ApelinKit> [--scratch-path <dir>]
         [--toolhost-scratch-path <dir>] [--diagnostics-scratch-path <dir>]
"""
import argparse, json, os, re, subprocess, sys
from pathlib import Path

KIT_SYSTEM_ONLY = {"ApelinCore", "ApelinProtocol"}
TOOLHOST_SYSTEM_ONLY = {"ApelinToolCore", "ApelinToolHost"}
ROOT_XCODE_TARGETS = {
    "Apelind": KIT_SYSTEM_ONLY | TOOLHOST_SYSTEM_ONLY,
    "WorkerLogReader": KIT_SYSTEM_ONLY | {"ApelinLogReaderWorker"},
}
LOG_READER_ROOT = "ApelinLogReaderWorker"
LOG_READER_CLOSURE = {"ApelinLogReaderWorker", "ApelinLogReader", "ApelinLogReaderSPI", "ApelinDiagnosticsCore"}
VENDORED_SOURCES = ("Apelind/Vendor/IrisinExternalClient",)
SYSTEM_MODULES = {"CIrisinExternalXPC", "CryptoKit", "Darwin", "Dispatch", "Foundation", "XPC"}


def fail(msg):
    print(f"error: check-system-only: {msg}", file=sys.stderr)
    sys.exit(1)


def dep_names(dep):
    for kind, val in dep.items():
        yield kind, (val[0] if isinstance(val, list) and val else val), (val[1] if isinstance(val, list) and len(val) > 1 else None)


def dump_package(path, scratch):
    cmd = ["swift", "package", "dump-package", "--package-path", path] + (["--scratch-path", scratch] if scratch else [])
    return json.loads(subprocess.run(cmd, check=True, capture_output=True, text=True).stdout)


def check_package(path, scratch, allowed):
    for target in dump_package(path, scratch)["targets"]:
        if target["name"] not in allowed: continue
        for dep in target.get("dependencies", []):
            for kind, name, _ in dep_names(dep):
                if kind == "product" or name not in allowed:
                    fail(f"{target['name']} depends on {name}: root processes take system code only")


def check_log_reader(path, scratch):
    targets = {t["name"]: t for t in dump_package(path, scratch)["targets"]}
    if LOG_READER_ROOT not in targets:
        fail(f"no {LOG_READER_ROOT} target in {path}")
    pending, seen = [LOG_READER_ROOT], set()
    while pending:
        name = pending.pop()
        if name in seen: continue
        seen.add(name)
        if name not in LOG_READER_CLOSURE:
            fail(f"{LOG_READER_ROOT} reaches {name}: apelin-log-reader takes system code only")
        for dep in targets[name].get("dependencies", []):
            for kind, dep_name, pkg in dep_names(dep):
                if kind == "product":
                    if pkg != "ApelinKit" or dep_name not in KIT_SYSTEM_ONLY:
                        fail(f"{name} depends on product {dep_name}: apelin-log-reader takes system code only")
                else:
                    pending.append(dep_name)


def check_project(project):
    text = Path(project, "project.pbxproj").read_text(encoding="utf-8")
    for name, allowed in ROOT_XCODE_TARGETS.items():
        m = re.search(r"/\* " + name + r" \*/ = \{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};", text, re.S)
        if not m: fail(f"no {name} target in the project")
        prods = re.search(r"packageProductDependencies = \((.*?)\);", m.group(1), re.S)
        linked = set(re.findall(r"/\* (\w+) \*/", prods.group(1))) if prods else set()
        if extra := linked - allowed:
            fail(f"{name} links {', '.join(sorted(extra))}; allowed: {', '.join(sorted(allowed))}")
    worker_targets = list(re.finditer(r"/\* (Worker\w+) \*/ = \{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};", text, re.S))
    if not worker_targets:
        fail("no Worker* native targets found in project.pbxproj")
    for m in worker_targets:
        name = m.group(1)
        prods = re.search(r"packageProductDependencies = \((.*?)\);", m.group(2), re.S)
        linked = set(re.findall(r"/\* (\w+) \*/", prods.group(1))) if prods else set()
        if "Dog" in linked:
            fail(f"{name} links Dog; only the app links Dog (workers write journals through ApelinCore/SessionJournal, never Dog)")


def check_vendored(repo):
    for rel in VENDORED_SOURCES:
        directory = os.path.join(repo, rel)
        if not os.path.isfile(os.path.join(directory, "LICENSE")):
            fail(f"{rel} has no LICENSE beside it")
        for root, _, files in os.walk(directory):
            for name in files:
                if not name.endswith(".swift"): continue
                for mod in re.findall(r"^\s*(?:@\w+\s+)*import\s+(\w+)", Path(root, name).read_text(encoding="utf-8"), re.M):
                    if mod not in SYSTEM_MODULES:
                        fail(f"{rel}/{name} imports {mod}; vendored code in apelind takes system modules only")


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("package")
    ap.add_argument("--project-only", action="store_true", help="only inspect Apelin.xcodeproj/project.pbxproj (fast static check)")
    for flag in ("--scratch-path", "--toolhost-scratch-path", "--diagnostics-scratch-path"): ap.add_argument(flag)
    args = ap.parse_args(argv)
    if args.project_only:
        check_project(args.package)
        print("ok: project.pbxproj target isolation clean (root targets system-only, no Dog in Worker* targets)")
        return
    packages = os.path.dirname(os.path.abspath(args.package))
    repo = os.path.dirname(packages)
    check_package(args.package, args.scratch_path, KIT_SYSTEM_ONLY)
    check_package(os.path.join(packages, "ApelinToolHost"), args.toolhost_scratch_path, TOOLHOST_SYSTEM_ONLY)
    check_log_reader(os.path.join(packages, "ApelinDiagnostics"), args.diagnostics_scratch_path)
    check_project(os.path.join(repo, "Apelin.xcodeproj"))
    check_vendored(repo)
    print("ok: apelind and apelin-log-reader link system code only")


if __name__ == "__main__":
    main()
