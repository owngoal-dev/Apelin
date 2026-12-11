#!/usr/bin/env python3
"""Validate entitlements GPU user-client classes and LaunchDaemon root placeholders.

Usage:
  check-plists.py gpu <entitlements.plist>...
  check-plists.py launchd <daemon.plist>... [--substituted-by <script>]...
"""

import argparse
import plistlib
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
PREFIX, ROOTFS = "@PREFIX@/", "@ROOTFS@/"
PATH_KEYS = ("RootDirectory", "WorkingDirectory", "StandardInPath", "StandardOutPath", "StandardErrorPath")
PATH_LIST_KEYS = ("WatchPaths", "QueueDirectories")
ENV_PATH_KEYS = ("CFFIXED_USER_HOME", "HOME", "TMPDIR")


def cmd_gpu(paths):
    if not paths:
        print("usage: check-plists.py gpu <entitlements.plist>...", file=sys.stderr)
        return 64
    failed = False
    for path in paths:
        ent = plistlib.load(open(path, "rb"))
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
    substituted = any("@ROOTFS@" in open(s, encoding="utf-8").read() for s in scripts)
    failed = False
    for path in plists:
        job = plistlib.load(open(path, "rb"))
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
    ld = sub.add_parser("launchd")
    ld.add_argument("plists", nargs="+")
    ld.add_argument("--substituted-by", action="append", default=[], dest="scripts")
    args = ap.parse_args(argv)
    return cmd_gpu(args.plists) if args.command == "gpu" else cmd_launchd(args.plists, args.scripts)


if __name__ == "__main__":
    sys.exit(main())
