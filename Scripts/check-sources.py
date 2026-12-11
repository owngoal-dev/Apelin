#!/usr/bin/env python3
"""Static source checks: accessibility, @objc+Data, persisted reads, shell rm, SF Symbols.

Usage: check-sources.py --root <repo> --ios-floor <ver> --app-root <dir> [--only <name>] <source-roots>...
Exports `swift_code_only(text: str) -> str` for `audit-objc-selectors.py`.
Exit: 0 clean, 64 bad usage, 65 findings, 66 missing path.
"""
import argparse, os, plistlib, re, sys
from pathlib import Path

ALL_CHECKS = ("accessibility", "objc-data", "persisted-reads", "shell-deletes", "symbols")
WALK_SKIP = {".git", ".build", ".swiftpm", "build", "DerivedData", "node_modules", ".claude"}
OBJC_ROOTS = {"Apelin", "Apelind", "Workers", "Shared", "Widgets", "Packages", "Extensions"}
PERSISTED_ROOTS = OBJC_ROOTS - {"Extensions"}
SELF = os.path.basename(__file__)
CONTAINERS = {"UIView", "UITableViewCell", "UICollectionViewCell", "UICollectionViewListCell",
              "UITableViewHeaderFooterView", "UICollectionReusableView", "UIStackView", "UIScrollView", "UIVisualEffectView"}
A11Y_DECL = re.compile(r"\b(class|extension)\s+(\w+)([^{]*)\{")
ASSIGN_LABEL = re.compile(r"(?<![\w.$])(?:self\.)?accessibilityLabel\s*=(?!=)")
ASSIGN_ELEMENT = re.compile(r"(?<![\w.$])(?:self\.)?isAccessibilityElement\s*=(?!=)")
DYNAMIC, DATA_TYPE, MEMBER_KW = re.compile(r"\bdynamic\b"), re.compile(r"\bData\b"), re.compile(r"\b(?:func|var|subscript)\b")
DECODE = re.compile(r"\b(?:decode|JSONFile\.read)\s*\(")
READ = re.compile(r"\b(?:decode|JSONFile\.read|load|credential|record)\s*\(|Data\(contentsOf:")
BARE_TRY = re.compile(r"\btry(?![?!])\b")
WALK = re.compile(r"\.(?:compactMap|map|flatMap|forEach)\s*(?:\([^)]*\))?\s*\{")
EMPTY_FALLBACK = re.compile(r"\?\?\s*(?:\[\]|\[:\]|[A-Z][A-Za-z0-9_]*\(\s*\))")
REMOVE = re.compile(r"""(?:^|[\s;&|('"`{])rm((?:\s+-[A-Za-z-]+)+)""")
RECURSIVE = re.compile(r"^-(?:[A-Za-z]*[rR][A-Za-z]*|-recursive)$")
CMD_END = re.compile(r";|&&|\|\||\||`|$")
EXPANSION = re.compile(r"(?<!\\)\$\$?(\{\{?)?([A-Za-z_][A-Za-z0-9_]*|[0-9])")
COREGLYPHS = Path("/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist")
SYMBOL_USE = re.compile(r'system(?:Name|Image|ImageName|SymbolName)\s*:\s*"([^"]+)"')


def swift_code_only(text: str) -> str:
    """Blank Swift comments and string literals while preserving exact byte offsets and newlines."""
    out, i, n, mode, interps = [], 0, len(text), "code", []
    while i < n:
        ch = text[i]
        if mode == "code":
            if text.startswith("//", i):
                end = n if (e := text.find("\n", i)) < 0 else e
                out.append(" " * (end - i)); i = end
            elif text.startswith("/*", i):
                depth, end = 0, i
                while end < n:
                    if text.startswith("/*", end): depth, end = depth + 1, end + 2
                    elif text.startswith("*/", end):
                        depth, end = depth - 1, end + 2
                        if depth == 0: break
                    else: end += 1
                out.append("".join("\n" if c == "\n" else " " for c in text[i:end])); i = end
            elif text.startswith('"""', i): mode, i = "multiline", i + 3; out.append("   ")
            elif ch == '"': mode, i = "string", i + 1; out.append(" ")
            elif interps and ch == ")" and interps[-1][1] == 0: mode, i = interps.pop()[0], i + 1; out.append(" ")
            else:
                if interps and ch in "()": interps[-1][1] += 1 if ch == "(" else -1
                out.append(ch); i += 1
        elif ch == "\\" and i + 1 < n:
            if text[i + 1] == "(": interps.append([mode, 0]); mode = "code"; out.append("  ")
            else: out.append(" \n" if text[i + 1] == "\n" else "  ")
            i += 2
        elif mode == "multiline" and text.startswith('"""', i): mode, i = "code", i + 3; out.append("   ")
        else:
            if mode == "string" and ch in '"\n': mode = "code"
            out.append("\n" if ch == "\n" else " "); i += 1
    return "".join(out)


def scan_accessibility(display, code, superclasses, labels, elements):
    bodies = []
    for m in A11Y_DECL.finditer(code):
        kind, name, inherits = m.group(1), m.group(2), m.group(3).strip()
        start, depth, end = code.index("{", m.end() - 1), 0, len(code)
        for idx in range(start, len(code)):
            depth += (code[idx] == "{") - (code[idx] == "}")
            if depth == 0: end = idx + 1; break
        bodies.append((start, end, name))
        if kind == "class" and inherits.startswith(":"):
            superclasses.setdefault(name, re.split(r"[,<\s]", inherits[1:].strip(), maxsplit=1)[0])
    owner = lambda pos: max(((s, nm) for s, e, nm in bodies if s <= pos < e), default=(0, None))[1]
    for m in ASSIGN_LABEL.finditer(code):
        if name := owner(m.start()): labels.setdefault(name, []).append((display, code.count("\n", 0, m.start()) + 1))
    for m in ASSIGN_ELEMENT.finditer(code):
        if name := owner(m.start()): elements.add(name)


def check_objc_data(code, rel):
    problems = []
    for m in DYNAMIC.finditer(code):
        depth, is_prop, i = 0, None, m.start()
        while i < len(code):
            ch = code[i]
            if is_prop is None and (kw := MEMBER_KW.match(code, i)): is_prop = kw.group() == "var"
            depth += (ch in "([") - (ch in ")]")
            if depth == 0 and (ch == "{" or (ch == "\n" and is_prop)): break
            i += 1
        decl = code[m.start():i]
        if MEMBER_KW.search(decl) and DATA_TYPE.search(decl):
            problems.append(f"{rel}:{code.count(chr(10), 0, m.start()) + 1}: {' '.join(decl.split())[:120]}")
    return problems


def check_persisted_reads(raw, code, rel):
    problems, depth, walks, prev = [], 0, [], ""
    for num, (rline, cline) in enumerate(zip(raw.split("\n"), code.split("\n")), 1):
        allowed, prev = ("persisted-read:" in rline or "persisted-read:" in prev), rline
        w_braces = {m.end() - 1 for m in WALK.finditer(cline)}
        if not allowed:
            if READ.search(cline) and BARE_TRY.search(cline) and (walks or w_braces):
                problems.append(f"{rel}:{num}: bare `try` read inside a walk over a list")
            if DECODE.search(cline) and "try?" in cline and EMPTY_FALLBACK.search(cline):
                problems.append(f"{rel}:{num}: `try?` decode falls back to empty")
        for idx, ch in enumerate(cline):
            if ch == "{":
                depth += 1
                if idx in w_braces: walks.append(depth)
            elif ch == "}":
                while walks and walks[-1] >= depth: walks.pop()
                depth -= 1
    return problems


def check_shell_deletes(raw, rel):
    problems = []
    for num, line in enumerate(raw.splitlines(), 1):
        for cmd in REMOVE.finditer(line):
            if not any(RECURSIVE.match(opt) for opt in cmd.group(1).split()): continue
            rest = line[cmd.end():]
            seg = rest[:CMD_END.search(rest).start()]
            for exp in EXPANSION.finditer(seg):
                if not (exp.group(1) is not None and seg[exp.end():].startswith(":?")):
                    var = exp.group(2)
                    problems.append(f"{rel}:{num}: recursive rm uses ${var} unchecked; spell it ${{{var}:?}}")
    return problems


def version_key(ver):
    return tuple(int(p) for p in ver.split("."))


def check_symbols(raw, display, floor, symbols, releases):
    return [
        f"{display}:{num}: {name} needs iOS {rel}"
        for num, line in enumerate(raw.splitlines(), 1) if "system" in line
        for name in SYMBOL_USE.findall(line)
        if (rel := releases.get(symbols.get(name, ""), {}).get("iOS")) and version_key(rel) > floor
    ]


def _covered(target, root):
    try: rel = os.path.relpath(target, root)
    except ValueError: return False
    return rel != ".." and not rel.startswith(".." + os.sep) and not (set(rel.split(os.sep)) & WALK_SKIP)


def _iter_swift(roots):
    for target in roots:
        if os.path.isfile(target): yield target
        else:
            for d, subdirs, files in os.walk(target):
                subdirs[:] = sorted(s for s in subdirs if s not in WALK_SKIP)
                yield from (os.path.join(d, f) for f in sorted(files) if f.endswith(".swift"))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Run Apelin source checks.")
    ap.add_argument("--root", default="."); ap.add_argument("--ios-floor")
    ap.add_argument("--app-root", action="append", default=[]); ap.add_argument("--only", action="append", default=[])
    ap.add_argument("source_roots", nargs="*")
    args = ap.parse_args(argv)

    checks = {c for raw in args.only for c in raw.split(",") if c} if args.only else set(ALL_CHECKS)
    if bad := checks - set(ALL_CHECKS):
        print(f"error: unknown check(s): {', '.join(sorted(bad))}", file=sys.stderr); return 64
    root = os.path.realpath(args.root)
    app_roots = [os.path.realpath(p) for p in (args.app_root or (args.source_roots if checks == {"accessibility"} else []))]
    sym_roots = [os.path.realpath(p) for p in args.source_roots]
    if "accessibility" in checks and (not app_roots or any(not os.path.exists(p) for p in app_roots)):
        for p in [p for p in app_roots if not os.path.exists(p)] or ["--app-root"]: print(f"error: {p} missing", file=sys.stderr)
        return 66
    sym_table, floor = None, None
    if "symbols" in checks:
        if not args.ios_floor or not sym_roots:
            print("error: --ios-floor and <source-roots> required for symbols", file=sys.stderr); return 64
        floor = version_key(args.ios_floor)
        try:
            data = plistlib.loads(COREGLYPHS.read_bytes())
            sym_table = (data["symbols"], data["year_to_release"])
        except OSError:
            print(f"note: {COREGLYPHS.name} is not available here; skipping symbols", file=sys.stderr)

    superclasses, labels, elements = {}, {}, set()
    objc_hits, pers_hits, rm_hits, sym_hits = [], [], [], []
    walk_repo = bool(checks & {"objc-data", "persisted-reads", "shell-deletes"})
    cov_a11y = [r for r in app_roots if walk_repo and _covered(r, root)] if "accessibility" in checks else []
    cov_syms = [r for r in sym_roots if walk_repo and sym_table and _covered(r, root)] if "symbols" in checks else []

    if walk_repo:
        for directory, subdirs, files in os.walk(root):
            subdirs[:] = sorted(d for d in subdirs if d not in WALK_SKIP)
            for name in sorted(files):
                path = os.path.join(directory, name)
                rel = os.path.relpath(path, root)
                parts, is_swift = rel.split(os.sep), name.endswith(".swift")
                shell_ok = name != SELF and (name == "Makefile" or name.endswith((".sh", ".py")) or os.path.basename(directory) == "DEBIAN" or (is_swift and "/Tests/" not in path) or (name.endswith(".json") and "/Console/" in path))
                do_rm = "shell-deletes" in checks and "Licenses" not in parts and not rel.startswith(("Packages/Runestone/", "Documents/Schemas/Fixtures/")) and shell_ok
                do_objc = is_swift and "objc-data" in checks and parts[0] in OBJC_ROOTS and "Vendor" not in parts and not rel.startswith("Packages/Runestone/")
                do_pers = is_swift and "persisted-reads" in checks and parts[0] in PERSISTED_ROOTS and "Vendor" not in parts and "Tests" not in parts and not rel.startswith("Packages/Runestone/")
                do_a11y = is_swift and any(path == r or path.startswith(r + os.sep) for r in cov_a11y)
                do_syms = is_swift and any(path == r or path.startswith(r + os.sep) for r in cov_syms)
                if not (do_rm or do_objc or do_pers or do_a11y or do_syms): continue
                try: raw = Path(path).read_text(encoding="utf-8")
                except (OSError, UnicodeDecodeError):
                    if do_rm and not (do_objc or do_pers or do_a11y or do_syms): continue
                    raw = Path(path).read_text(encoding="utf-8", errors="replace")
                if do_rm: rm_hits += check_shell_deletes(raw, rel)
                if do_objc or do_pers or do_a11y:
                    code = swift_code_only(raw)
                    if do_objc: objc_hits += check_objc_data(code, rel)
                    if do_pers: pers_hits += check_persisted_reads(raw, code, rel)
                    if do_a11y: scan_accessibility(rel, code, superclasses, labels, elements)
                if do_syms: sym_hits += check_symbols(raw, rel, floor, *sym_table)

    for path in _iter_swift([r for r in app_roots if r not in cov_a11y]) if "accessibility" in checks else ():
        scan_accessibility(path, swift_code_only(Path(path).read_text(encoding="utf-8", errors="replace")), superclasses, labels, elements)
    for path in _iter_swift([r for r in sym_roots if r not in cov_syms]) if "symbols" in checks and sym_table else ():
        sym_hits += check_symbols(Path(path).read_text(encoding="utf-8", errors="replace"), path, floor, *sym_table)

    a11y_hits = []
    if "accessibility" in checks:
        for name, sites in sorted(labels.items()):
            chain, cur = [], name
            while cur and cur not in chain: chain.append(cur); cur = superclasses.get(cur)
            if not any(k in elements for k in chain) and (base := next((superclasses[k] for k in chain if superclasses.get(k) in CONTAINERS), None)):
                a11y_hits += [f"    {d}:{ln}: {name} ({base}) is not an accessibility element" for d, ln in sites]

    failed = False
    for items, header, footer in (
        (a11y_hits, "error: unreachable accessibilityLabel; set isAccessibilityElement = true or label the subview:", None),
        (objc_hits, "error: Data in a dynamic member's signature retains bytes on older iOS; leave plain (AGENTS.md):", None),
        (pers_hits, None, f"error: {len(pers_hits)} read(s) of saved data one bad entry can lose (`// persisted-read: <why>`)"),
        (rm_hits, None, "error: an empty variable would remove from / (the bootstrap's root on roothide)"),
        (sym_hits, None, f"error: {len(sym_hits)} SF Symbol(s) draw nothing on iOS {args.ios_floor}"),
    ):
        if not items: continue
        failed = True
        if header: print(header, file=sys.stderr)
        for item in items: print(item if header or item.startswith(" ") else f"error: {item}", file=sys.stderr)
        if footer: print(footer, file=sys.stderr)
    if failed: return 65
    print("ok: " + ", ".join(f"accessibility ({len(labels)} types)" if c == "accessibility" else c for c in ALL_CHECKS if c in checks))
    return 0


if __name__ == "__main__":
    sys.exit(main())
