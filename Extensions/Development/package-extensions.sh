#!/usr/bin/env bash
# Package every development extension as a .deb per bootstrap layout and verify its contents.
# Usage: Extensions/Development/package-extensions.sh <output-directory> [roothide|rootless ...]

set -Eeuo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repository_root="$(cd -- "$here/../.." && pwd -P)"
schema_tools="$repository_root/Documents/Schemas/Tools"
# shellcheck source=Scripts/lib-deb.sh
source "$repository_root/Scripts/lib-deb.sh"

[[ "$#" -ge 1 ]] || deb_die 64 "usage: $0 <output-directory> [roothide|rootless ...]"
output_directory="$1"; shift
flavors=("$@"); [[ "${#flavors[@]}" -gt 0 ]] || flavors=(roothide rootless)

deb_require_cmd dpkg-deb python3
check_args=(); [[ "${APELIN_EXTENSIONS_NO_BUILD:-0}" == 1 ]] && check_args=(--no-build)
python3 -I -B "$here/check-templates.py" ${check_args[@]+"${check_args[@]}"}

mkdir -p "$output_directory"
output_directory="$(cd "$output_directory" && pwd -P)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/apelin-extensions.XXXXXX")"
temporary_deb=""
trap 'rm -rf -- "${scratch:?}"; [[ -n "$temporary_deb" ]] && rm -f "$temporary_deb"' EXIT

manifest_field() {
    python3 -I -B - "$schema_tools" "$@" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); import apelin_schema as s
m, field = s.load_json(sys.argv[2]), sys.argv[3]
if field == "depends":
    fl = sys.argv[4]
    rels = [f"wiki.qaq.apelin (>= {m['apelinCompatibility']['minimumAppVersion']})", *m["requirements"].get("runtimeDependencies", {}).get(fl, [])]
    for c in m.get("support", {}).values(): rels += [r for r in c.get("runtimeDependencies", {}).get(fl, []) if r not in rels]
    print(", ".join(rels))
elif field == "bootstraps": print(" ".join(m["requirements"]["bootstraps"]))
else: print(m[field])
PY
}

verify_installed() {
    python3 -I -B - "$schema_tools" "$1" <<'PY'
import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); import apelin_schema as s
root = Path(sys.argv[2]); m = s.load_json(root / "manifest.json")
errs = s.validate_manifest(m) + [e for t in m["templates"] for e in s.check_template(root, t)]
if errs: print("\n".join(errs), file=sys.stderr); sys.exit(65)
PY
}

built=()
for extension in "$here"/*/; do
    extension="${extension%/}"
    [[ -f "$extension/manifest.json" ]] || continue
    package_id="$(manifest_field "$extension/manifest.json" id)"
    version="$(manifest_field "$extension/manifest.json" version)"
    bootstraps=" $(manifest_field "$extension/manifest.json" bootstraps) "
    control_template="$here/Packaging/$package_id/control"
    [[ -f "$control_template" ]] || deb_die 66 "missing $control_template"

    unexpected="$(find "$extension" -mindepth 1 -maxdepth 1 ! -name manifest.json ! -name LICENSE ! -name templates ! -name support -print)"
    [[ -z "$unexpected" ]] || deb_die 65 "unexpected entries in $package_id: $unexpected"
    [[ -z "$(find "$extension" -type l -print -quit)" ]] || deb_die 65 "$package_id contains a symbolic link"
    [[ -z "$(find "$extension" -name '.*' -print -quit)" ]] || deb_die 65 "$package_id contains a hidden file"

    for flavor in "${flavors[@]}"; do
        deb_flavor_layout "$flavor"
        [[ "$bootstraps" == *" $flavor "* ]] || { echo "skip $package_id ($flavor): not a supported bootstrap"; continue; }

        staging="$scratch/$package_id-$flavor" data_path="$install_prefix/usr/share/apelin/development/$package_id"
        mkdir -p "$staging/DEBIAN" "$staging$data_path"; chmod 0755 "$staging"
        /usr/bin/ditto --norsrc --noextattr "$extension" "$staging$data_path"
        find "$staging" -type d -exec chmod 0755 {} +
        find "$staging$install_prefix" -type f -exec chmod 0644 {} +

        installed_size="$(du -sk "$staging$install_prefix/usr" | awk '{print $1}')"
        depends="$(manifest_field "$extension/manifest.json" depends "$flavor")"
        deb_render_control "$control_template" "$staging/DEBIAN/control" "$package_id" "$version" "$architecture" "$installed_size" "$flavor" "$depends"

        output_deb="$output_directory/${package_id}_${version}_${architecture}.deb"
        temporary_deb="$output_directory/.${package_id}_${version}_${architecture}.deb.tmp.$$"
        deb_build_and_verify_meta "$staging" "$temporary_deb" "$package_id" "$version" "$architecture"
        [[ "$(dpkg-deb -f "$temporary_deb" Depends)" == "$depends" ]] || deb_die 65 "Depends mismatch in $temporary_deb"
        contents="$(dpkg-deb --contents "$temporary_deb")"
        deb_check_no_sdk "$contents" "$package_id ($flavor)"
        grep -Fq ".$data_path/manifest.json" <<<"$contents" || deb_die 65 "missing manifest.json in package"
        grep -Fq ".$data_path/LICENSE" <<<"$contents" || deb_die 65 "missing LICENSE in package"
        if grep -vE "^[d-]rw[x-]r-[x-]r-[x-] root/(root|wheel) " <<<"$contents"; then deb_die 65 "entry above is not root-owned 0755/0644 file or directory"; fi
        if grep -E '^-..x' <<<"$contents"; then deb_die 65 "executable file in package (above); extensions are data"; fi
        while read -r entry; do
            entry="/${entry#./}"; entry="${entry%/}"; [[ -n "$entry" ]] || entry=/
            [[ "$entry" == / || "$data_path" == "$entry"/* || "$entry" == "$data_path" || "$entry" == "$data_path"/* ]] || deb_die 65 "$entry is outside $data_path"
        done < <(awk '{print $6}' <<<"$contents")
        extracted="$scratch/extracted-$package_id-$flavor"
        dpkg-deb -x "$temporary_deb" "$extracted"
        verify_installed "$extracted$data_path"
        deb_finalize "$temporary_deb" "$output_deb" "$package_id $version ($flavor)"
        temporary_deb="" built+=("$output_deb")
    done
done

[[ "${#built[@]}" -gt 0 ]] || deb_die 65 "nothing was packaged"
