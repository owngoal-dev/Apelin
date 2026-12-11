#!/usr/bin/env python3
"""Collect reviewed offline license notices into Apelin.app/Licenses.json.

Usage: collect-licenses.py --project <SRCROOT> --build-dir <BUILD_DIR> --output <Licenses.json>
"""
import argparse, hashlib, json, os, re, sys
from pathlib import Path

LICENSE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE)([-_.].*)?$", re.IGNORECASE)
PACKAGE_RESOLVED = os.path.join("Apelin.xcodeproj", "project.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved")
SKIPPED_DIRS = {".git", ".build", ".swiftpm", "Tests", "Test", "Example", "Examples", "docs", "Documentation", "node_modules", "Script", "Scripts", "Patches"}
GPL_FAMILY = re.compile(r"GNU (Affero |Lesser |Library )?General Public License|www\.gnu\.org/licenses/(a|l)?gpl", re.IGNORECASE)


def fail(msg):
    print(f"error: collect-licenses: {msg}", file=sys.stderr)
    sys.exit(1)


def read(path):
    return Path(path).read_text(encoding="utf-8", errors="strict").strip("\n") + "\n"


def entry(ident, name, version, url, text):
    item = {"id": ident, "name": name, "license": "", "url": url, "text": text}
    if version: item["version"] = version
    return item


def xcconfig_setting(path, key):
    for line in read(path).splitlines():
        head, sep, value = line.partition("=")
        if sep and head.strip() == key:
            return value.split("//")[0].strip()
    fail(f"{key} is missing from {path}")


def app_entry(project):
    manifest = json.loads(Path(project, "manifest.json").read_text(encoding="utf-8"))
    ver = xcconfig_setting(os.path.join(project, "Configuration", "Version.xcconfig"), "MARKETING_VERSION")
    return entry("app/Apelin", "Apelin", ver, manifest.get("homepage", ""), read(os.path.join(project, "LICENSE")))


def vendored_entries(project, checkouts):
    root, entries = os.path.join(project, "Licenses"), []
    for folder in sorted(os.listdir(root)):
        directory = os.path.join(root, folder)
        if not os.path.isdir(directory): continue
        notice_path, license_path = os.path.join(directory, "notice.json"), os.path.join(directory, "LICENSE")
        for req in (notice_path, license_path):
            if not os.path.isfile(req): fail(f"Licenses/{folder} lacks {os.path.basename(req)}")
        notice = json.loads(Path(notice_path).read_text(encoding="utf-8"))
        version = notice.get("version")
        if vf := notice.get("version_file"):
            p = os.path.join(checkouts or "", vf)
            if not checkouts or not os.path.isfile(p):
                fail(f"Licenses/{folder}: version_file {vf} is not in the package checkouts")
            version = read(p).strip()
        entries.append(entry("vendored/" + folder, notice["name"], version, notice.get("url", ""), read(license_path)))
    return entries


def stated_version(pkg, checkout, rule):
    path = os.path.join(checkout, rule["file"])
    if not os.path.isfile(path): fail(f"{pkg}: statedVersions file {rule['file']} is not in its checkout")
    found = re.findall(rule["pattern"], read(path))
    if len(found) != 1: fail(f"{pkg}: {rule['file']} states {len(found)} versions, expected one")
    return found[0]


def package_entries(pins, checkouts, excluded, stated):
    entries = []
    for pin in sorted(pins, key=lambda p: p["identity"]):
        loc = pin["location"]
        url = loc[:-4] if loc.endswith(".git") else loc
        pkg, state = url.rstrip("/").rsplit("/", 1)[-1], pin.get("state", {})
        version = state.get("version") or state.get("revision")
        checkout = os.path.join(checkouts, pkg)
        if not os.path.isdir(checkout): fail(f"{pkg} is pinned in Package.resolved but has no checkout under {checkouts}")
        if not state.get("version") and pin["identity"] in stated:
            version = stated_version(pkg, checkout, stated[pin["identity"]])
        found, skipped = [], excluded.get(pin["identity"], [])
        for directory, subdirs, files in os.walk(checkout):
            rel = os.path.relpath(directory, checkout)
            subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS and os.path.normpath(os.path.join(rel, d)) not in skipped)
            found += [os.path.join(directory, f) for f in sorted(files) if LICENSE_FILE.match(f) and not f.endswith(".template")]
        if not found: fail(f"{pkg} has no LICENSE, COPYING, or NOTICE file in its checkout")
        found.sort(key=lambda p: (os.path.dirname(p) != checkout, p))
        for path in found:
            rel_dir = os.path.relpath(os.path.dirname(path), checkout)
            stem = os.path.splitext(os.path.basename(path))[0]
            suffix = re.sub(r"^(LICEN[CS]E|COPYING|NOTICE)[-_.]?", "", stem, flags=re.IGNORECASE)
            name = pkg if rel_dir == "." else (f"{pkg} / {rel_dir} / {suffix}" if suffix else f"{pkg} / {rel_dir}")
            entries.append(entry(f"{pin['identity']}/{os.path.relpath(path, checkout)}", name, version if rel_dir == "." else None, url, read(path)))
    return entries


def gpl_exception(review, revisions, item, digest):
    if (exc := review.get("gplExceptions", {}).get(item["id"])) is None:
        return False
    if exc.get("sha256") != digest:
        fail(f"{item['id']} changed since its GPL-family exception was reviewed; review it again")
    if (pkg := exc.get("package")) is not None and revisions.get(pkg) != exc.get("revision"):
        fail(f"{item['id']}: {pkg} is not at the revision its GPL-family exception was reviewed for")
    if not exc.get("accepted"):
        fail(f"{item['id']}: its GPL-family exception records no acceptance")
    return True


def validate_review(review, pins, entries):
    revisions = {p["identity"]: p["state"].get("revision") for p in pins}
    for pkg, rev in review["binaryRevisions"].items():
        if revisions.get(pkg) != rev:
            fail(f"{pkg} binary changed; review its bundled components and update Licenses/review.json")
    actual, expected = {i["id"] for i in entries}, set(review["notices"])
    if len(actual) != len(entries) or actual != expected:
        fail(f"notice inventory changed; added={sorted(actual - expected)}, removed={sorted(expected - actual)}")
    if stale := set(review.get("gplExceptions", {})) - actual:
        fail(f"GPL-family exceptions for notices no longer collected: {sorted(stale)}; remove them")
    for item in entries:
        reviewed = review["notices"][item["id"]]
        digest = hashlib.sha256(item["text"].encode("utf-8")).hexdigest()
        if GPL_FAMILY.search(item["text"]) and not gpl_exception(review, revisions, item, digest):
            fail(f"{item['id']} carries GPL-family license text; the app does not ship GPL or LGPL code")
        if reviewed["sha256"] != digest:
            fail(f"{item['id']} license text changed; review before updating its hash")
        item["license"] = reviewed["license"]


def find_checkouts(build_dir):
    directory = os.path.abspath(build_dir)
    for _ in range(8):
        if os.path.isdir(cand := os.path.join(directory, "SourcePackages", "checkouts")):
            return cand
        if (parent := os.path.dirname(directory)) == directory: break
        directory = parent
    return None


def main():
    ap = argparse.ArgumentParser(description="Collect reviewed offline notices into Licenses.json.")
    for flag in ("--project", "--build-dir", "--output"): ap.add_argument(flag, required=True)
    args = ap.parse_args()
    resolved = os.path.join(args.project, PACKAGE_RESOLVED)
    pins = json.loads(Path(resolved).read_text(encoding="utf-8"))["pins"] if os.path.isfile(resolved) else []
    checkouts = find_checkouts(args.build_dir)
    if pins and not checkouts:
        fail(f"no SourcePackages/checkouts above {args.build_dir}; resolve the packages first")
    review = json.loads(Path(args.project, "Licenses", "review.json").read_text(encoding="utf-8"))
    excluded = {k: [os.path.normpath(p) for p in v] for k, v in review.get("excludedPaths", {}).items()}
    entries = [app_entry(args.project)] + vendored_entries(args.project, checkouts) + package_entries(pins, checkouts, excluded, review.get("statedVersions", {}))
    validate_review(review, pins, entries)
    os.makedirs(os.path.dirname(args.output), exist_ok=True)
    Path(args.output).write_text(json.dumps(entries, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"collect-licenses: {len(entries)} licenses -> {args.output}")


if __name__ == "__main__":
    main()
