#!/usr/bin/env bash
# Writes MARKETING_VERSION (and optional CURRENT_PROJECT_VERSION) into Configuration/Version.xcconfig.
set -Eeuo pipefail

[[ "$#" -ge 1 && "$#" -le 2 ]] || { echo "usage: $0 <version> [build-number]" >&2; exit 64; }
version="${1#v}"
build_number="${2:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: version must look like 1.2.3 (got '$1')" >&2; exit 64; }
if [[ -n "$build_number" && ! "$build_number" =~ ^[0-9]+$ ]]; then
    echo "error: build number must be a positive integer (got '$build_number')" >&2
    exit 64
fi

version_config="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/Configuration/Version.xcconfig"
[[ -f "$version_config" ]] || { echo "error: missing $version_config" >&2; exit 66; }

if [[ -z "$build_number" ]]; then
    build_number="$(awk -F= '$1 ~ /^[[:space:]]*CURRENT_PROJECT_VERSION[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$version_config")"
    [[ -n "$build_number" ]] || { echo "error: CURRENT_PROJECT_VERSION is missing from Version.xcconfig" >&2; exit 65; }
fi

updated="$(mktemp "${TMPDIR:-/tmp}/apelin-version.XXXXXX")"
trap 'rm -f "$updated"' EXIT

awk -v version="$version" -v build="$build_number" '
    /^[[:space:]]*MARKETING_VERSION[[:space:]]*=/ { print "MARKETING_VERSION = " version; v = 1; next }
    /^[[:space:]]*CURRENT_PROJECT_VERSION[[:space:]]*=/ { print "CURRENT_PROJECT_VERSION = " build; b = 1; next }
    { print }
    END { if (!v || !b) exit 1 }
' "$version_config" >"$updated" || {
    echo "error: Version.xcconfig must define MARKETING_VERSION and CURRENT_PROJECT_VERSION" >&2
    exit 65
}

# Preserve checked-in file mode rather than overwriting with mktemp's 0600.
cat "$updated" >"$version_config"
echo "MARKETING_VERSION = $version"
echo "CURRENT_PROJECT_VERSION = $build_number"
