#!/usr/bin/env python3
"""Validate development extensions, optionally build templates on macOS, or package the template archive."""

from __future__ import annotations

import argparse, io, json, os, re, shutil, subprocess, sys, tarfile, tempfile, uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parent.parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(REPOSITORY / "Documents" / "Schemas" / "Tools"))
import apelin_schema as schema  # noqa: E402

PREFIX = {"rootless": "/var/jb", "roothide": ""}
PAGES = "https://owngoal-dev.github.io/Apelin/"
SITE = REPOSITORY / "Documents" / "Site"
SEMVER = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?")
SPDX_SUFFIXES = {".c", ".h", ".m", ".mm", ".swift", ".tbd"}
SPDX_REQUIRED = "SPDX-License-Identifier: MIT"


def check_spdx_headers(extension: Path) -> list[str]:
    errors: list[str] = []
    for folder_name in ("templates", "support"):
        folder = extension / folder_name
        if not folder.is_dir():
            continue
        for file in sorted(folder.rglob("*")):
            if not file.is_file() or file.suffix not in SPDX_SUFFIXES:
                continue
            head = file.read_text(encoding="utf-8", errors="replace").splitlines()[:3]
            if not any(SPDX_REQUIRED in line for line in head):
                rel = file.relative_to(extension).as_posix()
                errors.append(
                    f"{rel}: missing '{SPDX_REQUIRED}' in first 3 lines "
                    f"(generated projects must preserve the MIT license header)"
                )
    return errors


def write_digests(extension: Path) -> None:
    path = extension / "manifest.json"
    manifest, text = schema.load_json(path), path.read_text()
    for tpl in manifest["templates"]:
        digest = schema.template_digest(extension / tpl["directory"], tpl["files"])
        pat = re.compile(r'("id": "%s",.*?"digest": ")sha256:[0-9a-f]{64}(")' % re.escape(tpl["id"]), re.S)
        text, count = pat.subn(lambda m: m.group(1) + digest + m.group(2), text, count=1)
        if count != 1:
            raise SystemExit(f"{path}: could not place the digest of {tpl['id']}")
    path.write_text(text)


def sample_values(manifest: dict, template: dict) -> dict:
    product = next((p["default"] for p in template["parameters"] if p["name"] == "productName"), "Sample")
    ident = f"com.example.{product.lower()}"
    return {
        "projectName": f"{product} Project",
        "projectID": str(uuid.uuid5(uuid.NAMESPACE_URL, f"apelin:{manifest['id']}:{template['id']}")),
        "bundleID": ident, "packageID": ident, "deploymentTarget": "16.0",
        "architectures": manifest["requirements"]["architectures"],
        "templateExtensionID": manifest["id"], "templateID": template["id"],
        "templateVersion": manifest["version"], "templateDigest": template["digest"],
        "toolchainID": "clt-27.0-sample", "toolchainDigest": "sha256:" + "1" * 64,
        "sdkID": "iPhoneOS27.0-00000000", "sdkDigest": "sha256:" + "2" * 64,
    }


def run(argv: list[str], *, check_stderr: bool = False) -> str:
    res = subprocess.run(argv, capture_output=True, text=True)
    if res.returncode != 0 or (check_stderr and res.stderr.strip()):
        raise SystemExit(f"command failed: {' '.join(argv)}\n{res.stdout}{res.stderr}")
    return res.stdout


def expand(root: Path, globs: list[str]) -> list[Path]:
    found: list[Path] = []
    for pat in globs:
        matches = sorted(root.glob(pat))
        if not matches:
            raise SystemExit(f"{root}: {pat} matches nothing")
        found += [m for m in matches if m.is_file()]
    return found


def reference_build(project_root: Path, extensions: dict[str, tuple[Path, dict]], out: Path) -> list[str]:
    project = schema.load_json(project_root / "apelin-project.json")
    xc = ["xcrun", "--sdk", "iphoneos"]
    sdk = run([*xc, "--show-sdk-path"]).strip()
    cfg, products = project["configurations"]["Release"], {p["id"]: p for p in project["products"]}
    swift, dt, built = project["language"] == "swift", project["deploymentTarget"], []
    pairs = lambda flag, vals: [x for v in vals for x in (flag, v)]
    tool_base = lambda arch: ([*xc, "swiftc", "-sdk", sdk, "-target", f"{arch}-apple-ios{dt}"] if swift
                              else [*xc, "clang", "-isysroot", sdk, "-arch", arch, f"-mios-version-min={dt}"])

    for bootstrap, archs in project["architectures"].items():
        build_id, work = f"20261017.1-{bootstrap}", out / bootstrap
        work.mkdir(parents=True)
        outputs, bundles, slices, objects = {}, {}, {}, {}

        for step in project["build"]["steps"]:
            stype = step["type"]
            if stype == "script":
                raise SystemExit("templates must not carry script steps")
            product = products[step["product"]]
            pid = product["id"]
            includes, stub_dirs, rpaths = [], [], []
            for sup in product.get("extensionSupport", []):
                ext_root, ext_manifest = extensions[sup["extension"]]
                comp = ext_manifest["support"][sup["component"]]
                includes += [str(ext_root / d) for d in comp.get("includeDirectories", [])]
                if stub := comp.get("linkStubDirectories", {}).get(bootstrap):
                    stub_dirs.append(str(ext_root / stub))
                rpaths += [r.replace("@PREFIX@", PREFIX[bootstrap]) for r in comp.get("rpaths", {}).get(bootstrap, [])]
            defines = {
                "APELIN_BUILD_ID": f'"{build_id}"', "APELIN_PACKAGE_ID": f'"{project["package"]["id"]}"',
                "APELIN_VERSION": f'"{project["package"]["version"]}"', "APELIN_PRODUCT_NAME": f'"{product["name"]}"',
                f"APELIN_BOOTSTRAP_{bootstrap.upper()}": "1", "APELIN_CONFIGURATION_RELEASE": "1", **cfg.get("defines", {}),
            }

            if stype == "compile":
                sources = expand(project_root, product["sources"])
                for arch in archs:
                    if swift:
                        obj = work / f"{pid}-{arch}.o"
                        run([*tool_base(arch), "-wmo", "-c", "-module-name", product["name"],
                             "-O" if cfg["optimization"] != "0" else "-Onone", "-debug-prefix-map", f"{project_root}=.",
                             *(["-g"] if cfg["debugInfo"] else []),
                             *[f"-D{k}" for k in defines if k.startswith(("APELIN_BOOTSTRAP_", "APELIN_CONFIGURATION_"))],
                             *cfg.get("swiftFlags", []), *step.get("flags", []), *map(str, sources), "-o", str(obj)])
                        objects[(pid, arch)] = [obj]
                    else:
                        base = [*tool_base(arch), f"-O{cfg['optimization']}", "-Wall", "-Wextra",
                                "-Werror=unguarded-availability-new", "-fvisibility=hidden", f"-ffile-prefix-map={project_root}=.",
                                *(["-g"] if cfg["debugInfo"] else []), *(["-fobjc-arc"] if product.get("objcARC") else []),
                                *[f"-D{k}={v}" for k, v in defines.items()],
                                *[f"-I{project_root / h}" for h in product.get("headerSearchPaths", [])],
                                *[f"-I{i}" for i in includes], *cfg.get("cFlags", []), *step.get("flags", [])]
                        objects[(pid, arch)] = [work / f"{pid}-{arch}-{s.stem}.o" for s in sources]
                        for src, obj in zip(sources, objects[(pid, arch)]):
                            run([*base, "-c", str(src), "-o", str(obj)])
            elif stype == "link":
                slices[pid] = []
                for arch in archs:
                    binary = work / f"{pid}-{arch}"
                    if swift:
                        flags = pairs("-framework", product.get("frameworks", []))
                    else:
                        kind = product["type"]
                        kflags = (["-dynamiclib", "-install_name", product.get("installName", f"@rpath/{product['name']}.dylib")]
                                  if kind == "dylib" else (["-bundle"] if kind == "bundle" else []))
                        flags = [*kflags, *[f"-L{d}" for d in stub_dirs], *[f"-F{d}" for d in stub_dirs],
                                 *[f"-Wl,-rpath,{r}" for r in rpaths], *pairs("-framework", product.get("frameworks", [])),
                                 *pairs("-weak_framework", product.get("weakFrameworks", [])),
                                 *[f"-l{lib}" for lib in product.get("libraries", [])]]
                    run([*tool_base(arch), *flags, *cfg.get("linkFlags", []), *step.get("flags", []),
                         *map(str, objects[(pid, arch)]), "-o", str(binary)])
                    slices[pid].append(binary)
            elif stype == "bundle-resources":
                bundle = work / (product["name"] + (".app" if product["type"] == "app" else ".bundle"))
                bundle.mkdir()
                info = bundle / "Info.plist"
                shutil.copyfile(project_root / product["infoPlist"], info)
                run(["plutil", "-lint", str(info)])
                ver = project["package"]["version"]
                for k, v in (("CFBundleExecutable", product["name"]), ("CFBundleShortVersionString", ver),
                             ("CFBundleVersion", ver), ("MinimumOSVersion", dt)):
                    run(["plutil", "-replace", k, "-string", v, str(info)])
                for res in expand(project_root, product.get("resources", [])):
                    target = bundle / res.name
                    shutil.copyfile(res, target)
                    if res.suffix == ".plist":
                        run(["plutil", "-convert", "xml1", str(target)])
                bundles[pid] = bundle
            elif stype == "lipo":
                merged = (bundles[pid] if pid in bundles else work) / product["name"]
                run(["lipo", "-create", *map(str, slices[pid]), "-output", str(merged)])
                outputs[pid] = merged
            elif stype == "dsym":
                dsym = work / (product["name"] + ".dSYM")
                run(["dsymutil", str(outputs[pid]), "-o", str(dsym)], check_stderr=True)
                dwarf = next((dsym / "Contents" / "Resources" / "DWARF").iterdir())
                if sorted(run(["dwarfdump", "--uuid", str(outputs[pid])]).split()[1::4]) != sorted(run(["dwarfdump", "--uuid", str(dwarf)]).split()[1::4]):
                    raise SystemExit("dSYM UUIDs differ from the product's")
            elif stype == "strip":
                run(["strip", "-S" if step.get("style") == "debug" else "-x", str(outputs[pid])])
            elif stype == "sign":
                flag = "-S"
                if "entitlements" in product:
                    ent = project_root / product["entitlements"]
                    run(["plutil", "-lint", str(ent)])
                    flag = f"-S{ent}"
                run(["ldid", flag, "-Cadhoc", str(outputs[pid])])

        for entry in project["package"]["layout"]:
            if "product" in entry and entry["product"] not in outputs:
                raise SystemExit(f"layout names {entry['product']}, which was not built")
        for path in outputs.values():
            archs_built = run(["lipo", "-archs", str(path)]).split()
            if sorted(archs_built) != sorted(archs):
                raise SystemExit(f"{path}: built {archs_built}, expected {archs}")
            links = "".join(f"\n      links {l.split(' (')[0].strip()}" for l in run(["otool", "-L", str(path)]).splitlines()[1:]
                            if "substrate" in l.lower() or "Preferences" in l)
            built.append(f"{bootstrap}: {path.name} [{' '.join(archs_built)}]{links}")
    return built


def validate_extensions(write_digests_flag: bool, no_build: bool) -> dict[str, tuple[Path, dict]] | None:
    extensions: dict[str, tuple[Path, dict]] = {}
    failures = 0
    for ext in sorted(p for p in HERE.iterdir() if p.is_dir() and (p / "manifest.json").is_file()):
        if write_digests_flag:
            write_digests(ext)
        manifest = schema.load_json(ext / "manifest.json")
        errors = schema.validate_manifest(manifest)
        if manifest.get("id") != ext.name:
            errors.append(f"id {manifest.get('id')} differs from the folder name")
        errors += [f"license {l['path']} is missing" for l in manifest.get("licenses", []) if not (ext / l["path"]).is_file()]
        for name, comp in manifest.get("support", {}).items():
            errors += [f"support {name}: {d} is missing" for d in comp.get("includeDirectories", []) if not (ext / d).is_dir()]
            for bootstrap, d in comp.get("linkStubDirectories", {}).items():
                stubs = list((ext / d).rglob("*.tbd"))
                if not stubs:
                    errors.append(f"support {name}: no .tbd in {d}")
                expected = comp.get("installNames", {}).get(bootstrap)
                for stub in stubs:
                    text = stub.read_text()
                    for sym in comp.get("symbols", []):
                        bare = re.sub(r"^_OBJC_(META)?CLASS_\$_|^_OBJC_IVAR_\$_", "", sym) if sym.startswith("_OBJC_") else sym[1:]
                        if bare not in text:
                            errors.append(f"support {name}: {stub.name} does not declare {sym}")
                    if expected and f"'{expected}'" not in text:
                        errors.append(f"support {name}: {stub.name} install name is not {expected}")
        if not errors:
            errors += [e for tpl in manifest["templates"] for e in schema.check_template(ext, tpl)]
        errors += check_spdx_headers(ext)
        if errors:
            failures += 1
            print(f"FAIL {ext.name}\n" + "\n".join(f"  {e}" for e in errors))
            continue
        extensions[manifest["id"]] = (ext, manifest)
        print(f"ok   {ext.name} {manifest['version']}: {len(manifest['templates'])} template(s)")
    if failures:
        return None

    with tempfile.TemporaryDirectory(prefix="apelin-w6a-templates.", dir="/private/tmp") as scratch:
        for ext, manifest in extensions.values():
            for tpl in manifest["templates"]:
                dest = Path(scratch) / manifest["id"] / tpl["id"]
                dest.parent.mkdir(parents=True, exist_ok=True)
                schema.instantiate(ext, manifest, tpl, sample_values(manifest, tpl), dest)
                digests, project = schema.project_digests(dest), schema.load_json(dest / "apelin-project.json")
                icon = f"icons/{manifest['id']}.png"
                if project["package"].get("icon") != PAGES + icon or not (SITE / icon).is_file():
                    failures += 1
                    print(f"FAIL {manifest['id']}/{tpl['id']}: package.icon is not {PAGES}{icon}, a file in Documents/Site")
                    continue
                print(f"ok   {manifest['id']}/{tpl['id']}: generated project valid\n"
                      f"       build      {digests['build']['digest']}\n"
                      f"       packaging  {digests['packaging']['digest']}")
                if not no_build and not (project["language"] == "swift" and shutil.which("xcrun") is None):
                    for line in reference_build(dest, extensions, Path(scratch) / "build" / manifest["id"] / tpl["id"]):
                        print(f"       built {line}")
    return None if failures else extensions


def build_archive(extensions: dict[str, tuple[Path, dict]], version: str, output_dir: Path) -> None:
    files, catalog_exts = {}, []
    for ext, manifest in sorted(extensions.values(), key=lambda pair: pair[0]):
        catalog_exts.append({"id": manifest["id"], "version": manifest["version"], "templates": manifest["templates"]})
        for file in sorted(ext.rglob("*")):
            if file.is_symlink():
                raise ValueError("template archives must not contain symbolic links")
            if file.is_file():
                files[file.relative_to(HERE).as_posix()] = file.read_bytes()
    files["catalog.json"] = (json.dumps({
        "formatVersion": 1, "appVersion": version,
        "builtinTemplates": [{"id": "wiki.qaq.apelin.workspace/empty", "displayName": "Empty"}],
        "extensions": catalog_exts,
    }, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()

    output_dir.mkdir(parents=True, exist_ok=True)
    destination = output_dir / f"Apelin_{version}_Templates.tar.zst"
    with tempfile.TemporaryDirectory(prefix="apelin-templates-") as work:
        archive = Path(work) / "templates.tar"
        with tarfile.open(archive, "w", format=tarfile.PAX_FORMAT) as tar:
            for name, data in sorted(files.items()):
                info = tarfile.TarInfo(name)
                info.size, info.mode, info.mtime = len(data), 0o644, 0
                tar.addfile(info, io.BytesIO(data))
        compressed = subprocess.check_output(["zstd", "-q", "-T1", "-19", "-c", str(archive)])
        decoded = subprocess.check_output(["zstd", "-q", "-d", "-c"], input=compressed)
        if decoded != archive.read_bytes():
            raise ValueError("the compressed template archive did not round-trip")
        with tarfile.open(fileobj=io.BytesIO(decoded)) as tar:
            if {e.name: tar.extractfile(e).read() for e in tar.getmembers()} != files:
                raise ValueError("the archive does not contain exactly the template sources and licenses")
        staging = destination.with_name(destination.name + ".tmp")
        staging.write_bytes(compressed)
        os.replace(staging, destination)
    print(f"Packaged and verified {destination}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write-digests", action="store_true")
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--archive", action="store_true")
    parser.add_argument("--version")
    parser.add_argument("--output", type=Path, default=REPOSITORY / "build" / "Packages")
    args = parser.parse_args()
    if args.archive and (not args.version or not SEMVER.fullmatch(args.version)):
        parser.error("--archive requires a semantic --version")
    extensions = validate_extensions(args.write_digests, args.no_build or args.archive)
    if extensions is None:
        return 1
    if args.archive:
        build_archive(extensions, args.version, args.output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
