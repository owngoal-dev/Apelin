#!/usr/bin/env bash

set -u -o pipefail

label="${XCBUILD_LABEL:-xcodebuild}"
raw_log="$(mktemp -t "apelin-${label//\//_}.raw.XXXXXX.log")"
log="$(mktemp -t "apelin-${label//\//_}.XXXXXX.log")"
trap 'rm -f "$raw_log" "$log"' EXIT

if xcodebuild "$@" >"$raw_log" 2>&1; then
    xcode_status=0
else
    xcode_status=$?
fi

perl -pe 's/\r/\n/g; s/\x08//g; s/\x04//g' "$raw_log" >"$log"

if command -v xcbeautify >/dev/null 2>&1; then
    xcbeautify --disable-colored-output --disable-logging <"$log"
else
    cat "$log"
fi

error_pattern='(^|[[:space:]])error:|^\*\* (BUILD|TEST|ARCHIVE|CLEAN|ANALYZE) FAILED \*\*|^Testing failed:|^Failing tests:'
# SwiftPM logs a benign fallback when its optional repository cache races
# (for example, missing commit-graph-chain.lock or tmp_graph_*); if the build
# actually fails, xcode_status is still non-zero.
benign_error_pattern='^[0-9]+:[[:space:]]*(warning:[[:space:]]*)?skipping cache due to an error:'
error_lines="$(grep -En "$error_pattern" "$log" 2>/dev/null | grep -Ev "$benign_error_pattern" || true)"

if [[ "$xcode_status" -ne 0 ]]; then
    echo "error: [$label] xcodebuild failed (exit status $xcode_status)" >&2
elif [[ -n "$error_lines" ]]; then
    echo "error: [$label] xcodebuild reported errors (below)" >&2
else
    exit 0
fi
[[ -z "$error_lines" ]] || head -40 <<<"$error_lines" >&2
[[ "$xcode_status" -eq 0 ]] || exit "$xcode_status"
exit 1
