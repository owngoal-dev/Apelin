#!/usr/bin/env bash
# Package Apelin.app (with ApelinWidgets.appex), apelind and its workers as a signed, verified .deb.

set -Eeuo pipefail

repository_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=Scripts/lib-deb.sh
source "$repository_root/Scripts/lib-deb.sh"

[[ "$#" -eq 13 ]] || deb_die 64 "usage: $0 <app> <daemon> <control> <app-entitlements> <daemon-entitlements> <launch-plist> <output-deb> <package-id> <version> <architecture> <install-prefix> <flavor> <workers-dir>"
app_bundle="$1" daemon_binary="$2" control_template="$3" app_entitlements="$4" daemon_entitlements="$5" launch_plist="$6"
output_deb="$7" package_id="$8" version="$9" expected_arch="${10}" expected_prefix="${11}" flavor="${12}" workers_dir="${13}"

workers=(apelin-environment apelin-build apelin-agent apelin-diagnostics apelin-log-reader)
worker_resources=(kwwk_KWWKAI.bundle)
worker_runtime_libraries=(libswiftCompatibilitySpan.dylib)
packaging_root="$(cd "$(dirname "$control_template")/.." && pwd -P)"
login_profile="$packaging_root/profile.d/wiki.qaq.apelin.sh"
widget_appex=ApelinWidgets.appex widget_bundle_identifier=wiki.qaq.apelin.widgets
widget_entitlements="$packaging_root/ApelinWidgets.entitlements" app_group=group.wiki.qaq.apelin
runestone_bundle=Runestone_Runestone.bundle app_resources=("$runestone_bundle")

# Validate inputs and layout arguments.
[[ -d "$app_bundle" && -f "$app_bundle/Info.plist" ]] || deb_die 66 "$app_bundle is not a complete app bundle; expected Info.plist"
[[ -x "$daemon_binary" ]] || deb_die 66 "daemon binary is missing"
for input in "$login_profile" "$control_template" "$app_entitlements" "$daemon_entitlements" "$launch_plist" "$widget_entitlements"; do
    [[ -f "$input" ]] || deb_die 66 "missing packaging input: $input"
done
/bin/sh -n "$login_profile" || deb_die 65 "$login_profile is not valid sh"
for resource in "${worker_resources[@]}"; do [[ -f "$workers_dir/$resource/Info.plist" ]] || deb_die 66 "worker resource bundle is missing: $resource"; done
for worker in "${workers[@]}"; do
    [[ -x "$workers_dir/$worker" ]] || deb_die 66 "worker binary is missing: $worker"
    [[ -f "$packaging_root/Workers/$worker.entitlements" ]] || deb_die 66 "Packaging/Workers/$worker.entitlements is missing"
done

swift_toolchain_lib="$(dirname "$(xcrun --sdk iphoneos --find swiftc)")/../lib"
runtime_library_sources=()
for library in "${worker_runtime_libraries[@]}"; do
    shopt -s nullglob; candidates=("$swift_toolchain_lib"/swift-*/iphoneos/"$library"); shopt -u nullglob
    [[ "${#candidates[@]}" -eq 1 ]] || deb_die 66 "expected exactly one $library in back-deployment folders, found ${#candidates[@]}"
    [[ "$(otool -D "${candidates[0]}" | tail -n 1)" == "/usr/lib/swift/$library" ]] || deb_die 65 "${candidates[0]} is not installed as /usr/lib/swift/$library"
    runtime_library_sources+=("${candidates[0]}")
done

[[ "$output_deb" == *.deb ]] || deb_die 64 "output must end in .deb"
[[ "$package_id" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || deb_die 64 "invalid package ID '$package_id'"
[[ "$version" =~ ^[0-9A-Za-z.+:~_-]+$ ]] || deb_die 64 "invalid version '$version'"
[[ "$expected_prefix" =~ ^(/[A-Za-z0-9][A-Za-z0-9._-]*)*$ ]] || deb_die 64 "invalid install prefix '$expected_prefix'"
deb_flavor_layout "$flavor"
[[ "$architecture" == "$expected_arch" && "$install_prefix" == "$expected_prefix" ]] || deb_die 64 "flavor, architecture and install prefix name different bootstrap layouts"
rootfs=""; [[ "$flavor" == roothide ]] && rootfs=/rootfs

# Validate app, widget extension, resources and binary linkage.
app_plist="$app_bundle/Info.plist"
app_executable="$(deb_plist_get "$app_plist" CFBundleExecutable)"
bundle_identifier="$(deb_plist_get "$app_plist" CFBundleIdentifier)"
app_version="$(deb_plist_get "$app_plist" CFBundleShortVersionString)"
[[ "$bundle_identifier" == wiki.qaq.apelin && -n "$app_executable" && -x "$app_bundle/$app_executable" ]] || deb_die 65 "$app_bundle is not wiki.qaq.apelin with executable $app_executable"
[[ "$app_version" == "$version" ]] || deb_die 65 "app version '$app_version' does not match package version '$version'"

shopt -s nullglob; built_appexes=("$app_bundle/PlugIns"/*); shopt -u nullglob
[[ "${#built_appexes[@]}" -eq 1 && "$(basename "${built_appexes[0]}")" == "$widget_appex" ]] || deb_die 65 "$app_bundle/PlugIns must hold $widget_appex and nothing else"
widget_plist="$app_bundle/PlugIns/$widget_appex/Info.plist"
widget_executable="$(deb_plist_get "$widget_plist" CFBundleExecutable)"
[[ -n "$widget_executable" && -x "$app_bundle/PlugIns/$widget_appex/$widget_executable" ]] || deb_die 65 "$widget_appex has no executable"
[[ "$(deb_plist_get "$widget_plist" CFBundleIdentifier)" == "$widget_bundle_identifier" \
    && "$(deb_plist_get "$widget_plist" CFBundleShortVersionString)" == "$app_version" \
    && "$(deb_plist_get "$widget_plist" CFBundleVersion)" == "$(deb_plist_get "$app_plist" CFBundleVersion)" \
    && "$(deb_plist_get "$widget_plist" NSExtension:NSExtensionPointIdentifier)" == com.apple.widgetkit-extension ]] \
    || deb_die 65 "$widget_appex must be $widget_bundle_identifier, a WidgetKit extension with the app's version and build"

deb_check_no_libvroot "$daemon_binary" "$app_bundle/$app_executable" "$app_bundle/PlugIns/$widget_appex/$widget_executable" "${workers[@]/#/$workers_dir/}"
[[ -f "$app_bundle/Licenses.json" ]] || deb_die 65 "$app_bundle has no Licenses.json — Collect Licenses did not run"
for resource in "${app_resources[@]}"; do [[ -f "$app_bundle/$resource/Info.plist" ]] || deb_die 65 "$app_bundle lacks $resource"; done
for required in Assets.car PrivacyInfo.xcprivacy en.lproj/Localizable.strings; do [[ -e "$app_bundle/$runestone_bundle/$required" ]] || deb_die 65 "$runestone_bundle lacks $required"; done
[[ -z "$(/usr/bin/find "$app_bundle" -name '*.icon' -print -quit)" ]] || deb_die 65 "an .icon is in the app bundle; ship AppIcon.appiconset only"

# Stage payload.
output_name="$(basename "$output_deb")"
mkdir -p "$(dirname "$output_deb")"
output_directory="$(cd "$(dirname "$output_deb")" && pwd -P)"
output_deb="$output_directory/$output_name"
staging="$(mktemp -d "${TMPDIR:-/tmp}/apelin-deb.XXXXXX")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/apelin-deb-scratch.XXXXXX")"
temporary_deb="$output_directory/.$output_name.tmp.$$"
trap 'rm -rf -- "${staging:?}" "${scratch:?}"; rm -f "$temporary_deb"' EXIT
chmod 0755 "$staging"

debian="$staging/DEBIAN" installed_root="$staging$install_prefix"
installed_app="$installed_root/Applications/Apelin.app" installed_widget="$installed_root/Applications/Apelin.app/PlugIns/$widget_appex"
installed_daemon="$installed_root/usr/libexec/apelind" installed_plist="$installed_root/Library/LaunchDaemons/wiki.qaq.apelind.plist"
installed_workers="$installed_root/usr/libexec/apelin" installed_profile="$installed_root/etc/profile.d/wiki.qaq.apelin.sh"
mkdir -p "$debian" "$(dirname "$installed_app")" "$(dirname "$installed_daemon")" "$(dirname "$installed_plist")" "$installed_workers" "$(dirname "$installed_profile")"

cp "$login_profile" "$installed_profile"; chmod 0644 "$installed_profile"
/usr/bin/ditto "$app_bundle" "$installed_app"
/usr/bin/ditto "$daemon_binary" "$installed_daemon"; chmod 0755 "$installed_daemon"
sed -e "s|@PREFIX@|$install_prefix|g" -e "s|@ROOTFS@|$rootfs|g" "$launch_plist" >"$installed_plist"
[[ "$(deb_plist_get "$installed_plist" ProgramArguments:0)" == "$install_prefix/usr/libexec/apelind" ]] || deb_die 65 "the launch daemon does not point at the installed apelind"
chmod 0644 "$installed_plist"
rm -rf -- "${installed_app:?}/_CodeSignature" "${installed_widget:?}/_CodeSignature"
rm -f "$installed_app/embedded.mobileprovision" "$installed_widget/embedded.mobileprovision"

for worker in "${workers[@]}"; do /usr/bin/ditto "$workers_dir/$worker" "$installed_workers/$worker"; chmod 0755 "$installed_workers/$worker"; done
for resource in "${worker_resources[@]}"; do /usr/bin/ditto "$workers_dir/$resource" "$installed_workers/$resource"; chmod -R u=rwX,go=rX "$installed_workers/$resource"; done
for src in "${runtime_library_sources[@]}"; do /usr/bin/ditto "$src" "$installed_workers/${src##*/}"; chmod 0755 "$installed_workers/${src##*/}"; done

# Strip, verify no private paths, sign inside out, check @rpath dependencies.
private_paths=("$repository_root" "${GITHUB_WORKSPACE:-}" "${RUNNER_TEMP:-}")
shopt -s nullglob; embedded=("$installed_app/Frameworks"/*.dylib "$installed_app/Frameworks"/*.framework); shopt -u nullglob
for library in ${embedded[@]+"${embedded[@]}"}; do
    if [[ -d "$library" ]]; then
        rm -rf -- "${library:?}/_CodeSignature"
        lib_exec="$(deb_plist_get "$library/Info.plist" CFBundleExecutable)"
        [[ -n "$lib_exec" ]] || deb_die 65 "$library lacks CFBundleExecutable"
        library_binary="$library/$lib_exec"
    else
        library_binary="$library"
    fi
    deb_strip_and_check_private_paths -xS "$library_binary" "${private_paths[@]}"
    ldid -S -Cadhoc "$library_binary"
done

deb_strip_and_check_private_paths -xS "$installed_app/$app_executable" "${private_paths[@]}"
deb_strip_and_check_private_paths -xS "$installed_daemon" "${private_paths[@]}"
ldid -S"$app_entitlements" -Cadhoc "$installed_app/$app_executable"
ldid -S"$daemon_entitlements" -Cadhoc "$installed_daemon"
for worker in "${workers[@]}"; do
    deb_strip_and_check_private_paths -xS "$installed_workers/$worker" "${private_paths[@]}"
    ldid -S"$packaging_root/Workers/$worker.entitlements" -Cadhoc "$installed_workers/$worker"
done
for library in "${worker_runtime_libraries[@]}"; do ldid -S -Cadhoc "$installed_workers/$library"; done
deb_strip_and_check_private_paths -xS "$installed_widget/$widget_executable" "${private_paths[@]}"
ldid -S"$widget_entitlements" -Cadhoc "$installed_widget/$widget_executable"
python3 -I -B "$repository_root/Scripts/check-rpath-dependencies.py" "$staging" "$install_prefix"

# Read back and verify signed entitlements.
require_app_group() {
    [[ "$(deb_plist_get "$1" com.apple.security.application-groups | sed -n 's/^ *\(group\.[^ ]*\)$/\1/p')" == "$app_group" ]] || deb_die 65 "$2 must carry exactly the App Group $app_group"
}

app_signed="$scratch/app-entitlements.plist"
ldid -e "$installed_app/$app_executable" >"$app_signed"
deb_require_true "$app_signed" wiki.qaq.apelin.client platform-application com.apple.private.security.no-sandbox com.apple.private.security.storage.AppBundles com.apple.private.security.storage.AppDataContainers
[[ -n "$(deb_plist_get "$app_signed" com.apple.security.iokit-user-client-class:0)" ]] || deb_die 65 "app is missing the GPU iokit-user-client-class list"
[[ "$(deb_plist_get "$app_signed" com.apple.security.exception.mach-lookup.global-name:0)" == wiki.qaq.apelin.service ]] || deb_die 65 "app is missing the daemon mach lookup entitlement"
[[ "$(deb_plist_get "$app_signed" com.apple.private.usernotifications.bundle-identifiers:0)" == "$bundle_identifier" ]] || deb_die 65 "app is missing usernotifications bundle-identifiers for $bundle_identifier"
[[ "$(deb_plist_get "$installed_app/Info.plist" SBAppUsesLocalNotifications)" == true ]] || deb_die 65 "app Info.plist is missing SBAppUsesLocalNotifications"
for value in spi data-allowed-write; do
    deb_plist_get "$app_signed" com.apple.CommCenter.fine-grained | grep -Eq "^[[:space:]]*$value\$" || deb_die 65 "app is missing com.apple.CommCenter.fine-grained $value"
done
deb_require_none "$app_signed" "the app" com.apple.private.security.no-container wiki.qaq.irisin.client com.apple.private.security.container-required com.apple.private.skip-library-validation
require_app_group "$app_signed" "the app"

widget_signed="$scratch/widget-entitlements.plist"
ldid -e "$installed_widget/$widget_executable" >"$widget_signed"
require_app_group "$widget_signed" "$widget_appex"
deb_require_none "$widget_signed" "$widget_appex" wiki.qaq.apelin.client wiki.qaq.irisin.client platform-application com.apple.private.security.no-sandbox com.apple.private.security.no-container com.apple.private.security.container-required com.apple.private.security.storage.AppBundles com.apple.private.security.storage.AppDataContainers com.apple.private.skip-library-validation com.apple.security.exception.mach-lookup.global-name com.apple.security.iokit-user-client-class

daemon_signed="$scratch/daemon-entitlements.plist"
ldid -e "$installed_daemon" >"$daemon_signed"
deb_require_true "$daemon_signed" platform-application com.apple.private.security.no-sandbox wiki.qaq.irisin.client com.apple.private.security.storage.AppBundles com.apple.private.security.storage.AppDataContainers
[[ "$(deb_plist_get "$daemon_signed" com.apple.private.usernotifications.bundle-identifiers:0)" == "$bundle_identifier" ]] || deb_die 65 "apelind is missing usernotifications bundle-identifiers for $bundle_identifier"
deb_require_none "$daemon_signed" apelind wiki.qaq.apelin.client com.apple.security.iokit-user-client-class

worker_signed_plists=()
for worker in "${workers[@]}"; do
    worker_signed="$scratch/$worker-entitlements.plist"
    ldid -e "$installed_workers/$worker" >"$worker_signed"
    deb_require_true "$worker_signed" platform-application com.apple.private.security.no-sandbox
    deb_require_none "$worker_signed" "$worker" wiki.qaq.apelin.client wiki.qaq.irisin.client com.apple.private.usernotifications.bundle-identifiers com.apple.security.exception.mach-lookup.global-name
    worker_signed_plists+=("$worker_signed")
done
python3 -I -B "$repository_root/Scripts/check-plists.py" entitlements "$app_signed" "$widget_signed" "$daemon_signed" "${worker_signed_plists[@]}"

# Render DEBIAN metadata, build, and verify the resulting package.
installed_size="$(du -sk "$installed_root/Applications" "$installed_root/usr" "$installed_root/Library" | awk '{t+=$1} END {print t}')"
deb_render_control "$control_template" "$debian/control" "$package_id" "$version" "$architecture" "$installed_size" "$flavor"
for script in postinst prerm postrm; do
    sed -e "s|@PREFIX@|$install_prefix|g" "$packaging_root/DEBIAN/$script" >"$debian/$script"
    sh -n "$debian/$script"; chmod 0755 "$debian/$script"
done
if grep -nE '@[A-Z_]+@' "$debian/postinst" "$debian/prerm" "$debian/postrm" "$installed_plist"; then deb_die 65 "an unsubstituted placeholder is left in the package (above)"; fi

deb_build_and_verify_meta "$staging" "$temporary_deb" "$package_id" "$version" "$architecture"
[[ "$(dpkg-deb -f "$temporary_deb" Recommends)" == "wiki.qaq.apelin.dev.app, wiki.qaq.apelin.dev.tweak, wiki.qaq.apelin.dev.cli, wiki.qaq.apelin.dev.preferences" ]] \
    || deb_die 65 "Recommends must name exactly the four development extensions"
dpkg-deb -f "$temporary_deb" Depends Pre-Depends | grep -qE 'wiki\.qaq\.apelin\.(dev|agent-tools)\.' && deb_die 65 "the IDE must not depend on an extension" || true
dpkg-deb -f "$temporary_deb" Recommends Suggests | grep -qF 'wiki.qaq.apelin.agent-tools.' && deb_die 65 "the IDE recommends or suggests an agent tool extension" || true

contents="$(dpkg-deb --contents "$temporary_deb")"
deb_check_no_sdk "$contents" "Apelin ($flavor)"
expected_paths=("Applications/Apelin.app/$app_executable" "Applications/Apelin.app/Licenses.json" "Applications/Apelin.app/PlugIns/$widget_appex/$widget_executable"
    "usr/libexec/apelind" "Library/LaunchDaemons/wiki.qaq.apelind.plist" "etc/profile.d/wiki.qaq.apelin.sh")
for resource in "${app_resources[@]}"; do expected_paths+=("Applications/Apelin.app/$resource/Info.plist"); done
for worker in "${workers[@]}"; do expected_paths+=("usr/libexec/apelin/$worker"); done
for resource in "${worker_resources[@]}"; do expected_paths+=("usr/libexec/apelin/$resource/Info.plist"); done
for library in "${worker_runtime_libraries[@]}"; do expected_paths+=("usr/libexec/apelin/$library"); done
for rel in "${expected_paths[@]}"; do grep -Fq ".$install_prefix/$rel" <<<"$contents" || deb_die 65 "package is missing .$install_prefix/$rel"; done

deb_finalize "$temporary_deb" "$output_deb" "Apelin ($flavor)"
