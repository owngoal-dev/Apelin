#!/usr/bin/env python3
"""Writes minified Documents/Schemas/*.schema.json into ApelinProject."""
import json
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
TARGET = REPOSITORY / "Packages/ApelinKit/Sources/ApelinProject/JSON/EmbeddedSchemas.swift"

lines = [
    "// Generated from Documents/Schemas/*.schema.json; regenerate with Packages/ApelinKit/Scripts/embed-schemas.py",
    "enum EmbeddedSchemas {",
]
for name, ident in (("apelin-project.schema.json", "project"), ("extension-manifest.schema.json", "manifest")):
    compact = json.dumps(json.loads((REPOSITORY / "Documents/Schemas" / name).read_text(encoding="utf-8")), separators=(",", ":"), ensure_ascii=False)
    if '"##' in compact or "\\##" in compact:
        raise SystemExit(f"{name} cannot be embedded as a raw string")
    lines.append(f'    static let {ident} = ##"{compact}"##')
lines.append("}")
TARGET.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"wrote {TARGET.relative_to(REPOSITORY)}")
