#!/usr/bin/env python3
"""Inventory strong/weak system imports (and optional LLVM instruction decodes) in a research tree.

Reviewing a new Apple Command Line Tools package, without ever running its binaries
(`apelin-toolchain-probe compatibility` prints the table as it is):
  1. Check the package's source and digest, then run the opt-in StaticInventoryTests (Packages/ApelinToolchain) with
     APELIN_STATIC_PACKAGE, APELIN_STATIC_VERSION and APELIN_STATIC_WORKSPACE (a new private folder).
  2. Run this script on <workspace>/host-images with --instructions --cpu apple-a12 --cpu apple-a13. An instruction or
     address the reference decoder does not know is an incomplete audit, never a pass.
  3. Review missing instructions by component, then system imports, Swift's ABI and OS-dependent behaviour, linker stub
     formats, SDK headers, Swift interfaces and macro plugins: a CPU that decodes a compiler may still lack its libraries.
  4. Add the product and its evidence to ApelinToolchain/Support.swift, with the hosts and SDKs that really ran.
"""
import argparse, collections, functools, hashlib, json, struct, subprocess, sys, tempfile
from pathlib import Path

FEATURES = {
    "SHA3": {"eor3", "bcax", "rax1", "xar"}, "DotProd": {"udot", "sdot"},
    "SHA512": {"sha512h", "sha512h2", "sha512su0", "sha512su1"}, "LRCPC": {"ldapr", "ldaprb", "ldaprh"},
    "LRCPC2": {"ldapur", "ldapurb", "ldapurh", "ldapursb", "ldapursh", "ldapursw", "stlur", "stlurb", "stlurh"},
    "FlagM": {"cfinv", "rmif", "setf8", "setf16"}, "FHM": {"fmlal", "fmlal2", "fmlsl", "fmlsl2"},
    "FRINTTS": {"frint32x", "frint32z", "frint64x", "frint64z"}, "BF16": {"bfcvt", "bfcvtn", "bfcvtn2", "bfdot", "bfmmla"},
    "I8MM": {"smmla", "ummla", "usmmla", "usdot", "sudot"},
}
SELECTED = {m: feat for feat, names in FEATURES.items() for m in names}
_decoder_dirs = []


def imports(data):
    u32 = lambda off: struct.unpack_from("<I", data, off)[0]
    cmds, length = u32(16), u32(20)
    assert length <= len(data) - 32 and cmds <= length // 8
    libs, symbols, cursor = [], None, 32
    for _ in range(cmds):
        kind, size = u32(cursor), u32(cursor + 4)
        assert 8 <= size <= 32 + length - cursor
        if kind in (0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023):
            start = cursor + u32(cursor + 8)
            libs.append((data[start : data.index(0, start, cursor + size)].decode(), kind == 0x80000018))
        elif kind == 2:
            symbols = struct.unpack_from("<IIII", data, cursor + 8)
        cursor += size
    assert cursor == 32 + length
    if not symbols: return []
    table, count, strings, str_size = symbols
    assert table + count * 16 <= len(data) and strings + str_size <= len(data)
    result = []
    for i in range(count):
        name, kind, _, desc, _ = struct.unpack_from("<IBBHQ", data, table + i * 16)
        if kind & 0xE0 or kind & 0x0E or not kind & 1 or not name: continue
        ordinal = desc >> 8
        if not 1 <= ordinal <= len(libs): continue
        lib, weak_lib = libs[ordinal - 1]
        if not lib.startswith(("/usr/lib/", "/System/Library/")): continue
        assert name < str_size
        start = strings + name
        result.append((lib, data[start : data.index(0, start, strings + str_size)].decode(), weak_lib or bool(desc & 0x40)))
    return result


@functools.lru_cache(maxsize=1)
def decoder_tool():
    tmp = tempfile.TemporaryDirectory(prefix="apelin-instruction-decoder-")
    _decoder_dirs.append(tmp)
    exe = Path(tmp.name) / "inventory"
    clang = Path(subprocess.run(["xcrun", "--find", "clang"], check=True, capture_output=True, text=True).stdout.strip())
    src = Path(__file__).with_name("ToolchainInstructionInventory.c")
    subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-O2", "-Wall", "-Wextra", "-Werror", str(src), "-o", str(exe)], check=True, capture_output=True)
    return exe, clang.parent.parent / "lib/libLTO.dylib"


def instructions(path, cpus=()):
    exe, lib = decoder_tool()
    done = subprocess.run([str(exe), str(lib), str(path), *cpus], check=True, capture_output=True, text=True, timeout=300)
    if done.stderr.strip():
        raise ValueError("LLVM could not validate the requested CPU: " + done.stderr.strip())
    result, counts, examples = json.loads(done.stdout), collections.Counter(), []
    for mnemonic, count in result.pop("mnemonics").items():
        if feat := SELECTED.get(mnemonic):
            counts[f"{feat}:{mnemonic}"] += count
            if feat != "LRCPC" and len(examples) < 12:
                examples.append(dict(address=result["firstAddresses"][mnemonic], instruction=mnemonic))
    result.pop("firstAddresses")
    result.update(counts=dict(counts), examples=examples, decoder="LLVM C API")
    return result


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("tree", type=Path)
    ap.add_argument("--instructions", action="store_true", help="also disassemble host images with Apple LLVM")
    ap.add_argument("--cpu", action="append", default=[], help="compare decode for this LLVM CPU (implies --instructions)")
    args = ap.parse_args()
    root = args.tree.resolve(strict=True)
    manifest = json.loads((root / "manifest.json").read_text())
    libs = collections.defaultdict(lambda: {"strong": set(), "weak": set()})
    images, decoded = [], {}
    for rel in sorted(manifest["files"]):
        if rel.startswith("usr/lib/clang/"): continue
        path = (root / rel).resolve(strict=True)
        assert path.is_relative_to(root)
        with path.open("rb") as f:
            if f.read(4) != b"\xcf\xfa\xed\xfe": continue
        data = path.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        if digest != manifest["files"][rel]: raise ValueError("Image no longer matches its manifest: " + rel)
        recs = imports(data)
        img = {"path": rel, "sha256": digest, "systemImports": len(recs)}
        if args.instructions or args.cpu:
            print("Inspecting " + rel, file=sys.stderr, flush=True)
            if digest not in decoded: decoded[digest] = instructions(path, args.cpu)
            img["instructions"] = decoded[digest]
        images.append(img)
        for lib, sym, weak in recs: libs[lib]["weak" if weak else "strong"].add(sym)
    dyld_managed = []
    for lib, vals in libs.items():
        if "dyld_stub_binder" in vals["strong"]:
            vals["strong"].remove("dyld_stub_binder")
            dyld_managed.append(dict(image=lib, symbol="dyld_stub_binder"))
    out = {
        "version": manifest["source"]["version"], "inventoryOnly": manifest.get("inventoryOnly", False),
        "sourceSHA256": manifest["sourceSHA256"], "images": images, "dyldManagedSymbols": dyld_managed,
        "libraries": [dict(path=p, strong=sorted(v["strong"]), weak=sorted(v["weak"])) for p, v in sorted(libs.items())],
    }
    if args.instructions or args.cpu:
        out["instructionAuditComplete"] = all(
            img["instructions"]["referenceUnknown"] == 0 and all(c["missingAddresses"] == 0 for c in img["instructions"]["cpus"].values())
            for img in images
        )
    print(json.dumps(out, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
