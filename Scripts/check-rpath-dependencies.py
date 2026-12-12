#!/usr/bin/env python3
"""Fail when a shipped Mach-O needs an @rpath/@executable_path/@loader_path library nothing provides.

Usage: check-rpath-dependencies.py <package root> <install prefix>
"""
import os, subprocess, sys

FLOOR_LIBRARIES = {}  # {system_rpath: {lib_name}} shipped on every iOS >= deployment floor
MUST_WEAK_LINK = {
    "ActivityKit.framework/ActivityKit": (
        "ActivityKit requires iOS 16.2+ while Apelin deploys to iOS 16.0; "
        "link with -weak_framework ActivityKit (LC_LOAD_WEAK_DYLIB) instead of strong LC_LOAD_DYLIB"
    ),
}
MACHO_MAGICS = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
LOAD_COMMANDS = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB"}


def is_macho(path):
    try:
        with open(path, "rb") as f:
            return f.read(4) in MACHO_MAGICS
    except OSError:
        return False


def load_commands(path):
    deps, rpaths, cmd = [], [], None
    for line in subprocess.run(["otool", "-l", path], check=True, capture_output=True, text=True).stdout.splitlines():
        w = line.split()
        if len(w) < 2: continue
        if w[0] == "cmd": cmd = w[1]
        elif w[0] == "name" and cmd in LOAD_COMMANDS: deps.append((w[1], cmd == "LC_LOAD_WEAK_DYLIB"))
        elif w[0] == "path" and cmd == "LC_RPATH": rpaths.append(w[1])
    return deps, rpaths


def executable_dir(path, root):
    parts = os.path.relpath(path, root).split(os.sep)
    for i in range(len(parts) - 1, -1, -1):
        if parts[i].endswith((".app", ".appex")):
            return os.path.join(root, *parts[: i + 1])
    return os.path.dirname(path)


def resolve(tpl, image, root, prefix):
    if tpl.startswith("@executable_path"):
        return os.path.normpath(executable_dir(image, root) + tpl[len("@executable_path"):])
    if tpl.startswith("@loader_path"):
        return os.path.normpath(os.path.dirname(image) + tpl[len("@loader_path"):])
    if tpl.startswith("/"):
        staged, inside = os.path.normpath(root + tpl), os.path.normpath(root + (prefix or "/"))
        if staged == inside or staged.startswith(inside + os.sep):
            return staged
    return None


def check_image_deps(shown, deps, rpaths, image, root, prefix):
    failures = []
    for name, weak in deps:
        if weak:
            continue
        for suffix, why in MUST_WEAK_LINK.items():
            if name == suffix or name.endswith("/" + suffix):
                failures.append(f"{shown}: strongly links {name} (not LC_LOAD_WEAK_DYLIB) — {why}")
        if name.startswith("@rpath/"):
            leaf = name[7:]
            ok = any(
                os.path.isfile(os.path.join(st, leaf)) if (st := resolve(rp, image, root, prefix)) is not None
                else leaf in FLOOR_LIBRARIES.get(rp.rstrip("/"), set())
                for rp in rpaths
            )
            if not ok:
                failures.append(f"{shown}: {name} resolves through none of its rpaths {rpaths or '(none)'}")
        elif name.startswith(("@executable_path", "@loader_path")):
            st = resolve(name, image, root, prefix)
            if st is None or not os.path.isfile(st):
                failures.append(f"{shown}: {name} is not in the package")
    return failures


def main():
    if len(sys.argv) != 3:
        sys.exit("Usage: check-rpath-dependencies.py <package root> <install prefix>")
    root, prefix = os.path.realpath(sys.argv[1]), sys.argv[2]
    failures, checked = [], 0
    for directory, _, files in os.walk(root):
        for filename in sorted(files):
            image = os.path.join(directory, filename)
            if os.path.islink(image) or not is_macho(image):
                continue
            checked += 1
            deps, rpaths = load_commands(image)
            shown = os.path.relpath(image, root)
            failures += check_image_deps(shown, deps, rpaths, image, root, prefix)
    if checked == 0:
        sys.exit("error: check-rpath-dependencies: no Mach-O under " + root)
    for f in failures:
        print("error: " + f, file=sys.stderr)
    if failures:
        sys.exit(65)
    print(f"check-rpath-dependencies: {checked} Mach-O files, every @rpath dependency resolves")


if __name__ == "__main__":
    main()
