#!/usr/bin/env python3
"""Check and prune `.xcstrings` catalogs and `InfoPlist.strings`.

Usage:
  check-strings.py check [<dir>...]
  check-strings.py catalog-keys <catalog> <intermediates-dir> [...]
  check-strings.py prune [--write] [--delete-orphans] <catalog> <source-root>...
Exit: 0 clean, 64 bad usage, 65 check failure, 66 parse/missing error.
"""
import argparse, json, os, re, subprocess, sys
from pathlib import Path

SKIP_DIRS = {".git", ".build", ".swiftpm", "DerivedData", "build", "Pods", "Carthage", "node_modules", ".index-build", "index-build"}
LANGUAGES = ("ar", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "vi", "zh-Hans", "zh-Hant")
SPECIFIER = re.compile(r"%(?:(\d+)\$)?[-+ 0#']*\d*(?:\.\d+)?(lld|llu|ld|lu|hhd|hd|d|i|u|x|X|@|f|g|e|s|c)")
SOURCE_SUFFIXES = (".swift", ".m", ".mm", ".h", ".xib", ".storyboard", ".intentdefinition", ".plist", ".stringsdict")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        print(f"error: {message}", file=sys.stderr)
        sys.exit(64)


def walk_catalogs(roots):
    catalogs, res_dirs = [], set()
    for root in roots:
        if os.path.isfile(root) and root.endswith(".xcstrings"):
            catalogs.append(root)
            continue
        for directory, subdirs, files in os.walk(root):
            subdirs[:] = [d for d in subdirs if d not in SKIP_DIRS]
            catalogs += [os.path.join(directory, f) for f in sorted(files) if f.endswith(".xcstrings")]
            if os.path.basename(directory) == "en.lproj" and "InfoPlist.strings" in files:
                res_dirs.add(os.path.dirname(directory))
    return sorted(catalogs), sorted(res_dirs)


def format_args(text):
    found, implicit = {}, 0
    for m in SPECIFIER.finditer(text.replace("%%", "")):
        pos = int(m.group(1)) if m.group(1) else (implicit := implicit + 1)
        conv = m.group(2)
        kind = "object" if conv == "@" else "cstring" if conv in ("s", "c") else "number"
        if found.setdefault(pos, kind) != kind: return None
    return found


def loc_values(loc):
    if unit := loc.get("stringUnit"): yield unit.get("value", "")
    for var in loc.get("variations", {}).values():
        for case in var.values(): yield from loc_values(case)


def is_translated(loc):
    if unit := loc.get("stringUnit"):
        return unit.get("state") == "translated" and bool(unit.get("value"))
    variations = loc.get("variations", {})
    return bool(variations) and all(is_translated(c) for v in variations.values() for c in v.values())


def strings_dict(path):
    res = subprocess.run(["plutil", "-convert", "json", "-o", "-", path], capture_output=True, check=False)
    if res.returncode != 0: raise ValueError(f"{path}: {res.stderr.decode(errors='replace').strip()}")
    return json.loads(res.stdout)


def strings_keys(path):
    return set(strings_dict(path))


def check_info_plist(directory):
    english = os.path.join(directory, "en.lproj", "InfoPlist.strings")
    if not os.path.isfile(english): return [], []
    eng_data = strings_dict(english)
    keys, problems, dot_hits = set(eng_data), [], []
    for k, v in eng_data.items():
        if "\u00b7" in k or "\u00b7" in str(v):
            dot_hits.append(f"{english}: {k!r} -> {v!r}")
    for lang in LANGUAGES:
        path = os.path.join(directory, f"{lang}.lproj", "InfoPlist.strings")
        if not os.path.isfile(path):
            problems.append(f"{path}: missing")
        else:
            data = strings_dict(path)
            if missing := keys - set(data):
                problems.append(f"{path}: has no {', '.join(sorted(missing))}")
            for k, v in data.items():
                if "\u00b7" in k or "\u00b7" in str(v):
                    dot_hits.append(f"{path}: {k!r} -> {v!r}")
    return problems, dot_hits


def cmd_check(roots):
    roots = roots or ["."]
    catalogs, res_dirs = walk_catalogs(roots)
    if not catalogs:
        print(f"error: no string catalog under {' '.join(roots)}", file=sys.stderr)
        return 66
    stale_hits, fmt_hits, untrans_hits, dot_hits = [], [], [], []
    try:
        for path in catalogs:
            strings = json.loads(Path(path).read_text(encoding="utf-8")).get("strings")
            if not isinstance(strings, dict): continue
            stale = []
            for key, entry in strings.items():
                if not isinstance(entry, dict): continue
                if entry.get("extractionState") == "stale": stale.append(key)
                if "\u00b7" in key:
                    dot_hits.append(f"{path}: key {key!r}")
                locs = entry.get("localizations", {})
                for lang, loc in locs.items():
                    for val in loc_values(loc):
                        if "\u00b7" in val:
                            dot_hits.append(f"{path}: {lang}: {key!r} -> {val!r}")
                if expected := format_args(key):
                    for lang, loc in locs.items():
                        for val in loc_values(loc):
                            actual = format_args(val)
                            if actual is None or any(expected.get(p) != k for p, k in actual.items()):
                                fmt_hits.append(f"{path}: {lang}: {key!r} -> {val!r}")
                if entry.get("shouldTranslate") is not False:
                    if missing := [l for l in LANGUAGES if not is_translated(locs.get(l, {}))]:
                        untrans_hits.append(f"{path}: {key!r} has no {', '.join(missing)}")
            if stale: stale_hits.append((path, stale))
        for folder in res_dirs:
            info_untrans, info_dots = check_info_plist(folder)
            untrans_hits += info_untrans
            dot_hits += info_dots
    except (OSError, ValueError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 66
    for path, keys in stale_hits:
        print(f"error: {path} carries {len(keys)} key(s) Xcode marked stale:", file=sys.stderr)
        for key in keys[:10]: print(f"    {key!r}", file=sys.stderr)
        if len(keys) > 10: print(f"    … and {len(keys) - 10} more", file=sys.stderr)
    if stale_hits: print("    Run `Scripts/check-strings.py prune <catalog> <source root> …`.", file=sys.stderr)
    for prefix, items, hint in (
        ("format arguments do not match the key", fmt_hits, "a reordered argument needs a position, as in %2$@ … %1$lld"),
        ("untranslated", untrans_hits, f"every string needs {', '.join(LANGUAGES)} besides English"),
        ("middle dot (\u00b7, U+00B7) in app copy", dot_hits, "never separate phrases with '\u00b7' (U+00B7); join with words or a locale comma instead"),
    ):
        for item in items: print(f"error: {prefix}: {item}", file=sys.stderr)
        if items: print(f"error: {hint}", file=sys.stderr)
    if stale_hits or fmt_hits or untrans_hits or dot_hits: return 65
    print(f"ok: {len(catalogs)} string catalog(s) clean (no stale keys, format args valid, no middle dots, {len(LANGUAGES)} languages + InfoPlist.strings)")
    return 0


def cmd_catalog_keys(pairs):
    if not pairs or len(pairs) % 2:
        print("usage: check-strings.py catalog-keys <catalog> <intermediates-dir> [...]", file=sys.stderr)
        return 64
    problems = []
    try:
        for catalog, folder in zip(pairs[::2], pairs[1::2]):
            strings = json.loads(Path(catalog).read_text(encoding="utf-8")).get("strings", {})
            keys, found = {}, False
            for directory, _, files in os.walk(folder):
                for name in files:
                    if not name.endswith(".stringsdata"): continue
                    found = True
                    data = json.loads(Path(directory, name).read_text(encoding="utf-8"))
                    source = data.get("source", "")
                    if not os.path.isfile(source): continue
                    for entry in data.get("tables", {}).get("Localizable", []):
                        if entry["key"]:
                            keys.setdefault(entry["key"], []).append(f"{source}:{entry.get('location', {}).get('startingLine', 0)}")
            if not found: raise ValueError(f"{folder}: no .stringsdata (is SWIFT_EMIT_LOC_STRINGS on?)")
            problems += [f"{sorted(set(ps))[0]}: {k!r} is not in {catalog}" for k, ps in sorted(keys.items()) if k not in strings]
    except (OSError, ValueError, KeyError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 66
    for p in problems: print(f"error: not in the catalog: {p}", file=sys.stderr)
    if problems:
        print("error: add each key to its catalog with every language", file=sys.stderr)
        return 65
    print(f"ok: every extracted string is in its catalog ({len(pairs) // 2} target(s))")
    return 0


def cmd_prune(catalog_path, source_roots, delete_orphans):
    sources = []
    for root in source_roots:
        for d, subdirs, files in os.walk(root):
            subdirs[:] = [s for s in subdirs if s not in SKIP_DIRS]
            for name in files:
                if name.endswith(SOURCE_SUFFIXES):
                    sources.append(Path(d, name).read_text(encoding="utf-8", errors="replace"))
    if not sources:
        print(f"error: no source files under {' '.join(source_roots)} — every key would look orphaned", file=sys.stderr)
        return 66
    raw = Path(catalog_path).read_text(encoding="utf-8")
    catalog = json.loads(raw)
    strings, kept, orphans, removed = catalog["strings"], [], [], []
    for key in list(strings):
        if strings[key].get("extractionState") != "stale": continue
        if any(f'"{key}"' in text for text in sources):
            strings[key]["extractionState"] = "manual"; kept.append(key)
        elif delete_orphans:
            del strings[key]; removed.append(key)
        else:
            strings[key]["extractionState"] = "manual"; orphans.append(key)
    out = json.dumps(catalog, indent=2, separators=(",", " : "), ensure_ascii=False) + ("\n" if raw.endswith("\n") else "")
    Path(catalog_path).write_text(out, encoding="utf-8")
    for tag, items in (("manual  ", kept), ("orphan? ", orphans), ("removed ", removed)):
        for key in items: print(f"{tag} {key}")
    print(f"{len(kept)} kept as manual, {len(orphans)} orphan candidates kept, {len(removed)} removed, {len(strings)} entries left")
    if orphans:
        print(f"\n{len(orphans)} key(s) appear in none of: {' '.join(source_roots)}\n"
              "Verify every target's sources were passed before re-running with --delete-orphans.", file=sys.stderr)
    return 0


def main(argv=None):
    parser = Parser(description="Check and prune .xcstrings catalogs.")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("check").add_argument("dirs", nargs="*")
    sub.add_parser("catalog-keys").add_argument("pairs", nargs="*")
    p = sub.add_parser("prune")
    p.add_argument("--write", action="store_true", help="write changes back (default)")
    p.add_argument("--delete-orphans", action="store_true")
    p.add_argument("catalog"); p.add_argument("source_roots", nargs="+")
    args = parser.parse_args(argv)
    if args.command == "check": return cmd_check(args.dirs)
    return cmd_catalog_keys(args.pairs) if args.command == "catalog-keys" else cmd_prune(args.catalog, args.source_roots, args.delete_orphans)


if __name__ == "__main__":
    sys.exit(main())
