#!/usr/bin/env bash
install_offline_dependencies() (
    local manifest=$1 input=$2 component=$3 ready=$4 format os version architecture package release arch file sha extra actual installed temporary log dependency count=0
    local -a packages=() offline_command=() apt_options=() requested=()
    [[ -f "$manifest" && ! -L "$manifest" && -d "$input" && ! -L "$input" ]] || die OFFLINE_INVALID
    exec {manifest_fd}<"$manifest"
    IFS=$'\t' read -r format os version architecture extra <&"$manifest_fd" || die OFFLINE_INVALID
    [[ "$format:$os:$version:$architecture:$extra" == 'projz-offline-v1:ubuntu:24.04:amd64:' ]] || die OFFLINE_INVALID
    grep -Eq '^VERSION_ID="?24\.04"?$' /etc/os-release || die OFFLINE_OS
    [[ $(dpkg --print-architecture) == amd64 ]] || die OFFLINE_OS
    temporary=$(mktemp -d /var/tmp/projz-offline.XXXXXXXX)
    trap 'find "$temporary" -depth -delete' EXIT
    while IFS=$'\t' read -r package release arch file sha extra <&"$manifest_fd"; do
        [[ "$package" =~ ^[a-z0-9][a-z0-9+.-]{1,70}$ && "$release" =~ ^[0-9][A-Za-z0-9.+:~-]{0,70}$ &&
           "$file" == "$package.deb" && "$sha" =~ ^[0-9a-f]{64}$ && -z "$extra" &&
           ( "$arch" == all || "$arch" == amd64 ) ]] || die OFFLINE_INVALID
        [[ -f "$input/$file" && ! -L "$input/$file" && ! -e "$temporary/$file" ]] || die OFFLINE_INVALID
        install -m 0644 -- "$input/$file" "$temporary/$file"
        actual=$(sha256sum "$temporary/$file" | cut -c1-64)
        [[ "$actual" == "$sha" ]] || die PACKAGE_HASH_MISMATCH
        [[ $(dpkg-deb -f "$temporary/$file" Package 2>/dev/null) == "$package" &&
           $(dpkg-deb -f "$temporary/$file" Version 2>/dev/null) == "$release" &&
           $(dpkg-deb -f "$temporary/$file" Architecture 2>/dev/null) == "$arch" ]] || die OFFLINE_INVALID
        if [[ "$component" == xvfb ]]; then
            # Make verified debs available as candidates. Asking apt to install
            # every Mesa/LLVM deb explicitly can conflict with the host's GPU stack.
            dpkg-deb -f "$temporary/$file" >>"$temporary/Packages"
            printf 'Filename: ./%s\nSize: %s\nSHA256: %s\n\n' "$file" "$(stat -c %s "$temporary/$file")" "$sha" >>"$temporary/Packages"
        fi
        count=$((count+1))
        installed=$(dpkg-query -W -f='${Status}\t${Version}' "$package" 2>/dev/null || true)
        if [[ "$installed" == 'install ok installed'$'\t'* ]] &&
            dpkg --compare-versions "${installed##*$'\t'}" ge "$release"; then continue; fi
        packages+=("$temporary/$file")
    done
    ((count > 0)) || die OFFLINE_INVALID
    if ! "$ready"; then
        (("${#packages[@]}">0)) || die OFFLINE_INCOMPLETE "$component"
        chmod 0755 "$temporary"
        mkdir -m 0755 "$temporary/lists"
        log=$(mktemp "$temporary/apt.XXXXXXXX")
        # Each candidate comes from dpkg's installed state or the verified local files.
        # The namespace is additional isolation on hosts that permit unshare.
        if unshare --net -- true >/dev/null 2>&1; then offline_command=(unshare --net --); fi
        apt_options=(-o DPkg::Lock::Timeout=120 -o Dir::Etc::SourceParts=- -o "Dir::State::lists=$temporary/lists"
            -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=)
        if [[ "$component" == xvfb ]]; then
            printf 'deb [trusted=yes] file:%s ./\n' "$temporary" >"$temporary/local.list"
            chmod 0644 "$temporary/Packages" "$temporary/local.list"
            apt_options+=(-o "Dir::Etc::SourceList=$temporary/local.list")
            LC_ALL=C "${offline_command[@]}" apt-get "${apt_options[@]}" update >"$log" 2>&1 || die OFFLINE_INCOMPLETE "$component"
            requested=(xvfb xauth)
        else
            apt_options+=(-o Dir::Etc::SourceList=/dev/null)
            requested=("${packages[@]}")
        fi
        if ! LC_ALL=C "${offline_command[@]}" apt-get "${apt_options[@]}" \
            -y --no-remove --no-install-recommends install "${requested[@]}" >"$log" 2>&1; then
            dependency=$(LC_ALL=C awk '
                { sub(/^[ ]+/, ""); sub(/[ ]+$/, "") }
                length($0) <= 220 && /^(|[a-z0-9][a-z0-9+.:~-]* +: +)(Depends|PreDepends|Breaks|Conflicts): [a-z0-9]/ &&
                    $0 ~ /^[A-Za-z0-9:.+~_(),=<>| -]+$/ { print; exit }
            ' "$log")
            die OFFLINE_INCOMPLETE "$component" "$dependency"
        fi
        "$ready" || die OFFLINE_INCOMPLETE "$component"
    fi
)
