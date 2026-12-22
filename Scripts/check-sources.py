#!/usr/bin/env python3
"""Static source, dependency, Runestone, license, and release-note checks for Apelin.

Usage: check-sources.py --root <repo> [--ios-floor <ver>] [--app-root <dir>] [--only <name>] [<source-roots>...]
Exports `swift_code_only(text: str) -> str` for `audit-objc-selectors.py`.
Exit: 0 clean, 64 bad usage, 65 findings, 66 missing path.
"""
import argparse, json, os, plistlib, re, sys
from pathlib import Path

ALL_CHECKS = (
    "accessibility",
    "objc-data",
    "persisted-reads",
    "shell-deletes",
    "symbols",
    "diagnostics-safety",
    "codesign-packaging",
    "bootstrap-isolation",
    "app-ui-safety",
    "sleep-cancellation",
    "swift-nio",
    "runestone",
    "vendored-licenses",
    "toolchain-pkg",
    "release-notes",
)
WALK_SKIP = {".git", ".build", ".swiftpm", "build", "DerivedData", "node_modules", ".claude"}
OBJC_ROOTS = {"Apelin", "Apelind", "Workers", "Shared", "Widgets", "Packages", "Extensions"}
PERSISTED_ROOTS = OBJC_ROOTS - {"Extensions"}
SHIPPED_ROOTS = {"Apelin", "Apelind", "Workers", "Shared", "Widgets", "Packages"}
SELF = os.path.basename(__file__)
CONTAINERS = {"UIView", "UITableViewCell", "UICollectionViewCell", "UICollectionViewListCell",
              "UITableViewHeaderFooterView", "UICollectionReusableView", "UIStackView", "UIScrollView", "UIVisualEffectView"}
VIEW_CONTROLLERS = {
    "UIViewController", "UITableViewController", "UICollectionViewController",
    "UINavigationController", "UITabBarController", "UISplitViewController",
    "UIPageViewController", "TableController", "LoginPageController",
}
A11Y_DECL = re.compile(r"\b(class|extension)\s+(\w+)([^{]*)\{")
ASSIGN_LABEL = re.compile(r"(?<![\w.$])(?:self\.)?accessibilityLabel\s*=(?!=)")
ASSIGN_ELEMENT = re.compile(r"(?<![\w.$])(?:self\.)?isAccessibilityElement\s*=(?!=)")
DYNAMIC, DATA_TYPE, MEMBER_KW = re.compile(r"\bdynamic\b"), re.compile(r"\bData\b"), re.compile(r"\b(?:func|var|subscript)\b")
DECODE = re.compile(r"\b(?:decode|JSONFile\.read)\s*\(")
READ = re.compile(r"\b(?:decode|JSONFile\.read|load|credential|record)\s*\(|Data\(contentsOf:")
BARE_TRY = re.compile(r"\btry(?![?!])\b")
WALK = re.compile(r"\.(?:compactMap|map|flatMap|forEach)\s*(?:\([^)]*\))?\s*\{")
EMPTY_FALLBACK = re.compile(r"\?\?\s*(?:\[\]|\[:\]|[A-Z][A-Za-z0-9_]*\(\s*\))")
_GUARDED = r"(?:(?!\belse\b)[^{}])*"
GUARD_EMPTY = re.compile(rf"\bguard\b{_GUARDED}\btry\?{_GUARDED}\bdecode\s*\({_GUARDED}\belse\s*\{{\s*return\s*(?:\[\s*:?\s*\]|\.init\(\)|[A-Z]\w*\(\))\s*;?\s*\}}")
SILENT_INIT = re.compile(r"\binit\(from \w+: (?:any )?Decoder\)\s*\{")
REMOVE = re.compile(r"""(?:^|[\s;&|('"`{])rm((?:\s+-[A-Za-z-]+)+)""")
RECURSIVE = re.compile(r"^-(?:[A-Za-z]*[rR][A-Za-z]*|-recursive)$")
CMD_END = re.compile(r";|&&|\|\||\||`|$")
EXPANSION = re.compile(r"(?<!\\)\$\$?(\{\{?)?([A-Za-z_][A-Za-z0-9_]*|[0-9])")
COREGLYPHS = Path("/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist")
SYMBOL_USE = re.compile(r'system(?:Name|Image|ImageName|SymbolName)\s*:\s*"([^"]+)"')

# Diagnostics / kernel-panic / codesign / apt / bootstrap / UI / watchdog patterns
PANIC_API = re.compile(r"\b(PROC_PIDREGIONPATHINFO|TASK_DYLD_INFO|task_for_pid|task_read_for_pid|mach_vm_read_overwrite)\b")
UNLOCK_DEVICE = re.compile(r"\bunlockDevice\s*\(")
CODESIGN_MAGIC = re.compile(r"\b(?:0x[fF][aA][dD][eE]_?0[cC]02|CSMAGIC_CODEDIRECTORY)\b")
CODESIGN_MAGIC_ALLOW = {
    # Read-only RootHide jbrand verifier that checks the existing CodeDirectory header in memory.
    "Packages/ApelinToolchain/Sources/ApelinToolchain/RuntimeBrand.swift",
}
LDID_EXEC = re.compile(r'"(?:[^"\n]*/)?ldid"')
LDID_ALLOW = {
    "Apelind/Session/Install/ManagedPackagePolicy.swift",
    "Packages/ApelinAgent/Sources/ApelinAgent/Session/EnvironmentPrompt.swift",
}
APT_DPKG_BIN = re.compile(r'"(?:[^"\n]*/s?bin/)?(?:apt|apt-get|dpkg)"')
APT_DPKG_CMD = re.compile(r'(?:^|[\s"\'`;&|])(?:apt-get\s+[-\w]|dpkg\s+-|apt\s+(?:install|remove|purge|update|upgrade)\b)')
APT_DPKG_BIN_ALLOW = {"Apelind/Session/Install/ManagedPackagePolicy.swift"}
APT_DPKG_CMD_ALLOW = {
    "Packages/ApelinKit/Sources/ApelinEnvironment/Distribution/DistributionTemplate.swift",
    "Packages/ApelinAgent/Sources/ApelinAgent/Session/SystemPrompt.swift",
}
SKILLS_PREFIX = "Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltIn/"

LIBROOTHIDE_LOAD = re.compile(r"\bdlopen\s*\([^)]*libroothide|libroothide\.dylib")
HARDCODED_BOOTSTRAP = re.compile(r"/var/jb(?![\w.-])|\.jbroot-|(?<![\w])\.jbroot(?![\w])")
BOOTSTRAP_ALLOW = {
    "Shared/RoothideRoot.swift",
    "Packages/ApelinKit/Sources/ApelinCore/BootstrapRootPath.swift",
    "Apelind/Session/Install/ToolchainTreePruner.swift",
    "Packages/ApelinFormats/Sources/ApelinDebian/PackageLayout.swift",
    "Packages/ApelinKit/Sources/ApelinCore/LogRedaction.swift",
    "Packages/ApelinKit/Sources/ApelinCore/PrivateShapes.swift",
    "Packages/ApelinKit/Sources/ApelinProtocol/Operations/Feedback.swift",
    "Packages/ApelinKit/Sources/ApelinProject/JSON/EmbeddedSchemas.swift",
}
NS_HOME_DIR = re.compile(r"\bNSHomeDirectory\s*\(\s*\)")
NS_HOME_ALLOW = {
    "Apelin/Service/ApelinService.swift",
    "Apelin/Application/ContainerDataFolder.swift",
    "Packages/ApelinAgent/Sources/ApelinAgent/Paths/ApelinDataRoot.swift",
}
KWWK_PATH = re.compile(r"~/\.kwwk|\.kwwk/")

AT_MAIN = re.compile(r"@main\b")
DOG_INIT = re.compile(r"\bDog\.shared\.initialization\s*\(([^)]*)\)")
ALERT_VC = re.compile(r"\bAlertViewController\s*\(")
ALERT_VC_ALLOW = {
    "Apelin/Interface/Components/Presentation/UIViewController+Alert.swift",
    "Apelin/Interface/Components/Progress/ProgressCard.swift",
}
DIRECT_TVC = re.compile(r"\bclass\s+\w+\s*:[^{]*\bUITableViewController\b")
CELL_CONTENT_SNAP = re.compile(r"(\.\s*)?\bcontentView\s*\.\s*snp\s*\.\s*(?:make|remake|prepare)Constraints\b")
OWN_CONTENT_VIEW = re.compile(r"\b(?:let|var)\s+contentView\b")
DIRECT_TVC_ALLOW = {"Apelin/Interface/Components/Lists/TableController.swift"}
A11Y_LAYOUT = re.compile(r"\bUIAccessibility\.post\s*\(\s*notification\s*:\s*\.layoutChanged\b")
UIIMAGE_NAMED_IN = re.compile(r"\bUIImage\s*\(\s*named\s*:[^)]*\bin\s*:")
TRY_Q_SLEEP = re.compile(r"\btry\?\s+await\s+Task\.sleep\b")
TASK_CANCEL_CHECK = re.compile(r"\bTask\.(?:isCancelled|checkCancellation)\b")

SWIFT_NIO_FLOOR_BROKEN = (2, 104, 0)
RUNESTONE_ALLOWED_PREDICATES = {"eq?", "not-eq?", "match?", "not-match?", "set!"}
# RubyQueries.swift is vendored verbatim from TreeSitterLanguages where (#is-not? local)
# is silently ignored by Runestone's TreeSitterTextPredicatesEvaluator.
RUNESTONE_LEGACY_PREDICATES = {("RubyQueries.swift", "is-not?")}
RUNESTONE_PREDICATE = re.compile(r"\(\s*#([^\s()]+)")
RUNESTONE_INHERITS = re.compile(r";\s*inherits\s*:", re.I)

RELEASE_FORBIDDEN = (
    (re.compile(r"/compare/"), "contains raw GitHub /compare/ URL"),
    (re.compile(r"--generate-notes"), "mentions --generate-notes"),
    (re.compile(r"\b[0-9a-f]{40}\b"), "contains raw 40-char commit SHA"),
    (
        re.compile(
            r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"
            r"|\bgithub_pat_[A-Za-z0-9_]{20,}\b"
            r"|\bsk-[A-Za-z0-9_-]{20,}\b"
            r"|\bAKIA[0-9A-Z]{16}\b"
            r"|-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----"
        ),
        "contains leaked credential/secret material",
    ),
    (
        re.compile(r"/Users/[A-Za-z0-9._-]+/|/home/[A-Za-z0-9._-]+/|\.jbroot-[0-9A-Fa-f]{8,}"),
        "contains local machine or roothide path (PII)",
    ),
    (re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"), "contains raw email address (PII)"),
)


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


def swift_without_comments(text: str) -> str:
    """Blank Swift comments while keeping string literals (including raw/multiline) and newlines intact."""
    out, i, n = [], 0, len(text)
    mode, hashes, interps = "code", 0, []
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
            elif ch == "#":
                j = i
                while j < n and text[j] == "#": j += 1
                if text.startswith('"""', j):
                    out.append(text[i:j + 3]); hashes, mode, i = j - i, "multiline", j + 3
                elif j < n and text[j] == '"':
                    out.append(text[i:j + 1]); hashes, mode, i = j - i, "string", j + 1
                else:
                    out.append(ch); i += 1
            elif text.startswith('"""', i):
                out.append('"""'); hashes, mode, i = 0, "multiline", i + 3
            elif ch == '"':
                out.append('"'); hashes, mode, i = 0, "string", i + 1
            elif interps and ch == ")" and interps[-1][2] == 0:
                mode, hashes, _ = interps.pop()
                out.append(")"); i += 1
            else:
                if interps and ch in "()": interps[-1][2] += 1 if ch == "(" else -1
                out.append(ch); i += 1
        else:
            esc = "\\" + "#" * hashes
            if text.startswith(esc, i) and i + len(esc) < n:
                nxt = text[i + len(esc)]
                out.append(text[i:i + len(esc) + 1])
                if nxt == "(":
                    interps.append([mode, hashes, 0]); mode, hashes = "code", 0
                i += len(esc) + 1
            elif mode == "multiline" and text.startswith('"""' + "#" * hashes, i):
                delim = '"""' + "#" * hashes
                out.append(delim); i += len(delim); mode, hashes = "code", 0
            elif mode == "string" and text.startswith('"' + "#" * hashes, i):
                delim = '"' + "#" * hashes
                out.append(delim); i += len(delim); mode, hashes = "code", 0
            elif mode == "string" and ch == "\n":
                out.append("\n"); i += 1; mode, hashes = "code", 0
            else:
                out.append(ch); i += 1
    return "".join(out)


def c_strip(text: str, *, blank_strings: bool) -> str:
    """Blank C/ObjC comments (and optionally string literals) while preserving exact newlines."""
    out, i, n = [], 0, len(text)
    while i < n:
        ch = text[i]
        if text.startswith("//", i):
            end = n if (e := text.find("\n", i)) < 0 else e
            out.append(" " * (end - i)); i = end
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            out.append("".join("\n" if c == "\n" else " " for c in text[i:end])); i = end
        elif ch in ('"', "'"):
            quote, j = ch, i + 1
            while j < n:
                if text[j] == "\\" and j + 1 < n: j += 2
                elif text[j] == quote: j += 1; break
                elif text[j] == "\n": break
                else: j += 1
            seg = text[i:j]
            out.append("".join("\n" if c == "\n" else " " for c in seg) if blank_strings else seg)
            i = j
        else:
            out.append(ch); i += 1
    return "".join(out)


def _line_no(text, pos):
    return text.count("\n", 0, pos) + 1


def scan_accessibility(display, code, superclasses, labels, elements, class_decls=None):
    bodies = []
    for m in A11Y_DECL.finditer(code):
        kind, name, inherits = m.group(1), m.group(2), m.group(3).strip()
        start, depth, end = code.index("{", m.end() - 1), 0, len(code)
        for idx in range(start, len(code)):
            depth += (code[idx] == "{") - (code[idx] == "}")
            if depth == 0: end = idx + 1; break
        bodies.append((start, end, name))
        if kind == "class":
            if class_decls is not None:
                class_decls.setdefault(name, []).append((display, _line_no(code, m.start())))
            if inherits.startswith(":"):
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
    lines = raw.split("\n")
    for pattern, why in (
        (GUARD_EMPTY, "a file that does not read returns empty, and the next save replaces it; decode `PreservedList`, else `UnreadableFile.setAside`"),
        (SILENT_INIT, "a decoder that cannot throw drops what it does not read; decode `PreservedList`, which writes it back"),
    ):
        for m in pattern.finditer(code):
            first, last = _line_no(code, m.start()), _line_no(code, m.end())
            if not any("persisted-read:" in line for line in lines[max(0, first - 2):last]):
                problems.append(f"{rel}:{first}: {why}")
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


def check_diagnostics_safety(code, rel):
    problems = []
    for m in PANIC_API.finditer(code):
        problems.append(
            f"{rel}:{_line_no(code, m.start())}: forbidden symbol '{m.group(1)}' "
            f"(reading process image lists via task ports or PROC_PIDREGIONPATHINFO panicked iOS 27.0.1 in vm_entry_lock.c:168)"
        )
    if rel.startswith("Packages/ApelinDiagnostics/Sources/"):
        for m in UNLOCK_DEVICE.finditer(code):
            problems.append(
                f"{rel}:{_line_no(code, m.start())}: in-process unlockDevice( is forbidden in ApelinDiagnostics "
                f"(device unlock must run the icli CLI with --passcode-stdin --max-failures 1)"
            )
    return problems


def check_codesign_packaging(nocomment, rel, is_swift):
    problems = []
    in_codesign = rel.startswith("Packages/ApelinFormats/Sources/ApelinCodeSign/")
    if not in_codesign:
        if rel not in CODESIGN_MAGIC_ALLOW:
            for m in CODESIGN_MAGIC.finditer(nocomment):
                problems.append(
                    f"{rel}:{_line_no(nocomment, m.start())}: duplicate CodeDirectory magic '{m.group(0)}' outside "
                    f"Packages/ApelinFormats/Sources/ApelinCodeSign/ (ApelinCodeSign is the sole Mach-O signer)"
                )
        if is_swift and rel not in LDID_ALLOW and not rel.startswith(SKILLS_PREFIX):
            for m in LDID_EXEC.finditer(nocomment):
                problems.append(
                    f"{rel}:{_line_no(nocomment, m.start())}: shelling out to ldid is forbidden "
                    f"(sign Mach-O binaries in-process through ApelinCodeSign)"
                )
    if is_swift and (rel.startswith(("Apelin/", "Apelind/", "Workers/")) or re.match(r"^Packages/[^/]+/Sources/", rel)):
        if rel not in APT_DPKG_BIN_ALLOW:
            for m in APT_DPKG_BIN.finditer(nocomment):
                problems.append(
                    f"{rel}:{_line_no(nocomment, m.start())}: invoking apt/apt-get/dpkg ({m.group(0)}) is forbidden in "
                    f"shipped Swift sources (package installs and removals go through irisind only)"
                )
        if rel not in APT_DPKG_CMD_ALLOW and not rel.startswith(SKILLS_PREFIX):
            for m in APT_DPKG_CMD.finditer(nocomment):
                problems.append(
                    f"{rel}:{_line_no(nocomment, m.start())}: invoking apt/apt-get/dpkg ({m.group(0).strip()}) is forbidden "
                    f"in shipped Swift sources (package installs and removals go through irisind only)"
                )
    return problems


def check_bootstrap_isolation(code, nocomment, rel):
    problems = []
    if not rel.startswith(SKILLS_PREFIX):
        for m in LIBROOTHIDE_LOAD.finditer(nocomment):
            problems.append(
                f"{rel}:{_line_no(nocomment, m.start())}: never load libroothide via dlopen "
                f"(recognize roothide from the process path with RoothideRoot)"
            )
        if rel not in BOOTSTRAP_ALLOW:
            for m in HARDCODED_BOOTSTRAP.finditer(nocomment):
                problems.append(
                    f"{rel}:{_line_no(nocomment, m.start())}: hardcoded bootstrap path '{m.group(0)}' is forbidden "
                    f"(derive install root at runtime from daemon hello / RoothideRoot)"
                )
    if rel not in NS_HOME_ALLOW:
        for m in NS_HOME_DIR.finditer(code):
            problems.append(
                f"{rel}:{_line_no(code, m.start())}: NSHomeDirectory() returns the container/system home instead of mobile's "
                f"bootstrap home (use RoothideRoot.mobileHome or DataFolder.app)"
            )
    for m in KWWK_PATH.finditer(nocomment):
        problems.append(
            f"{rel}:{_line_no(nocomment, m.start())}: never access '{m.group(0)}' "
            f"(Apelin credentials and state stay isolated in Apelin's own keychain and data folder)"
        )
    return problems


def check_app_ui_safety(code, nocomment, rel):
    problems = []
    if rel.startswith("Apelin/"):
        for m in AT_MAIN.finditer(code):
            problems.append(
                f"{rel}:{_line_no(code, m.start())}: @main is forbidden in Apelin/ "
                f"(Apelin/main.swift must clear Saved Application State before UIApplicationMain)"
            )
        if rel not in ALERT_VC_ALLOW:
            for m in ALERT_VC.finditer(code):
                problems.append(
                    f"{rel}:{_line_no(code, m.start())}: direct AlertViewController( is forbidden; "
                    f"use presentNotice / presentConfirmation from UIViewController+Alert.swift to avoid double-localization"
                )
        if rel not in DIRECT_TVC_ALLOW:
            for m in DIRECT_TVC.finditer(code):
                problems.append(
                    f"{rel}:{_line_no(code, m.start())}: subclass TableController (FirstFillTableView + TableDataSource) "
                    f"instead of UITableViewController"
                )
    if rel.startswith("Apelin/"):
        own_content_view = OWN_CONTENT_VIEW.search(code)
        for m in CELL_CONTENT_SNAP.finditer(code):
            if m.group(1) or not own_content_view:
                problems.append(
                    f"{rel}:{_line_no(code, m.start())}: SnapKit on a cell's contentView turns off its autoresizing mask, so a long "
                    f"line stretches the cell past the screen (issue #121); constrain its subviews, or use a plain anchor"
                )
    if rel.startswith(("Apelin/", "Widgets/")):
        for m in A11Y_LAYOUT.finditer(code):
            problems.append(
                f"{rel}:{_line_no(code, m.start())}: UIAccessibility.post(notification: .layoutChanged) steals VoiceOver "
                f"focus on routine view swaps (accessibility is semantics, never behavior)"
            )
        for num, line in enumerate(nocomment.splitlines(), 1):
            if "\u00b7" in line:
                problems.append(
                    f"{rel}:{num}: middle dot (\u00b7, U+00B7) is forbidden in app copy; "
                    f"join phrases with words or a locale comma instead"
                )
    for m in DOG_INIT.finditer(code):
        if "writableDir" not in m.group(1):
            problems.append(
                f"{rel}:{_line_no(code, m.start())}: Dog.shared.initialization() must pass writableDir: DataFolder.app.root "
                f"(bare initialization writes mobile's shared ~/Documents/Journal)"
            )
    for m in UIIMAGE_NAMED_IN.finditer(code):
        problems.append(
            f"{rel}:{_line_no(code, m.start())}: never load another app's icon with UIImage(named:in:); "
            f"use IconServices or UIImage(contentsOfFile:)"
        )
    return problems


def check_signin_controllers(superclasses, class_decls):
    problems = []
    for name, sites in sorted(class_decls.items()):
        if not re.search(r"signin", name, re.I):
            continue
        chain, cur = [], name
        while cur and cur not in chain:
            chain.append(cur)
            cur = superclasses.get(cur)
        is_vc = any(
            (base := superclasses.get(k)) in VIEW_CONTROLLERS or (base and base.endswith("ViewController"))
            for k in chain
        )
        if is_vc:
            for d, ln in sites:
                problems.append(
                    f"{d}:{ln}: UIViewController subclass '{name}' contains 'SignIn' in its name "
                    f"(vphone VPSignInFix intercepts *SignIn* controllers; name it *Login* instead)"
                )
    return problems


def check_main_swift(root):
    main_path = Path(root, "Apelin", "main.swift")
    if not main_path.is_file():
        return []
    code = swift_code_only(main_path.read_text(encoding="utf-8", errors="replace"))
    reset = code.find("SceneRestorationReset.removeSavedState")
    ui_main = code.find("UIApplicationMain")
    if reset < 0 or ui_main < 0 or reset > ui_main:
        return ["Apelin/main.swift: must call SceneRestorationReset.removeSavedState before UIApplicationMain"]
    return []


def _matching_open_brace(code, close_idx):
    depth = 0
    for idx in range(close_idx, -1, -1):
        ch = code[idx]
        if ch == "}": depth += 1
        elif ch == "{":
            depth -= 1
            if depth == 0:
                return idx
    return -1


def _at_tail_of_cancelled_while(code, after_call_idx):
    """True if only whitespace, `;`, and `}` separate `after_call_idx` from the end of a `while !Task.isCancelled` loop."""
    i, n = after_call_idx, len(code)
    while i < n:
        ch = code[i]
        if ch in " \t\r\n;":
            i += 1
        elif ch == "}":
            open_idx = _matching_open_brace(code, i)
            if open_idx < 0:
                return False
            header_start = max(code.rfind("\n", 0, open_idx), code.rfind("{", 0, open_idx), code.rfind(";", 0, open_idx)) + 1
            header = code[header_start:open_idx]
            if re.search(r"\bwhile\b[^{]*!\s*Task\.isCancelled\b", header):
                return True
            i += 1
        else:
            return False
    return False


def check_sleep_cancellation(raw, code, rel):
    problems = []
    raw_lines = raw.split("\n")
    code_lines = code.split("\n")
    for m in TRY_Q_SLEEP.finditer(code):
        num = _line_no(code, m.start())
        rline = raw_lines[num - 1]
        prev = raw_lines[num - 2] if num >= 2 else ""
        if "sleep-cancellation:" in rline or "sleep-cancellation:" in prev:
            continue
        # Advance past Task.sleep(...) arguments.
        i = m.end()
        while i < len(code) and code[i] in " \t\r\n":
            i += 1
        if i < len(code) and code[i] == "(":
            depth = 0
            while i < len(code):
                depth += (code[i] == "(") - (code[i] == ")")
                i += 1
                if depth == 0:
                    break
        end_line = _line_no(code, i)
        tail_same_line = code[i : (nl if (nl := code.find("\n", i)) >= 0 else len(code))]
        following = "\n".join([tail_same_line] + code_lines[end_line : end_line + 3])
        if TASK_CANCEL_CHECK.search(following):
            continue
        if _at_tail_of_cancelled_while(code, i):
            continue
        problems.append(
            f"{rel}:{num}: 'try? await Task.sleep' swallows CancellationError without checking Task.isCancelled "
            f"(a cancelled watchdog can still fire; use 'do {{ try await Task.sleep(...) }} catch {{ return }}', "
            f"guard '!Task.isCancelled', or annotate '// sleep-cancellation: <why>')"
        )
    return problems


def check_swift_nio(root):
    problems = []
    resolved_files = set()
    app_resolved = Path(root, "Apelin.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
    agent_resolved = Path(root, "Packages/ApelinAgent/Package.resolved")
    if Path(root, "Apelin.xcodeproj").is_dir():
        if app_resolved.is_file():
            resolved_files.add(app_resolved)
        else:
            problems.append("Apelin.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved is missing")
    if Path(root, "Packages/ApelinAgent/Package.swift").is_file():
        if agent_resolved.is_file():
            resolved_files.add(agent_resolved)
        else:
            problems.append("Packages/ApelinAgent/Package.resolved is missing")
    for directory, subdirs, files in os.walk(root):
        subdirs[:] = sorted(d for d in subdirs if d not in WALK_SKIP)
        if "Package.resolved" in files:
            resolved_files.add(Path(directory, "Package.resolved"))
    for path in sorted(resolved_files):
        rel = os.path.relpath(path, root)
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as err:
            problems.append(f"{rel}: failed to parse Package.resolved: {err}")
            continue
        pins = data.get("pins") if isinstance(data.get("pins"), list) else data.get("object", {}).get("pins", [])
        for pin in pins:
            ident = (pin.get("identity") or pin.get("package") or "").lower()
            loc = (pin.get("location") or pin.get("repositoryURL") or "").lower().rstrip("/")
            if ident != "swift-nio" and not (loc.endswith("/swift-nio") or loc.endswith("/swift-nio.git")):
                continue
            ver = (pin.get("state") or {}).get("version")
            if not ver or not re.fullmatch(r"\d+(?:\.\d+)*", ver):
                problems.append(
                    f"{rel}: swift-nio pin has non-semver version {ver!r}; must stay pinned to a release < 2.104.0 "
                    f"(2.104.0 adds ~Copyable conformances that SIGABRT on iOS < 18)"
                )
            elif version_key(ver) >= SWIFT_NIO_FLOOR_BROKEN:
                problems.append(
                    f"{rel}: swift-nio {ver} >= 2.104.0 introduces ~Copyable conformances on ByteToMessageHandler "
                    f"that SIGABRT (swift_dynamicCastFailure) on iOS < 18 runtimes; keep swift-nio < 2.104.0"
                )
    return problems


def check_runestone(root):
    runestone = Path(root, "Packages", "Runestone")
    if not runestone.is_dir():
        return ["Packages/Runestone is missing"]
    api_h = runestone / "Sources/TreeSitter/include/tree_sitter/api.h"
    if not api_h.is_file():
        return ["Packages/Runestone/Sources/TreeSitter/include/tree_sitter/api.h is missing"]
    api_text = api_h.read_text(encoding="utf-8", errors="replace")
    m_min = re.search(r"#define\s+TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION\s+(\d+)", api_text)
    m_max = re.search(r"#define\s+TREE_SITTER_LANGUAGE_VERSION\s+(\d+)", api_text)
    if not (m_min and m_max):
        return ["Packages/Runestone/Sources/TreeSitter/include/tree_sitter/api.h lacks TREE_SITTER_*LANGUAGE_VERSION"]
    min_abi, max_abi = int(m_min.group(1)), int(m_max.group(1))
    problems = []
    parsers = sorted(
        p for p in (runestone / "Sources").glob("TreeSitter*/src/parser.c")
        if p.parent.parent.name != "TreeSitter"
    )
    if not parsers:
        problems.append("Packages/Runestone/Sources has no TreeSitter*/src/parser.c grammars")
    for parser in parsers:
        rel = os.path.relpath(parser, root)
        head = parser.read_text(encoding="utf-8", errors="replace")[:8192]
        m = re.search(r"#define\s+LANGUAGE_VERSION\s+(\d+)", head)
        if not m:
            problems.append(f"{rel}: missing #define LANGUAGE_VERSION")
        else:
            ver = int(m.group(1))
            if not (min_abi <= ver <= max_abi):
                problems.append(
                    f"{rel}: LANGUAGE_VERSION {ver} is outside TreeSitter runtime ABI {min_abi}..{max_abi} "
                    f"(grammars outside this range fail silently and render as plain text; regenerate with --abi {max_abi})"
                )
    queries = sorted((runestone / "Sources/RunestoneLanguageSupport/Queries").glob("*.swift"))
    if not queries:
        problems.append("Packages/Runestone/Sources/RunestoneLanguageSupport/Queries has no *.swift files")
    for query in queries:
        rel = os.path.relpath(query, root)
        text = query.read_text(encoding="utf-8", errors="replace")
        for num, line in enumerate(text.splitlines(), 1):
            if RUNESTONE_INHERITS.search(line):
                problems.append(
                    f"{rel}:{num}: Runestone does not process '; inherits:' directives; concatenate queries explicitly in Swift"
                )
            for pm in RUNESTONE_PREDICATE.finditer(line):
                pred = pm.group(1)
                if pred not in RUNESTONE_ALLOWED_PREDICATES and (query.name, pred) not in RUNESTONE_LEGACY_PREDICATES:
                    problems.append(
                        f"{rel}:{num}: unsupported Runestone query predicate '#{pred}' "
                        f"(Runestone evaluates only eq?, not-eq?, match?, not-match?, set! and silently drops other captures)"
                    )
    return problems


def check_vendored_licenses(root):
    licenses_dir = Path(root, "Licenses")
    if not licenses_dir.is_dir():
        return ["Licenses/ directory is missing"]
    canonical = {p.read_bytes() for p in licenses_dir.glob("*/LICENSE") if p.is_file()}
    if not canonical:
        return ["Licenses/*/LICENSE has no canonical notice files"]
    required_dirs = []
    runestone = Path(root, "Packages/Runestone")
    if runestone.is_dir():
        required_dirs.append(runestone)
        required_dirs.extend(sorted(p for p in (runestone / "Sources").glob("TreeSitter*") if p.is_dir()))
    vendor_root = Path(root, "Apelind/Vendor")
    if vendor_root.is_dir():
        required_dirs.extend(sorted(p for p in vendor_root.iterdir() if p.is_dir()))
    codesign = Path(root, "Packages/ApelinFormats/Sources/ApelinCodeSign")
    if codesign.is_dir():
        required_dirs.append(codesign)
    diag_sources = Path(root, "Packages/ApelinDiagnostics/Sources")
    if diag_sources.is_dir():
        required_dirs.extend(sorted(p for p in diag_sources.glob("ApelinCrash*") if p.is_dir()))
    checked_licenses = []
    problems = []
    for d in required_dirs:
        lic = d / "LICENSE"
        if not lic.is_file():
            problems.append(f"{os.path.relpath(d, root)}: missing upstream LICENSE beside vendored source")
        else:
            checked_licenses.append(lic)
    if runestone.is_dir():
        for extra in sorted((runestone / "Sources").glob("*/LICENSE")):
            if extra.is_file() and extra not in checked_licenses:
                checked_licenses.append(extra)
    for lic in checked_licenses:
        if lic.read_bytes() not in canonical:
            problems.append(
                f"{os.path.relpath(lic, root)}: has no byte-identical copy in Licenses/<name>/LICENSE "
                f"(required so Collect Licenses bundles it into Licenses.json)"
            )
    return problems


def check_toolchain_pkg(root):
    tc = Path(root, "Packages/ApelinToolchain")
    if not tc.is_dir():
        return []
    problems = []
    for directory, subdirs, files in os.walk(tc):
        subdirs[:] = sorted(d for d in subdirs if d not in WALK_SKIP)
        for name in list(subdirs) + sorted(files):
            if name.lower().endswith(".pkg"):
                rel = os.path.relpath(os.path.join(directory, name), root)
                problems.append(f"{rel}: Apple .pkg files must never be committed under Packages/ApelinToolchain/")
    return problems


def check_release_notes(root):
    problems = []
    rel_dir = Path(root, "Documents/Releases")
    if rel_dir.is_dir():
        for path in sorted(rel_dir.glob("*.md")):
            if path.name == "README.md":
                continue
            rel = os.path.relpath(path, root)
            text = path.read_text(encoding="utf-8", errors="replace")
            for required in ("SHA256SUMS", "iphoneos-arm64e", "iphoneos-arm64"):
                if required not in text:
                    problems.append(
                        f"{rel}: missing required '{required}' (closing line must name iphoneos-arm64e, iphoneos-arm64, and SHA256SUMS)"
                    )
            for rx, reason in RELEASE_FORBIDDEN:
                if m := rx.search(text):
                    problems.append(f"{rel}:{_line_no(text, m.start())}: {reason} ({m.group(0)!r})")
    wf = Path(root, ".github/workflows/release.yml")
    if wf.is_file():
        wftext = wf.read_text(encoding="utf-8", errors="replace")
        if not re.search(r"^name:\s*Release\s*$", wftext, re.M):
            problems.append(".github/workflows/release.yml: must stay named 'Release' (pages.yml watches it)")
        if "--generate-notes" in wftext:
            problems.append(".github/workflows/release.yml: must not use --generate-notes")
        if "<<NOTES" in wftext:
            problems.append(
                ".github/workflows/release.yml: must fail when Documents/Releases/$version.md is missing rather than falling back silently"
            )
        if "Documents/Releases/" not in wftext or not re.search(r'!\s*-f\s+"?\$notes_src"?|!\s*-f\s+"?Documents/Releases/', wftext):
            problems.append(".github/workflows/release.yml: must check for missing Documents/Releases/$version.md and fail")
    return problems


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

    superclasses, labels, elements, class_decls = {}, {}, set(), {}
    objc_hits, pers_hits, rm_hits, sym_hits = [], [], [], []
    diag_hits, codesign_hits, boot_hits, ui_hits, sleep_hits = [], [], [], [], []
    walk_checks = {
        "objc-data", "persisted-reads", "shell-deletes",
        "diagnostics-safety", "codesign-packaging", "bootstrap-isolation",
        "app-ui-safety", "sleep-cancellation",
    }
    walk_repo = bool(checks & walk_checks)
    cov_a11y = [r for r in app_roots if walk_repo and _covered(r, root)] if "accessibility" in checks else []
    cov_syms = [r for r in sym_roots if walk_repo and sym_table and _covered(r, root)] if "symbols" in checks else []

    if walk_repo:
        for directory, subdirs, files in os.walk(root):
            subdirs[:] = sorted(d for d in subdirs if d not in WALK_SKIP)
            for name in sorted(files):
                path = os.path.join(directory, name)
                rel = os.path.relpath(path, root)
                parts = rel.split(os.sep)
                is_swift = name.endswith(".swift")
                is_c_like = name.endswith((".c", ".h", ".m", ".mm"))
                in_shipped = (
                    parts[0] in SHIPPED_ROOTS
                    and "Vendor" not in parts
                    and "Tests" not in parts
                    and not rel.startswith("Packages/Runestone/")
                )
                shell_ok = name != SELF and (name == "Makefile" or name.endswith((".sh", ".py")) or os.path.basename(directory) == "DEBIAN" or (is_swift and "/Tests/" not in path) or (name.endswith(".json") and "/Console/" in path))
                do_rm = "shell-deletes" in checks and "Licenses" not in parts and not rel.startswith(("Packages/Runestone/", "Documents/Schemas/Fixtures/")) and shell_ok
                do_objc = is_swift and "objc-data" in checks and parts[0] in OBJC_ROOTS and "Vendor" not in parts and not rel.startswith("Packages/Runestone/")
                do_pers = is_swift and "persisted-reads" in checks and parts[0] in PERSISTED_ROOTS and "Vendor" not in parts and "Tests" not in parts and not rel.startswith("Packages/Runestone/")
                do_a11y = is_swift and any(path == r or path.startswith(r + os.sep) for r in cov_a11y)
                do_syms = is_swift and any(path == r or path.startswith(r + os.sep) for r in cov_syms)
                do_diag = (is_swift or is_c_like) and "diagnostics-safety" in checks and in_shipped
                do_cs = (is_swift or is_c_like) and "codesign-packaging" in checks and in_shipped
                do_boot = is_swift and "bootstrap-isolation" in checks and in_shipped
                do_ui = is_swift and "app-ui-safety" in checks and in_shipped
                do_sleep = is_swift and "sleep-cancellation" in checks and in_shipped
                do_class_scan = is_swift and do_ui and rel.startswith("Apelin/")
                if not (do_rm or do_objc or do_pers or do_a11y or do_syms or do_diag or do_cs or do_boot or do_ui or do_sleep):
                    continue
                try: raw = Path(path).read_text(encoding="utf-8")
                except (OSError, UnicodeDecodeError):
                    if do_rm and not (do_objc or do_pers or do_a11y or do_syms or do_diag or do_cs or do_boot or do_ui or do_sleep): continue
                    raw = Path(path).read_text(encoding="utf-8", errors="replace")
                if do_rm: rm_hits += check_shell_deletes(raw, rel)
                if is_swift:
                    code = swift_code_only(raw) if (do_objc or do_pers or do_a11y or do_diag or do_boot or do_ui or do_sleep) else None
                    nocomment = swift_without_comments(raw) if (do_cs or do_boot or do_ui) else None
                    if do_objc: objc_hits += check_objc_data(code, rel)
                    if do_pers: pers_hits += check_persisted_reads(raw, code, rel)
                    if do_a11y or do_class_scan:
                        scan_accessibility(rel, code, superclasses, labels, elements, class_decls if do_class_scan else None)
                    if do_diag: diag_hits += check_diagnostics_safety(code, rel)
                    if do_cs: codesign_hits += check_codesign_packaging(nocomment, rel, True)
                    if do_boot: boot_hits += check_bootstrap_isolation(code, nocomment, rel)
                    if do_ui: ui_hits += check_app_ui_safety(code, nocomment, rel)
                    if do_sleep: sleep_hits += check_sleep_cancellation(raw, code, rel)
                    if do_syms: sym_hits += check_symbols(raw, rel, floor, *sym_table)
                elif is_c_like:
                    if do_diag: diag_hits += check_diagnostics_safety(c_strip(raw, blank_strings=True), rel)
                    if do_cs: codesign_hits += check_codesign_packaging(c_strip(raw, blank_strings=False), rel, False)

    for path in _iter_swift([r for r in app_roots if r not in cov_a11y]) if "accessibility" in checks else ():
        scan_accessibility(path, swift_code_only(Path(path).read_text(encoding="utf-8", errors="replace")), superclasses, labels, elements)
    for path in _iter_swift([r for r in sym_roots if r not in cov_syms]) if "symbols" in checks and sym_table else ():
        sym_hits += check_symbols(Path(path).read_text(encoding="utf-8", errors="replace"), path, floor, *sym_table)

    if "app-ui-safety" in checks:
        ui_hits += check_signin_controllers(superclasses, class_decls)
        ui_hits += check_main_swift(root)

    nio_hits = check_swift_nio(root) if "swift-nio" in checks else []
    runestone_hits = check_runestone(root) if "runestone" in checks else []
    license_hits = check_vendored_licenses(root) if "vendored-licenses" in checks else []
    pkg_hits = check_toolchain_pkg(root) if "toolchain-pkg" in checks else []
    release_hits = check_release_notes(root) if "release-notes" in checks else []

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
        (objc_hits, "error: Data in a dynamic member's signature retains bytes on older iOS; leave plain:", None),
        (pers_hits, None, f"error: {len(pers_hits)} read(s) of saved data one bad entry can lose (`// persisted-read: <why>`)"),
        (rm_hits, None, "error: an empty variable would remove from / (the bootstrap's root on roothide)"),
        (sym_hits, None, f"error: {len(sym_hits)} SF Symbol(s) draw nothing on iOS {args.ios_floor}"),
        (diag_hits, None, f"error: {len(diag_hits)} diagnostics/kernel-safety violation(s)"),
        (codesign_hits, None, f"error: {len(codesign_hits)} codesign/packaging coupling violation(s)"),
        (boot_hits, None, f"error: {len(boot_hits)} bootstrap/data-folder/keychain isolation violation(s)"),
        (ui_hits, None, f"error: {len(ui_hits)} app/UI safety violation(s)"),
        (sleep_hits, None, f"error: {len(sleep_hits)} unguarded Task.sleep cancellation site(s)"),
        (nio_hits, None, f"error: {len(nio_hits)} swift-nio dependency violation(s)"),
        (runestone_hits, None, f"error: {len(runestone_hits)} Runestone grammar/query violation(s)"),
        (license_hits, None, f"error: {len(license_hits)} vendored LICENSE parity violation(s)"),
        (pkg_hits, None, f"error: {len(pkg_hits)} committed .pkg violation(s)"),
        (release_hits, None, f"error: {len(release_hits)} release-notes violation(s)"),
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
