#!/usr/bin/env bash
# Package one agent-tool executable as a signed, verified .deb for roothide or rootless.
# Usage: Scripts/package-agent-tool.sh <disassembler|assembler> <executable> <roothide|rootless> <output-directory>

set -Eeuo pipefail

extension_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
repository_root="$(cd -- "$extension_root/../../.." && pwd -P)"
# shellcheck source=Scripts/lib-deb.sh
source "$repository_root/Scripts/lib-deb.sh"

[[ "$#" -eq 4 ]] || deb_die 64 "usage: $0 <disassembler|assembler> <executable> <roothide|rootless> <output-directory>"
tool="$1" executable="$2" flavor="$3" output_directory="$4" checkouts="${CHECKOUTS:-}"

case "$tool" in
disassembler | assembler) ;;
*) deb_die 64 "unknown tool $tool; use disassembler or assembler" ;;
esac
deb_flavor_layout "$flavor"

packaging="$extension_root/Packaging/$tool"
manifest="$packaging/manifest.json" control_template="$packaging/control" entitlements="$packaging/entitlements.plist" review="$extension_root/Licenses/review.json"
for input in "$manifest" "$control_template" "$review"; do
    [[ -f "$input" ]] || deb_die 66 "missing packaging input: $input"
done
[[ -x "$executable" ]] || deb_die 66 "$executable is not an executable"

json() {
    python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))
for k in sys.argv[2:]: v=v[int(k)] if isinstance(v,list) else v[k]
print(len(v) if isinstance(v,list) else v)' "$@"
}
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

package_id="$(json "$manifest" id)"
version="$(json "$manifest" version)"
executable_path="$(json "$manifest" executable)"
[[ "$package_id" =~ ^wiki\.qaq\.apelin\.agent-tools\.[a-z0-9-]+$ ]] || deb_die 65 "unexpected package id $package_id"
[[ "$version" =~ ^[0-9A-Za-z.+~-]+$ ]] || deb_die 65 "invalid version $version"
[[ "$executable_path" == "usr/libexec/apelin/agent-tools/$(basename "$executable")" ]] || deb_die 65 "manifest launches $executable_path, not $(basename "$executable")"
[[ "$(sed -n 's/^Package: //p' "$control_template")" == "$package_id" ]] || deb_die 65 "control template names a package other than $package_id"

[[ "$(lipo -archs "$executable")" == arm64 ]] || deb_die 65 "$executable is not a thin arm64 binary"
otool -l "$executable" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /platform/{print $2; exit}' | grep -qx 2 || deb_die 65 "$executable is not built for iOS"
deb_check_no_libvroot "$executable"
if [[ "$tool" == disassembler ]] && nm -U "$executable" 2>/dev/null | grep -q ' _ks_asm$'; then
    deb_die 65 "the disassembler links Keystone"
fi

mkdir -p "$output_directory"
output_directory="$(cd "$output_directory" && pwd -P)"
output_deb="$output_directory/${package_id}_${version}_${architecture}.deb"
staging="$(mktemp -d "${TMPDIR:-/tmp}/apelin-agent-tool.XXXXXX")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/apelin-agent-tool-scratch.XXXXXX")"
temporary_deb="$output_directory/.$(basename "$output_deb").tmp.$$"
trap 'rm -rf -- "${staging:?}" "${scratch:?}"; rm -f "$temporary_deb"' EXIT
chmod 0755 "$staging"

root="$staging$install_prefix"
installed_executable="$root/$executable_path"
data_directory="$root/usr/share/apelin/agent-tools/$package_id"
mkdir -p "$staging/DEBIAN" "$(dirname "$installed_executable")" "$data_directory/licenses"
/usr/bin/ditto "$executable" "$installed_executable"
cp "$manifest" "$data_directory/manifest.json"

license_count="$(json "$manifest" licenseFiles)"
license_entries=()
for ((index = 0; index < license_count; index++)); do
    entry="$(json "$manifest" licenseFiles "$index")"
    [[ "$entry" =~ ^licenses/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$ ]] || deb_die 65 "invalid license path $entry"
    license_entries+=("$entry")
    relative="${entry#licenses/}"
    destination="$data_directory/$entry"
    mkdir -p "$(dirname "$destination")"
    [[ "$relative" == SOURCE.md ]] && continue
    component="${relative%%/*}" file="${relative#*/}"
    expected="$(json "$review" components "$component" files "$file" sha256 2>/dev/null)" || deb_die 65 "$entry is not in Licenses/review.json"
    source_file="$extension_root/Licenses/$component/$file"
    [[ "$component" == Apelin ]] && source_file="$repository_root/LICENSE"
    [[ "$(sha256 "$source_file")" == "$expected" ]] || deb_die 65 "$source_file differs from reviewed text; update Licenses/review.json"
    if [[ -n "$checkouts" && "$component" != Apelin ]]; then
        upstream="$checkouts/$(json "$review" components "$component" files "$file" checkout)"
        [[ -f "$upstream" && "$(sha256 "$upstream")" == "$expected" ]] || deb_die 65 "$upstream no longer matches reviewed $component notice"
    fi
    cp "$source_file" "$destination"
done

# GPL-2.0 assembler corresponding source archive.
if [[ "$tool" == assembler ]]; then
    [[ -n "$checkouts" ]] || deb_die 64 "the assembler needs CHECKOUTS for its corresponding source"
    keystone_revision="$(json "$review" components libkeystone-spm revision)"
    for component in libkeystone-spm libcapstone-spm; do
        revision="$(json "$review" components "$component" revision)"
        grep -q "\"revision\" : \"$revision\"" "$extension_root/Package.resolved" || deb_die 65 "Package.resolved pins a $component revision other than reviewed $revision"
    done
    apelin_commit="$(git -C "$repository_root" rev-parse HEAD)"
    [[ -z "$(git -C "$repository_root" status --porcelain -- Packages/ApelinToolHost Extensions/AgentTools/Disassembler LICENSE)" ]] || apelin_commit="$apelin_commit, with uncommitted changes"
    archive_name="${package_id}_${version}_source.tar.xz"
    archive="$output_directory/$archive_name"
    if [[ ! -f "$archive" ]]; then
        source_tree="$scratch/source"
        mkdir -p "$source_tree/Apelin/Packages" "$source_tree/Apelin/Extensions/AgentTools" "$source_tree/Dependencies"
        excludes=(--exclude .build --exclude .swiftpm --exclude build --exclude .DS_Store --exclude .git)
        rsync -a "${excludes[@]}" "$repository_root/LICENSE" "$source_tree/Apelin/"
        rsync -a "${excludes[@]}" "$repository_root/Packages/ApelinToolHost" "$source_tree/Apelin/Packages/"
        rsync -a "${excludes[@]}" "$extension_root" "$source_tree/Apelin/Extensions/AgentTools/"
        rsync -a "${excludes[@]}" "$checkouts/libkeystone-spm" "$checkouts/libcapstone-spm" "$source_tree/Dependencies/"
        tar --uid 0 --gid 0 --uname root --gname wheel --no-xattrs --no-mac-metadata -cJf "$scratch/$archive_name" -C "$source_tree" Apelin Dependencies
        mv "$scratch/$archive_name" "$archive"
    fi
    sed -e "s|@VERSION@|$version|g" -e "s|@SOURCE_ARCHIVE@|$archive_name|g" -e "s|@SOURCE_SHA256@|$(sha256 "$archive")|g" \
        -e "s|@APELIN_COMMIT@|$apelin_commit|g" -e "s|@KEYSTONE_REVISION@|$keystone_revision|g" \
        "$packaging/SOURCE.md.in" >"$data_directory/licenses/SOURCE.md"
fi

[[ "${CONFIGURATION:-Release}" == Debug ]] || deb_strip_and_check_private_paths -x "$installed_executable" "$repository_root" "${checkouts%/checkouts}" "${GITHUB_WORKSPACE:-}" "${RUNNER_TEMP:-}" "$HOME"

signed_entitlements="$scratch/entitlements.plist"
if [[ -f "$entitlements" ]]; then
    ldid -S"$entitlements" -Cadhoc "$installed_executable"
    ldid -e "$installed_executable" >"$signed_entitlements"
    deb_require_true "$signed_entitlements" platform-application com.apple.private.security.no-sandbox com.apple.private.security.storage.AppBundles
    deb_require_none "$signed_entitlements" "an agent tool" wiki.qaq.apelin.client com.apple.private.security.storage.AppDataContainers com.apple.security.get-task-allow task_for_pid-allow com.apple.system-task-ports.read com.apple.keystore.device keychain-access-groups
else
    ldid -S -Cadhoc "$installed_executable"
    [[ -z "$(ldid -e "$installed_executable" | tr -d '[:space:]')" ]] || deb_die 65 "$(basename "$installed_executable") is signed with unexpected entitlements"
fi

chmod 0755 "$installed_executable"
find "$staging" -type d -exec chmod 0755 {} +
find "$data_directory" -type f -exec chmod 0644 {} +

installed_size="$(du -sk "$root/usr" | awk '{print $1}')"
deb_render_control "$control_template" "$staging/DEBIAN/control" "$package_id" "$version" "$architecture" "$installed_size" "$flavor"
if grep -rnE '@[A-Z_]+@' "$data_directory"; then deb_die 65 "an unsubstituted placeholder is left in the package (above)"; fi

deb_build_and_verify_meta "$staging" "$temporary_deb" "$package_id" "$version" "$architecture"
contents="$(dpkg-deb --contents "$temporary_deb")"
deb_check_no_sdk "$contents" "$package_id ($flavor)"
grep -F ".$install_prefix/$executable_path" <<<"$contents" | grep -q '^-rwxr-xr-x root/root' || deb_die 65 "the executable is not root-owned 0755 in the package"
grep -F ".$install_prefix/usr/share/apelin/agent-tools/$package_id/manifest.json" <<<"$contents" | grep -q '^-rw-r--r-- root/root' || deb_die 65 "manifest.json is not root-owned 0644 in the package"
for ((index = 0; index < license_count; index++)); do
    grep -qF ".$install_prefix/usr/share/apelin/agent-tools/$package_id/${license_entries[index]}" <<<"$contents" || deb_die 65 "missing license ${license_entries[index]} in package"
done
if awk '{print $1}' <<<"$contents" | grep -qE '^.{5}w|^.{8}w'; then deb_die 65 "something in the package is group- or world-writable"; fi

deb_finalize "$temporary_deb" "$output_deb" "$package_id ($flavor)"
