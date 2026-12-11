#!/usr/bin/env bash
# Build apelin-disassembler and apelin-assembler for iPhoneOS arm64 and package roothide/rootless .debs.
# Usage: Scripts/build-agent-tools.sh [output-directory]

set -Eeuo pipefail

extension_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
repository_root="$(cd -- "$extension_root/../../.." && pwd -P)"
# shellcheck source=Scripts/lib-deb.sh
source "$repository_root/Scripts/lib-deb.sh"

output_directory="${1:-$extension_root/build/Packages}"
scratch_path="${SCRATCH_PATH:-/private/tmp/apelin-agent-tools-spm}"
configuration="${CONFIGURATION:-Release}"
deployment_target=16.0

deb_require_cmd dpkg-deb ldid
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
case "$configuration" in
Release) swift_configuration=release ;;
Debug) swift_configuration=debug ;;
*) deb_die 64 "CONFIGURATION must be Release or Debug, not $configuration" ;;
esac

prefix_maps=()
for private_path in "$repository_root" "$scratch_path"; do
    prefix_maps+=(-Xswiftc -file-prefix-map -Xswiftc "$private_path=." -Xcc "-ffile-prefix-map=$private_path=." -Xcxx "-ffile-prefix-map=$private_path=.")
done

swift_args=(--package-path "$extension_root" --scratch-path "$scratch_path" --configuration "$swift_configuration" --sdk "$sdk" --triple "arm64-apple-ios$deployment_target")
for product in apelin-disassembler apelin-assembler; do
    swift build "${swift_args[@]}" --product "$product" "${prefix_maps[@]}"
done
binaries="$(swift build "${swift_args[@]}" --show-bin-path)"

mkdir -p "$output_directory"
rm -f "$output_directory"/wiki.qaq.apelin.agent-tools.*_source.tar.xz
for flavor in roothide rootless; do
    for tool in disassembler assembler; do
        CONFIGURATION="$configuration" CHECKOUTS="$scratch_path/checkouts" \
            "$extension_root/Scripts/package-agent-tool.sh" "$tool" "$binaries/apelin-$tool" "$flavor" "$output_directory"
    done
done
