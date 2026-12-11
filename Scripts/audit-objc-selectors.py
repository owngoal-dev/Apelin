#!/usr/bin/env python3
"""Audit Objective-C selectors on Apelin's built Mach-O classes against a Mac Catalyst runtime probe.

Usage:
  audit-objc-selectors.py externals <binary>...
  audit-objc-selectors.py audit --probe <file> --responder-header <UIResponder.h>
      --source-root <repo> --products <dir> [--baseline-dir <dir>] <binary>...
Exit: 0 clean, 1 findings, 2 error.
"""

import argparse
import collections
import importlib.util
import os
import re
import struct
import subprocess
import sys


def _load_swift_code_only():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check-sources.py")
    spec = importlib.util.spec_from_file_location("_apelin_check_sources", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.swift_code_only


swift_code_only = _load_swift_code_only()

LC_SEGMENT_64, LC_DYLD_CHAINED_FIXUPS, LC_UUID, CPU_TYPE_ARM64 = 0x19, 0x80000034, 0x1B, 0x0100000C
FORBIDDEN = {
    "load", "initialize", "alloc", "allocWithZone:", "new", "copy", "copyWithZone:",
    "mutableCopy", "mutableCopyWithZone:", "dealloc", "retain", "release", "autorelease",
    "retainCount", "class", "self", "superclass", "hash", "isEqual:", "zone",
    "respondsToSelector:", "conformsToProtocol:", "isKindOfClass:", "isMemberOfClass:",
    "forwardingTargetForSelector:", "methodSignatureForSelector:", "forwardInvocation:",
    "doesNotRecognizeSelector:", "resolveInstanceMethod:", "resolveClassMethod:",
}
NSOBJECT_DESCRIPTIONS = {"description", "debugDescription"}
FAMILIES = ("alloc", "new", "copy", "mutableCopy", "init")
STATS = collections.Counter()
ACCEPTED = {
    ("ComposerAttachmentPreview", "-numberOfPreviewItemsInPreviewController:"):
        "QLPreviewController's own data source method; subclass is its own data source on purpose",
    ("ComposerAttachmentPreview", "-previewController:previewItemAtIndex:"):
        "QLPreviewController's own data source method; subclass is its own data source on purpose",
}
SOURCE_SKIP_DIRS = {".git", ".build", ".swiftpm", "build", "DerivedData", "Tests", "Documents", "Scripts", "Licenses"}
SOURCE_SKIP_PATHS = ("Packages/Runestone/",)
IMPORT_FMTS = {1: (4, "<I", 9), 2: (8, "<I", 9), 3: (16, "<Q", 32)}
DECLARATION = re.compile(r"\b(?:class|extension|actor|struct|enum)\s+([A-Za-z_][\w.]*)")
FINAL_CLASS = re.compile(r"\bfinal\b[^{(=]*?\bclass\s+(?!func\b|var\b|let\b|subscript\b)([A-Za-z_]\w*)")
TYPE_OR_BRACE = re.compile(r"\b(?:class|extension|struct|enum|actor|protocol)\s+([A-Za-z_][\w.]*)|[{}]")
NOT_TYPE_NAMES = {"func", "var", "let", "subscript", "init", "deinit", "case", "where"}


class MachO:
    def __init__(self, path):
        self.path = path
        data = open(path, "rb").read()
        if struct.unpack_from(">I", data, 0)[0] == 0xCAFEBABE:
            for i in range(struct.unpack_from(">I", data, 4)[0]):
                cpu, _, off, size, _ = struct.unpack_from(">iiIII", data, 8 + i * 20)
                if cpu == CPU_TYPE_ARM64:
                    data = data[off : off + size]
                    break
            else:
                raise ValueError(f"{path}: no arm64 slice")
        if struct.unpack_from("<I", data, 0)[0] != 0xFEEDFACF:
            raise ValueError(f"{path}: not a 64-bit Mach-O")
        self.data, self.segments, self.sections, self.chained, self.uuid = data, [], {}, None, None
        off = 32
        for _ in range(struct.unpack_from("<I", data, 16)[0]):
            cmd, cmdsize = struct.unpack_from("<II", data, off)
            if cmd == LC_SEGMENT_64:
                seg = data[off + 8 : off + 24].rstrip(b"\0").decode()
                self.segments.append((seg, *struct.unpack_from("<QQQQ", data, off + 24)))
                for i in range(struct.unpack_from("<I", data, off + 64)[0]):
                    base = off + 72 + i * 80
                    self.sections[(seg, data[base : base + 16].rstrip(b"\0").decode())] = struct.unpack_from("<QQ", data, base + 32)
            elif cmd == LC_DYLD_CHAINED_FIXUPS:
                self.chained = struct.unpack_from("<II", data, off + 8)
            elif cmd == LC_UUID:
                self.uuid = data[off + 8 : off + 24].hex()
            off += cmdsize
        self.base = next(vm for name, vm, *_ in self.segments if name == "__TEXT")
        self.imports, self.pointer_format = [], None
        if self.chained:
            self._read_fixups(*self.chained)

    def _read_fixups(self, dataoff, _datasize):
        d = self.data
        _, starts_off, imp_off, sym_off, imp_cnt, imp_fmt, sym_fmt = struct.unpack_from("<7I", d, dataoff)
        if sym_fmt != 0:
            raise ValueError(f"{self.path}: compressed fixup symbols are not read")
        if imp_fmt not in IMPORT_FMTS:
            raise ValueError(f"{self.path}: import format {imp_fmt}")
        stride, fmt, shift = IMPORT_FMTS[imp_fmt]
        syms = dataoff + sym_off
        self.imports = [self._cstr(syms + (struct.unpack_from(fmt, d, dataoff + imp_off + i * stride)[0] >> shift)) for i in range(imp_cnt)]
        starts = dataoff + starts_off
        for i in range(struct.unpack_from("<I", d, starts)[0]):
            if info := struct.unpack_from("<I", d, starts + 4 + i * 4)[0]:
                self.pointer_format = struct.unpack_from("<H", d, starts + info + 6)[0]
                break

    def _cstr(self, off):
        return self.data[off : self.data.index(b"\0", off)].decode("utf-8", "replace")

    def fileoff(self, addr):
        for _, vm, vmsize, foff, fsize in self.segments:
            if vm <= addr < vm + min(vmsize, fsize):
                return foff + (addr - vm)
        return None

    def val(self, fmt, addr):
        return struct.unpack_from(fmt, self.data, self.fileoff(addr))[0]

    def pointer(self, addr):
        off = self.fileoff(addr)
        if off is None or (raw := struct.unpack_from("<Q", self.data, off)[0]) == 0:
            return None
        fmt = self.pointer_format
        if fmt in (2, 6):
            if raw >> 63: return ("bind", self.imports[raw & 0xFFFFFF])
            return ((raw & 0xFFFFFFFFF) + (self.base if fmt == 6 else 0)) | (((raw >> 36) & 0xFF) << 56)
        if fmt in (1, 9, 12):
            if (raw >> 62) & 1: return ("bind", self.imports[raw & (0xFFFFFF if fmt == 12 else 0xFFFF)])
            if raw >> 63: return (raw & 0xFFFFFFFF) + self.base
            return (raw & 0x7FFFFFFFFFF) + (self.base if fmt != 1 else 0)
        if fmt is None:
            return raw
        raise ValueError(f"{self.path}: pointer format {fmt}")

    def cstring(self, addr):
        return None if (off := self.fileoff(addr)) is None else self._cstr(off)

    def section_pointers(self, sect):
        for seg in ("__DATA_CONST", "__DATA", "__DATA_DIRTY"):
            if (seg, sect) in self.sections:
                addr, size = self.sections[(seg, sect)]
                return [self.pointer(addr + i * 8) for i in range(size // 8)]
        return []

    def methods(self, addr):
        if not isinstance(addr, int):
            return []
        flags, count = self.val("<I", addr), self.val("<I", addr + 4)
        entsize, found = flags & 0xFFFC, []
        for i in range(count):
            entry = addr + 8 + i * entsize
            if flags & 0x80000000:
                name = entry + self.val("<i", entry)
                sel = self.cstring(name if flags & 0x40000000 else self.pointer(name))
                found.append((sel, entry + 8 + self.val("<i", entry + 8)))
            else:
                imp = self.pointer(entry + 16)
                found.append((self.cstring(self.pointer(entry)), imp if isinstance(imp, int) else None))
        return found

    def protocol(self, addr, seen):
        if addr in seen:
            return seen[addr]
        rec = {"name": self.cstring(self.pointer(addr + 8)), "parents": [], "required": set(), "optional": set()}
        seen[addr] = rec
        for slot, bucket, kind in ((24, "required", "i"), (32, "required", "c"), (40, "optional", "i"), (48, "optional", "c")):
            rec[bucket].update((kind, sel) for sel, _ in self.methods(self.pointer(addr + slot)))
        rec["parents"] = [self.protocol(p, seen) for p in self.protocol_list(self.pointer(addr + 16))]
        return rec

    def protocol_list(self, addr):
        if not isinstance(addr, int):
            return []
        return [p for p in (self.pointer(addr + 8 + i * 8) for i in range(self.val("<Q", addr))) if isinstance(p, int)]


def class_ro(macho, addr):
    data = macho.pointer(addr + 32)
    return data & ~0x7 & ((1 << 56) - 1) if isinstance(data, int) else None


def objc_class_symbol(sym):
    return sym.split("_OBJC_CLASS_$_", 1)[-1]


def read_classes(macho):
    protos_seen, classes, ext_cats = {}, {}, collections.defaultdict(list)
    for addr in macho.section_pointers("__objc_classlist"):
        if not isinstance(addr, int): continue
        ro, meta = class_ro(macho, addr), macho.pointer(addr)
        meta_ro = class_ro(macho, meta) if isinstance(meta, int) else None
        classes[addr] = {
            "address": addr, "raw_name": macho.cstring(macho.pointer(ro + 24)), "super": macho.pointer(addr + 8),
            "instance": macho.methods(macho.pointer(ro + 32)),
            "class": macho.methods(macho.pointer(meta_ro + 32)) if meta_ro else [],
            "protocols": [macho.protocol(p, protos_seen) for p in macho.protocol_list(macho.pointer(ro + 40))],
            "categories": [],
        }
    for addr in macho.section_pointers("__objc_catlist"):
        if not isinstance(addr, int): continue
        target = macho.pointer(addr + 8)
        cat = {
            "name": macho.cstring(macho.pointer(addr)),
            "instance": macho.methods(macho.pointer(addr + 16)), "class": macho.methods(macho.pointer(addr + 24)),
            "protocols": [macho.protocol(p, protos_seen) for p in macho.protocol_list(macho.pointer(addr + 32))],
        }
        if isinstance(target, int) and target in classes:
            owner = classes[target]
            for k in ("instance", "class", "protocols"): owner[k] += cat[k]
            owner["categories"].append(cat["name"])
        elif isinstance(target, tuple):
            ext_cats[objc_class_symbol(target[1])].append(cat)
    protos = [macho.protocol(p, protos_seen) for p in macho.section_pointers("__objc_protolist") if isinstance(p, int)]
    return classes, ext_cats, protos


def demangle(names, simplified):
    if not names: return {}
    cmd = ["xcrun", "swift-demangle"] + (["--simplified"] if simplified else [])
    return dict(zip(names, subprocess.run(cmd, input="\n".join(names) + "\n", capture_output=True, text=True, check=True).stdout.splitlines()))


def symbols_by_address(path, uuid):
    candidates = [path]
    for dsym in (path + ".dSYM", os.path.dirname(path.rstrip("/")) + ".dSYM"):
        dwarf = os.path.join(dsym, "Contents", "Resources", "DWARF")
        if not os.path.isdir(dwarf): continue
        for name in sorted(os.listdir(dwarf)):
            cand = os.path.join(dwarf, name)
            if MachO(cand).uuid == uuid: candidates.insert(0, cand)
            else: print(f"warning: {cand} is another build's dSYM (UUID differs); not used", file=sys.stderr)
    table = collections.defaultdict(list)
    for cand in candidates:
        for line in subprocess.run(["nm", "-U", cand], capture_output=True, text=True).stdout.splitlines():
            parts = line.split(" ", 2)
            if len(parts) == 3 and parts[1] in "tTsS": table[int(parts[0], 16)].append(parts[2])
    return table


class Binary:
    def __init__(self, path):
        self.path, self.macho = path, MachO(path)
        self.classes, self.external_categories, self.protocols = read_classes(self.macho)
        names = [r["raw_name"] for r in self.classes.values()]
        full, simple = demangle(names, False), demangle(names, True)
        for rec in self.classes.values():
            rec["name"], rec["simple"] = full.get(rec["raw_name"], rec["raw_name"]), simple.get(rec["raw_name"], rec["raw_name"])
        self.symbols = symbols_by_address(path, self.macho.uuid)
        thunks = sorted({s for ns in self.symbols.values() for s in ns if s.startswith("_$s") and s.endswith("To")})
        self.member_names = demangle(thunks, True)

    def member(self, imp):
        for sym in self.symbols.get(imp, ()):
            if (text := self.member_names.get(sym)) and text.startswith("@objc "):
                return text[6:]
        return next((s for s in self.symbols.get(imp, ()) if s.startswith(("-[", "+["))), None)


def module_of(name):
    return "" if name.startswith("(") or "." not in name else name.split(".", 1)[0]


def is_ours(rec):
    return module_of(rec["name"]).lower().startswith("apelin")


def read_probe(path):
    probe = {
        "super": {}, "instance": collections.defaultdict(set), "class": collections.defaultdict(set),
        "protocols": collections.defaultdict(list), "protocol_parents": collections.defaultdict(list),
        "protocol_optional": collections.defaultdict(set), "missing": set(),
    }
    for line in open(path):
        p = line.rstrip("\n").split("\t")
        k = p[0]
        if k == "S": probe["super"][p[1]] = None if p[2] == "-" else p[2]
        elif k in ("I", "C"): probe["instance" if k == "I" else "class"][p[1]].add(p[2])
        elif k in ("P", "PP"): probe["protocols" if k == "P" else "protocol_parents"][p[1]].append(p[2])
        elif k == "PO": probe["protocol_optional"][p[1]].add((p[2], p[3]))
        elif k == "MISSING": probe["missing"].add(p[1])
    return probe


def responder_actions(header):
    return {m.group(1) + ":" for line in open(header) if (m := re.match(r"\s*-\s*\(void\)\s*(\w+):\s*\((?:nullable\s+)?id\)\s*sender", line))}


def in_family(sel):
    s = sel.lstrip("_")
    return next((f for f in FAMILIES if s.startswith(f) and (len(s) == len(f) or s[len(f)] == ":" or s[len(f)].isupper())), None)


def body_owners(code):
    stack, pending, owners = [], None, []
    for line in code:
        owners.append(stack[-1] if stack else None)
        for m in TYPE_OR_BRACE.finditer(line):
            if m.group(1):
                name = m.group(1).split(".")[-1]
                if name not in NOT_TYPE_NAMES: pending = name
            elif m.group(0) == "{":
                stack.append(pending)
                pending = None
            elif stack:
                stack.pop()
    return owners


def parse_member(member):
    member = re.sub(r"^static\s+", "", member)
    if m := re.search(r"\.([^.()]+)\.(getter|setter|modify|_modify)$", member):
        return ("var", m.group(1), None)
    if not (m := re.search(r"\.([^.()]+|init|subscript)\(([^()]*)\)$", member)):
        return None
    name, raw = m.group(1), m.group(2)
    return (name if name in ("init", "subscript") else "func", name, [l for l in raw.split(":") if l] if raw else [])


def declared_labels(lines, index, paren):
    text, nxt = lines[index][paren:], index + 1
    while text.count("(") > text.count(")") and nxt < min(len(lines), index + 40):
        text, nxt = text + " " + lines[nxt], nxt + 1
    depth, cur, params = 0, "", []
    for ch in re.sub(r"->|<<|>>|<=|>=", "  ", text):
        if ch in "([<":
            depth += 1
            if depth == 1 and ch == "(": continue
        elif ch in ")]>":
            depth -= 1
            if depth == 0:
                params.append(cur)
                break
        if depth == 1 and ch == ",":
            params.append(cur)
            cur = ""
        elif depth >= 1:
            cur += ch
    return [head[0] for p in params if (head := [w for w in p.split(":", 1)[0].split() if not w.startswith("@")])]


def attributes_before(lines, index):
    text, above = lines[index], index - 1
    while above >= 0 and re.match(r"\s*@\w+(\([^)]*\))?\s*$", lines[above]):
        text, above = lines[above] + " " + text, above - 1
    return text


class Sources:
    def __init__(self, root):
        self.root, self.files, self.context, self.by_type, self.final = root, {}, {}, collections.defaultdict(set), set()
        for directory, subdirs, files in os.walk(root):
            rel = os.path.relpath(directory, root)
            subdirs[:] = [d for d in subdirs if d not in SOURCE_SKIP_DIRS and not d.startswith(".")]
            if any((rel + "/").startswith(p) for p in SOURCE_SKIP_PATHS):
                subdirs[:] = []
                continue
            for name in files:
                if not name.endswith(".swift") or name == "EmbeddedSchemas.swift": continue
                path = os.path.join(directory, name)
                text = open(path, encoding="utf-8", errors="replace").read()
                self.files[path] = text.split("\n")
                code = swift_code_only(text).split("\n")
                self.context[path] = body_owners(code)
                for line in code:
                    for m in DECLARATION.finditer(line): self.by_type[m.group(1).split(".")[-1]].add(path)
                    if m := FINAL_CLASS.search(line): self.final.add(m.group(1))

    def relative(self, path):
        return os.path.relpath(path, self.root)

    def declaration(self, class_simple, member):
        if not (parsed := parse_member(member)): return []
        type_name, (kind, name, labels) = class_simple.split(".")[-1], parsed
        pats = {
            "init": r"\binit\s*[?!]?\s*(?:<[^>]*>)?\s*\(", "subscript": r"\bsubscript\s*(?:<[^>]*>)?\s*\(",
            "var": r"\b(?:var|let)\s+(?:[^,\n]*,\s*)*?`?" + re.escape(name) + r"`?\b",
            "func": r"\bfunc\s+`?" + re.escape(name) + r"`?\s*(?:<[^>]*>)?\s*\(",
        }
        pat, out = re.compile(pats[kind]), []
        for path in sorted(self.by_type.get(type_name, ())):
            lines, owners = self.files[path], self.context[path]
            for idx, line in enumerate(lines):
                if owners[idx] != type_name or not (m := pat.search(line.split("//", 1)[0])): continue
                if labels is not None and kind in ("func", "init", "subscript") and declared_labels(lines, idx, m.end() - 1) != labels:
                    continue
                out.append((path, idx + 1, line.strip(), attributes_before(lines, idx)))
        return out


def apple_chain(probe, name):
    chain = []
    while name and name not in chain:
        chain.append(name)
        name = probe["super"].get(name)
    return chain


def apple_methods(probe, chain):
    if not chain: return set(), set()
    return set().union(*(probe["instance"].get(n, set()) for n in chain)), set().union(*(probe["class"].get(n, set()) for n in chain))


def protocol_optionals(rec, into):
    into.update((k, sel, rec["name"]) for k, sel in rec["optional"])
    for parent in rec["parents"]: protocol_optionals(parent, into)


def probe_protocol_optionals(probe, name, into, seen):
    if name in seen: return
    seen.add(name)
    into.update((k, sel, name) for k, sel in probe["protocol_optional"].get(name, ()))
    for parent in probe["protocol_parents"].get(name, ()): probe_protocol_optionals(probe, parent, into, seen)


def externals(binaries):
    names = set()
    for b in binaries:
        names.update(objc_class_symbol(r["super"][1]) for r in b.classes.values() if isinstance(r["super"], tuple))
        names.update(b.external_categories)
    return sorted(names)


def compiler_made(member):
    return bool(member) and re.search(r"(\.init\(|__deallocating_deinit|__ivar_destroyer|\.deinit$)", member) is not None


def audit(binary, probe, actions, sources, baseline):
    findings, known_optionals, seen = [], set(), set()
    for p in binary.protocols: protocol_optionals(p, known_optionals)
    for name in probe["protocol_optional"]: probe_protocol_optionals(probe, name, known_optionals, seen)

    for rec in sorted(binary.classes.values(), key=lambda r: r["name"]):
        if not is_ours(rec): continue
        anc_i, anc_c, declared, inherited = {}, {}, set(), set()
        protos, cur = list(rec["protocols"]), rec["super"]
        while isinstance(cur, int) and cur in binary.classes:
            anc = binary.classes[cur]
            for s, _ in anc["instance"]: anc_i.setdefault(s, anc["name"])
            for s, _ in anc["class"]: anc_c.setdefault(s, anc["name"])
            protos += anc["protocols"]
            cur = anc["super"]
        apple_root = objc_class_symbol(cur[1]) if isinstance(cur, tuple) else None
        for p in protos: protocol_optionals(p, declared)
        apple = apple_chain(probe, apple_root) if apple_root else []
        if apple_root and apple_root in probe["missing"]:
            findings.append(("unprobed", rec["name"], apple_root, None, None, "the probe found no such class"))
        seen_p = set()
        for name in apple:
            for s in probe["instance"].get(name, ()): anc_i.setdefault(s, name)
            for s in probe["class"].get(name, ()): anc_c.setdefault(s, name)
            for cat in binary.external_categories.get(name, ()):
                tag = f"{name} (category {cat['name']} in this binary)"
                for s, _ in cat["instance"]: anc_i.setdefault(s, tag)
                for s, _ in cat["class"]: anc_c.setdefault(s, tag)
            for p in probe["protocols"].get(name, ()): probe_protocol_optionals(probe, p, inherited, seen_p)
        if apple:
            for s in probe["instance"].get(apple[-1], ()): anc_c.setdefault(s, apple[-1] + " (root class)")
        apple_i, apple_c = apple_methods(probe, apple)
        is_final, is_responder, is_nsobject = rec["simple"].split(".")[-1] in sources.final, "UIResponder" in apple, bool(apple) and apple[-1] == "NSObject"
        old = baseline.get(rec["raw_name"], set()) if baseline is not None else None

        for kind, own, anc_map, apple_side in (("-", rec["instance"], anc_i, apple_i), ("+", rec["class"], anc_c, apple_c)):
            wanted = "i" if kind == "-" else "c"
            for sel, imp in own:
                member = binary.member(imp)
                if compiler_made(member): continue
                is_new = old is not None and (kind, sel) not in old
                decls = sources.declaration(rec["simple"], member) if member and not member.startswith(("-[", "+[")) else []
                overrides = any(re.search(r"\boverride\b", d[3]) for d in decls)
                explicit = any(re.search(r"@objc\b", d[3]) for d in decls)
                where = f"{sources.relative(decls[0][0])}:{decls[0][1]}" if decls else "source not found"
                ctx = (member or "no symbol", where, is_new)
                if not decls: STATS["members whose declaration was not found"] += 1
                if sel in anc_map and not overrides: findings.append(("collision", rec["name"], kind + sel, ctx, anc_map[sel], ""))
                elif sel in anc_map: STATS["overrides declared in the source"] += 1
                if not overrides:
                    if sel in FORBIDDEN: findings.append(("forbidden", rec["name"], kind + sel, ctx, None, "the runtime calls it by name"))
                    elif is_nsobject and sel in NSOBJECT_DESCRIPTIONS: findings.append(("forbidden", rec["name"], kind + sel, ctx, None, "NSObject's description"))
                    elif fam := in_family(sel): findings.append(("forbidden", rec["name"], kind + sel, ctx, None, f"{fam} method family"))
                    if is_responder and kind == "-" and sel in actions: findings.append(("forbidden", rec["name"], kind + sel, ctx, None, "UIResponder edit action"))
                if overrides:
                    base = anc_map.get(sel, "")
                    if is_final and not any(re.search(r"\bdynamic\b", d[3]) for d in decls) and sel not in apple_side and module_of(base).lower().startswith("apelin"):
                        findings.append(("direct", rec["name"], kind + sel, ctx, base, "override in final class without dynamic"))
                    continue
                matches = {p for ok, osel, p in declared | inherited | known_optionals if osel == sel and ok == wanted}
                if not matches: continue
                if any((wanted, sel, p) in declared for p in matches):
                    if not is_new: continue
                    note = "witness of a declared protocol, new since the baseline"
                elif old is not None:
                    if not is_new: continue
                    note = "new since the baseline"
                elif not explicit:
                    continue
                else:
                    note = "the class does not declare the protocol"
                findings.append(("optional", rec["name"], kind + sel, ctx, ", ".join(sorted(matches)), note))

    for name, cats in sorted(binary.external_categories.items()):
        inst, cls_side = apple_methods(probe, apple_chain(probe, name))
        for cat in cats:
            if not cat["name"].lower().startswith("apelin"): continue
            for kind, own, answered in (("-", cat["instance"], inst), ("+", cat["class"], cls_side)):
                for sel, imp in own:
                    ctx = (binary.member(imp) or "no symbol", "category " + cat["name"], baseline is not None and (kind, sel) not in baseline.get("category " + name, set()))
                    if sel in answered: findings.append(("collision", name, kind + sel, ctx, name + " itself", "a category replaces it"))
                    else: findings.append(("category", name, kind + sel, ctx, None, "a category method on an Apple class"))
    return findings


def class_selectors(path):
    classes, cats, _ = read_classes(MachO(path))
    table = {r["raw_name"]: {("-", s) for s, _ in r["instance"]} | {("+", s) for s, _ in r["class"]} for r in classes.values()}
    for name, found in cats.items():
        table["category " + name] = {("-", s) for c in found for s, _ in c["instance"]} | {("+", s) for c in found for s, _ in c["class"]}
    return table


def main():
    ap = argparse.ArgumentParser(description="Audit Objective-C selectors in built Apelin Mach-O binaries.")
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("externals").add_argument("binaries", nargs="+")
    run = sub.add_parser("audit")
    for flag in ("--probe", "--responder-header", "--source-root", "--products"): run.add_argument(flag, required=True)
    run.add_argument("--baseline-dir")
    run.add_argument("binaries", nargs="+")
    args = ap.parse_args()
    if args.command == "externals":
        print("\n".join(externals([Binary(p) for p in args.binaries])))
        return 0
    probe, actions, sources, total = read_probe(args.probe), responder_actions(args.responder_header), Sources(args.source_root), collections.Counter()
    for path in args.binaries:
        binary = Binary(path)
        baseline = (class_selectors(p) if os.path.exists(p := os.path.join(args.baseline_dir, os.path.relpath(path, args.products))) else {}) if args.baseline_dir else None
        ours = [r for r in binary.classes.values() if is_ours(r)]
        print(f"== {os.path.relpath(path, args.products)}: {len(ours)} classes of ours, {sum(len(r['instance']) + len(r['class']) for r in ours)} selectors")
        if unnamed := sum(1 for r in ours for _, imp in r["instance"] + r["class"] if binary.member(imp) is None):
            print(f"error: {unnamed} methods have no symbol: binary is stripped without matching dSYM", file=sys.stderr)
            return 2
        for kind, cls_name, sel, ctx, other, note in audit(binary, probe, actions, sources, baseline):
            if reason := ACCEPTED.get((cls_name.split(".")[-1], sel)): kind, note = "accepted", reason
            total[kind] += 1
            if ctx and ctx[2]: total["NEW"] += 1
            tag, detail = ((" NEW" if ctx[2] else ""), f"{ctx[0]} ({ctx[1]})") if ctx else ("", "")
            extra = f" also answered by {other}" if kind == "collision" else (f" optional in {other}" if kind == "optional" else "")
            print(f"{kind}{tag}: {cls_name} {sel} {detail}{extra}{(' — ' + note) if note else ''}")
    print("== checked: " + ", ".join(f"{k} {v}" for k, v in sorted(STATS.items())))
    print("== totals: " + ", ".join(f"{k} {v}" for k, v in sorted(total.items())) if total else "== no findings")
    return 1 if any(k != "accepted" for k in total) else 0


if __name__ == "__main__":
    sys.exit(main())
