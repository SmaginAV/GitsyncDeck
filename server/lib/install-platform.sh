#!/usr/bin/env bash
# Read only Debian metadata until the entire operator-supplied set is checked.
platform_inspect() {
    local directory=$1 file package version arch build part installed
    local -A components=()
    platform_version=''
    shopt -s nullglob
    platform_files=("$directory"/*.deb)
    (("${#platform_files[@]}" >= 3 && "${#platform_files[@]}" <= 6)) || die PLATFORM_INCOMPLETE
    for file in "${platform_files[@]}"; do
        [[ -f "$file" && ! -L "$file" && "${file##*/}" =~ ^package-[0-5]\.deb$ ]] || die PLATFORM_PACKAGE_INVALID
        package=$(dpkg-deb -f "$file" Package 2>/dev/null) || die PLATFORM_PACKAGE_INVALID
        version=$(dpkg-deb -f "$file" Version 2>/dev/null) || die PLATFORM_PACKAGE_INVALID
        arch=$(dpkg-deb -f "$file" Architecture 2>/dev/null) || die PLATFORM_PACKAGE_INVALID
        [[ "$arch" == amd64 ]] || die PLATFORM_ARCH
        [[ "$version" =~ ^(8\.3\.[0-9]{1,4})[-.]([0-9]{1,6})$ ]] || die PLATFORM_PACKAGE_INVALID
        build="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
        [[ -z "$platform_version" || "$build" == "$platform_version" ]] || die PLATFORM_VERSION_MISMATCH
        platform_version=$build
        if [[ "$package" == 1c-enterprise-"$build"-* ]]; then
            part=${package#1c-enterprise-"$build"-}
        elif [[ "$package" == 1c-enterprise83-* ]]; then
            part=${package#1c-enterprise83-}
        else die PLATFORM_PACKAGE_INVALID; fi
        case "$part" in common|server|client|common-nls|server-nls|client-nls) ;; *) die PLATFORM_PACKAGE_INVALID;; esac
        [[ ! -v 'components[$part]' ]] || die PLATFORM_PACKAGE_INVALID
        components[$part]=1
        if installed=$(dpkg-query -W -f='${Status}\t${Version}\n' "$package" 2>/dev/null); then
            if [[ "$installed" == 'install ok installed'$'\t'* && "${installed##*$'\t'}" != "$version" ]]; then
                die PLATFORM_INSTALLED_VERSION
            fi
        fi
    done
    [[ -v 'components[common]' && -v 'components[server]' && -v 'components[client]' ]] || die PLATFORM_INCOMPLETE
}

platform_install() {
    # apt only sees the root-owned copy. It never reads executable package data
    # out of the SFTP user's staging directory.
    platform_inspect "$1"
    unshare --net -- apt-get -y --no-remove --no-install-recommends install "${platform_files[@]}" \
        >/dev/null 2>&1 || die PLATFORM_DEPENDENCIES
    local binary="/opt/1cv8/x86_64/$platform_version/1cv8"
    [[ -f "$binary" && ! -L "$binary" && -x "$binary" && $(stat -c '%u' "$binary") == 0 ]] || die PLATFORM_DESIGNER_MISSING
}
