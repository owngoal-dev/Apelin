#!/bin/sh
# Fail unless every `- [ ]` item in <checklist> (default CHECKLIST.md) is ticked.
# Exit 0 clean, 65 unticked or empty, 66 missing file.
set -eu

file="${1:-CHECKLIST.md}"
[ -f "$file" ] || { echo "error: $file is missing" >&2; exit 66; }

total="$(grep -cE '^[[:space:]]*- \[[ xX]\]' "$file" || true)"
[ "$total" -gt 0 ] || { echo "error: $file has no checklist items" >&2; exit 65; }

open="$(grep -nE '^[[:space:]]*- \[ \]' "$file" || true)"
if [ -n "$open" ]; then
    count="$(printf '%s\n' "$open" | wc -l | tr -d ' ')"
    echo "error: $file has $count of $total items unticked:" >&2
    printf '%s\n' "$open" | sed "s|^|    $file:|" >&2
    exit 65
fi
echo "ok: all $total items in $file are ticked"
