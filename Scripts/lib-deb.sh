# Shared helpers for Debian packaging scripts (sourced, not executed directly).

deb_die() { echo "error: $2" >&2; exit "$1"; }

deb_require_cmd() {
    local cmd
    for cmd in "$@"; do command -v "$cmd" >/dev/null || deb_die 69 "$cmd is required (install it with your preferred package manager)"; done
}

deb_flavor_layout() {
    case "$1" in
    roothide) architecture=iphoneos-arm64e; install_prefix= ;;
    rootless) architecture=iphoneos-arm64; install_prefix=/var/jb ;;
    *) deb_die 64 "unknown flavor '$1'; use roothide or rootless" ;;
    esac
}

deb_check_no_libvroot() {
    local binary
    for binary in "$@"; do
        otool -L "$binary" | grep -q 'libvroot' && deb_die 65 "$(basename "$binary") links libvroot; native binaries resolve physical paths themselves" || true
    done
}

deb_check_no_sdk() {
    local contents="$1" label="$2"
    if awk '{print $6}' <<<"$contents" | grep -E '\.sdk(/|$)|(^|/)SDKSettings\.json$'; then
        deb_die 65 "$label contains an Apple SDK (*.sdk/ or SDKSettings.json); Apelin packages never ship Apple SDKs"
    fi
}

deb_strip_and_check_private_paths() {
    local flags="$1" binary="$2" private_path
    shift 2
    /usr/bin/strip "$flags" "$binary"
    [[ "${CONFIGURATION:-Release}" == Debug ]] && return 0
    for private_path in "$@"; do
        [[ -z "$private_path" || "$private_path" == / ]] && continue
        LC_ALL=C grep -aF "$private_path" "$binary" >/dev/null && deb_die 65 "$(basename "$binary") embeds a private build path ($private_path)" || true
    done
}

deb_plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

deb_require_true() {
    local plist="$1" key; shift
    for key in "$@"; do [[ "$(deb_plist_get "$plist" "$key")" == true ]] || deb_die 65 "signed executable is missing entitlement: $key"; done
}

deb_require_absent() { [[ -z "$(deb_plist_get "$1" "$2")" ]] || deb_die 65 "$3 must not carry $2"; }

deb_require_none() {
    local plist="$1" label="$2" key; shift 2
    for key in "$@"; do deb_require_absent "$plist" "$key" "$label"; done
}

deb_render_control() {
    local template="$1" dest="$2" package_id="$3" version="$4" arch="$5" size="$6" flavor="$7"
    local sed_args=(-e "s/@VERSION@/$version/g" -e "s/@ARCHITECTURE@/$arch/g" -e "s/@INSTALLED_SIZE@/$size/g" -e "s/@FLAVOR@/$flavor/g")
    [[ "${8+x}" == x ]] && sed_args+=(-e "s/@DEPENDS@/$8/g")
    sed "${sed_args[@]}" "$template" >"$dest"
    chmod 0644 "$dest"
    [[ "$(sed -n 's/^Package: //p' "$dest")" == "$package_id" ]] || deb_die 65 "control template names a package other than $package_id"
    if grep -nE '@[A-Z_]+@' "$dest"; then deb_die 65 "unsubstituted placeholder left in $dest (above)"; fi
}

deb_build_and_verify_meta() {
    local staging="$1" temp_deb="$2" package_id="$3" version="$4" arch="$5"
    dpkg-deb --root-owner-group -Zzstd -b "$staging" "$temp_deb" >/dev/null
    [[ "$(dpkg-deb -f "$temp_deb" Package)" == "$package_id" ]] || deb_die 65 "Package mismatch in $temp_deb"
    [[ "$(dpkg-deb -f "$temp_deb" Version)" == "$version" ]] || deb_die 65 "Version mismatch in $temp_deb"
    [[ "$(dpkg-deb -f "$temp_deb" Architecture)" == "$arch" ]] || deb_die 65 "Architecture mismatch in $temp_deb"
}

deb_finalize() { mv -f "$1" "$2"; echo "Packaged $3: $2"; shasum -a 256 "$2"; }
