#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$1"
temp=$(mktemp -d)
trap 'find "$temp" -depth -delete' EXIT
mkdir "$temp/set"
build() {
    local path="$temp/input" part=$1 version=$2 arch=$3 output=$4
    install -d -m 0755 "$path/DEBIAN"
    cat >"$path/DEBIAN/control" <<EOF
Package: 1c-enterprise83-$part
Version: $version
Architecture: $arch
Maintainer: ProjZ test <test@example.invalid>
Description: Temporary package metadata for validation
EOF
    dpkg-deb --build --root-owner-group "$path" "$temp/set/$output" >/dev/null
}
die() { printf '%s\n' "$1"; exit 1; }
expect() {
    local code=$1 result
    result=$(platform_inspect "$temp/set") && return 1
    [[ "$result" == "$code" ]]
}
build common 8.3.27-2074 amd64 package-0.deb
build server 8.3.27-2074 amd64 package-1.deb
expect PLATFORM_INCOMPLETE
build client 8.3.27-2074 arm64 package-2.deb
expect PLATFORM_ARCH
build client 8.3.27-2080 amd64 package-2.deb
expect PLATFORM_VERSION_MISMATCH
build client 8.3.27-2074 amd64 package-2.deb
platform_inspect "$temp/set"
[[ "$platform_version" == 8.3.27.2074 && "${#platform_files[@]}" == 3 ]]
build server 8.3.27-2074 amd64 package-3.deb
expect PLATFORM_PACKAGE_INVALID
printf '%s\n' '{"passed":true,"metadataOnly":true,"checked":["valid-amd64-set","incomplete-set","wrong-architecture","mixed-versions","duplicate-package"]}'
