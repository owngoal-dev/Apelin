#!/usr/bin/env python3
"""Compare Apple's software update catalog with reviewed toolchain releases in Support.swift.

Usage: check-apple-catalog.py <repository root>
Exit: 0 clean, 64 bad usage, 65 changes/issues found, 2 Apple catalog unreachable.
"""
import http.client, plistlib, re, sys, time, urllib.error, urllib.request, xml.parsers.expat
from pathlib import Path

CATALOG = (
    "https://swscan.apple.com/content/catalogs/others/index-27-26-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11"
    "-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog"
)
SUPPORT = "Packages/ApelinToolchain/Sources/ApelinToolchain/Support.swift"
VERSION = re.compile(r'(?:Command Line Tools (?:for Xcode )?|"SU_VERS"\s*=\s*")([0-9]+(?:\.[0-9]+)*)')
PACKAGE = re.compile(
    r'productID: "(?P<id>[^"]+)",\s*sha256: "[0-9a-f]{64}",\s*url: "(?P<url>[^"]+)",\s*size: (?P<size>[\d_]+),'
    r'\s*upstreamDigest: "[0-9a-f]{40}",(?P<withdrawn>(?:\s*//[^\n]*)*\s*withdrawn: true,)?',
)
UNREACHABLE = (urllib.error.URLError, http.client.HTTPException, OSError)


def fetch(url, headers=None):
    return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "Apelin catalog check", **(headers or {})}), timeout=60)


def served_size(url):
    for attempt in range(3):
        try:
            with fetch(url, {"Range": "bytes=0-0"}) as reply:
                return int(reply.headers["Content-Range"].rsplit("/", 1)[1])
        except urllib.error.HTTPError as err:
            if attempt == 2 or err.code not in (403, 404): raise
            time.sleep(10)


def reviewed(text):
    block = text.split("public static let releases: [CommandLineToolsRelease] = [", 1)[1].split("/// Releases looked at and refused", 1)[0]
    packages = {
        m["id"]: (re.search(r'version: "([^"]+)"', row).group(1), m["url"], int(m["size"]), m["withdrawn"] is not None)
        for row in re.split(r"\n\s*\.init\(\n", block)[1:] for m in PACKAGE.finditer(row)
    }
    if not packages: raise SystemExit(f"error: no package read from {SUPPORT}")
    return packages


def refused(text):
    retired = re.search(r"static let retired = \[([^\]]*)\]", text).group(1)
    return set(re.findall(r'^\s+"(\d+\.\d+)": "', text, re.M)) | set(re.findall(r'"([^"]+)"', retired))


def listed():
    products = {}
    for ident, product in plistlib.loads(fetch(CATALOG).read())["Products"].items():
        if not any(p.get("URL", "").endswith("/CLTools_Executables.pkg") for p in product.get("Packages", [])):
            continue
        addr = product.get("Distributions", {}).get("English")
        text = fetch(addr).read().decode("utf-8", "replace") if addr else ""
        products[ident] = m[1] if (m := VERSION.search(text)) else "unknown"
    return products


def main():
    if len(sys.argv) != 2:
        print("Usage: check-apple-catalog.py <repository root>", file=sys.stderr)
        return 64
    text = Path(sys.argv[1], SUPPORT).read_text(encoding="utf-8")
    packages, known = reviewed(text), refused(text)
    try:
        products = listed()
    except UNREACHABLE + (plistlib.InvalidFileException, xml.parsers.expat.ExpatError) as err:
        print(f"error: Apple's catalog could not be read: {err}", file=sys.stderr)
        return 2

    gone, moved = [], []
    for product, (version, address, size, withdrawn) in sorted(packages.items()):
        if withdrawn: continue
        try:
            length = served_size(address)
        except urllib.error.HTTPError as err:
            if err.code not in (403, 404):
                print(f"error: {version} could not be read: {err}", file=sys.stderr)
                return 2
            gone.append(f"- {version} (`{product}`): {err}")
            continue
        except UNREACHABLE as err:
            print(f"error: {version} could not be read: {err}", file=sys.stderr)
            return 2
        if length != size:
            moved.append(f"- {version} (`{product}`): {length} bytes, reviewed at {size}")

    unreviewed = [f"- {v} (`{p}`)" for p, v in sorted(products.items(), key=lambda kv: kv[1]) if p not in packages and v not in known]
    unlisted = [f"- {v} (`{p}`)" for p, (v, _, _, w) in sorted(packages.items()) if p not in products and not w]
    needed = False
    for title, lines in (
        ("Reviewed packages Apple no longer serves. No device can set these up:", gone),
        ("Reviewed packages Apple serves at another size:", moved),
        ("Releases Apple lists that nobody has reviewed:", unreviewed),
    ):
        if lines:
            needed = True
            print(f"{title}\n\n" + "\n".join(lines) + "\n")
    if needed and unlisted:
        print("Reviewed releases Apple no longer lists, offered from their recorded address:\n\n" + "\n".join(unlisted) + "\n")
    return 65 if needed else 0


if __name__ == "__main__":
    sys.exit(main())
