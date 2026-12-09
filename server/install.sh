#!/usr/bin/env bash
set -Eeuo pipefail
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
die() {
    local component=${2:-} dependency=${3:-}
    if [[ "$component" == base || "$component" == xvfb ]]; then
        printf '{"ok":false,"code":"%s","component":"%s","dependency":"%s"}\n' "$1" "$component" "$dependency"
    else
        printf '{"ok":false,"code":"%s"}\n' "$1"
    fi
    exit 1
}
trap 'die INSTALL_FAILED' ERR
virtual_display=false
if [[ $# == 2 && $2 == --with-virtual-display ]]; then virtual_display=true; set -- "$1"; fi
[[ $EUID == 0 && $# == 1 ]] || die ADMIN_REQUIRED
operator=$1
[[ "$operator" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]] || die INVALID_INSTALL_REQUEST
id "$operator" >/dev/null 2>&1 || die INVALID_OPERATOR
staging=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# OS properties are read as data, never sourced from a supplied file.
grep -qx 'ID=ubuntu' /etc/os-release || die UNSUPPORTED_OS
[[ $(uname -m) == x86_64 && $(cat /proc/1/comm) == systemd ]] || die UNSUPPORTED_OS
cd "$staging"
sha256sum --check --strict SHA256SUMS >/dev/null 2>&1 || die PACKAGE_HASH_MISMATCH
dependencies_ready() {
    local command
    for command in python3 jq git unzip flock unshare sudo runuser visudo sha256sum curl openssl ssh-keygen ssh-keyscan; do
        command -v "$command" >/dev/null || return 1
    done
}
virtual_display_ready() { command -v xvfb-run >/dev/null && command -v Xvfb >/dev/null && command -v xauth >/dev/null; }
if ! dependencies_ready && command -v cloud-init >/dev/null; then
    timeout 180s cloud-init status --wait >/dev/null 2>&1 || true
fi
if [[ -d "$staging/offline" ]]; then
    source "$staging/lib/install-offline.sh"
    install_offline_dependencies "$staging/offline-ubuntu-24.04-amd64.tsv" "$staging/offline" base dependencies_ready || exit $?
elif ! dependencies_ready; then
    apt-get -o DPkg::Lock::Timeout=120 update -qq >/dev/null 2>&1 || die SYSTEM_PACKAGES_REQUIRED
    apt-get -o DPkg::Lock::Timeout=120 install -y -qq python3 jq git unzip util-linux sudo ca-certificates curl openssl openssh-client >/dev/null 2>&1 || die SYSTEM_PACKAGES_REQUIRED
fi
if [[ "$virtual_display" == true ]] && ! virtual_display_ready; then
    if [[ -d "$staging/offline" ]]; then
        install_offline_dependencies "$staging/offline-xvfb-ubuntu-24.04-amd64.tsv" "$staging/offline-xvfb" xvfb virtual_display_ready || exit $?
    else
        apt-get -o DPkg::Lock::Timeout=120 update -qq >/dev/null 2>&1 || die SYSTEM_PACKAGES_REQUIRED xvfb
        apt-get -o DPkg::Lock::Timeout=120 install -y -qq --no-install-recommends xvfb xauth >/dev/null 2>&1 || die SYSTEM_PACKAGES_REQUIRED xvfb
    fi
fi
install -d -o root -g root -m 0755 /etc/projz-sync
maintenance_file=/etc/projz-sync/maintenance.lock
[[ ! -L "$maintenance_file" ]] || die INSTALL_FAILED
(umask 077; : >>"$maintenance_file")
[[ -f "$maintenance_file" && $(stat -c '%u:%g:%a' "$maintenance_file") == 0:0:600 ]] || die INSTALL_FAILED
exec {maintenance}<"$maintenance_file"
flock -nx "$maintenance" || die BUSY
source "$staging/lib/deployment.sh"
deployment_active && die BUSY
command -v systemd-creds >/dev/null || die CREDENTIAL_TOOL_REQUIRED
platform_version=''
if [[ -d "$staging/platform" ]]; then
    root_packages=$(mktemp -d /var/tmp/projz-platform.XXXXXXXX)
    trap 'rm -f -- "$root_packages"/package-*.deb; rmdir -- "$root_packages" || true' EXIT
    shopt -s nullglob
    for file in "$staging"/platform/*.deb; do
        name=${file##*/}
        [[ "$name" =~ ^package-[0-5]\.deb$ && -f "$file" && ! -L "$file" ]] || die PLATFORM_PACKAGE_INVALID
        expected=$(awk -v name="platform/$name" '$2 == name && NF == 2 {print $1}' "$staging/SHA256SUMS")
        [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || die PACKAGE_HASH_MISMATCH
        install -m 0644 -- "$file" "$root_packages/$name"
        [[ $(sha256sum "$root_packages/$name" | cut -d' ' -f1) == "$expected" ]] || die PACKAGE_HASH_MISMATCH
    done
    # The package directory is traversable for apt's unprivileged reader.
    chmod 0755 "$root_packages"
    source "$staging/lib/install-platform.sh"
    platform_install "$root_packages"
fi
getent group projz-sync >/dev/null || groupadd --system projz-sync
id projz-sync >/dev/null 2>&1 || useradd --system --gid projz-sync --home-dir /var/lib/projz-sync --shell /usr/sbin/nologin projz-sync
getent group projz-sync-operators >/dev/null || groupadd --system projz-sync-operators
usermod -a -G projz-sync-operators "$operator"
install -d -o root -g root -m 0755 /opt/projz-sync /opt/projz-sync/releases /opt/projz-sync/tools /etc/projz-sync /usr/local/libexec
install -d -o projz-sync -g projz-sync -m 0700 /var/lib/projz-sync /var/log/projz-sync
# Uploaded system packages affect preparation, while installed service files determine the release.
release_id="0.6.1-$(awk '$2 !~ /^(platform|offline|offline-xvfb)\//' SHA256SUMS | sha256sum | cut -c1-12)"
release="/opt/projz-sync/releases/$release_id"
previous=$(deployment_release current || true)
if [[ -n "$previous" && "$previous" != "$release" && ! -d "$previous/units" ]]; then
    install -d -o root -g root -m 0755 "$previous/units"
    for unit in "${deployment_units[@]}"; do
        install -o root -g root -m 0644 "/etc/systemd/system/$unit" "$previous/units/$unit"
    done
fi
install -d -o root -g root -m 0755 "$release/lib" "$release/hooks" "$release/units"
for file in projz-control.sh projz-worker.sh projz-recover.sh lib/store.sh lib/jobs.sh lib/validate.jq \
    lib/history.sh lib/history-source.sh lib/history-git.sh lib/history-control.sh lib/git-credential.sh lib/git-ssh.sh \
    lib/secrets.sh lib/access.sh lib/profile-actions.sh lib/credential-vault.py lib/platform-version.sh lib/source-native-trial.sh lib/history-report.py lib/history-bot.py lib/history-cache.py hooks/pre-push; do
    [[ -f "$staging/$file" && ! -L "$staging/$file" ]] || die PACKAGE_INCOMPLETE
    install -o root -g root -m 0755 "$staging/$file" "$release/$file"
done
tool_one=OneScript-2.2.0-linux-x64.zip
tool_git=gitsync-3.8.0.ospx
[[ $(sha256sum "$staging/tools/$tool_one" | cut -d' ' -f1) == 3b3b0a96e141d6758b74cbf492d5e5c11823bfd92318caff1aaa19bd500f1df7 ]] || die TOOL_HASH_MISMATCH
[[ $(sha256sum "$staging/tools/$tool_git" | cut -d' ' -f1) == b8356935437ba68f16de43dd1f5fbf4c15bfe6f5b496defc8755196cdefbbb33 ]] || die TOOL_HASH_MISMATCH
# Only these pinned published archives can reach unzip. No user-selected script
# or archive with an arbitrary hash is executed by the installer.
if [[ ! -f /opt/projz-sync/tools/verified.json || ! -x /opt/projz-sync/tools/onescript-2.2.0/bin/oscript || ! -f /opt/projz-sync/tools/gitsync-3.8.0/src/cmd/gitsync.os ]]; then
    install -d -m 0755 /opt/projz-sync/tools/onescript-2.2.0 /opt/projz-sync/tools/gitsync-3.8.0
    unzip -qo "$staging/tools/$tool_one" -d /opt/projz-sync/tools/onescript-2.2.0
    package_dir=$(mktemp -d /opt/projz-sync/tools/package.XXXXXXXX)
    unzip -qo "$staging/tools/$tool_git" -d "$package_dir"
    unzip -qo "$package_dir/content.zip" -d /opt/projz-sync/tools/gitsync-3.8.0
    chmod 0755 /opt/projz-sync/tools/onescript-2.2.0/bin/oscript /opt/projz-sync/tools/onescript-2.2.0/bin/opm
fi
    one_version=$(runuser -u projz-sync -- /opt/projz-sync/tools/onescript-2.2.0/bin/oscript -version)
    git_version=$(runuser -u projz-sync -- /opt/projz-sync/tools/onescript-2.2.0/bin/oscript /opt/projz-sync/tools/gitsync-3.8.0/src/cmd/gitsync.os --version)
    [[ "$one_version" == 2.2.0 && "$git_version" == 3.8.0 ]] || die TOOL_VERSION_MISMATCH
    runuser -u projz-sync -- /opt/projz-sync/tools/onescript-2.2.0/bin/oscript /opt/projz-sync/tools/gitsync-3.8.0/src/cmd/gitsync.os --help >/dev/null
    install -o root -g root -m 0644 "$staging/gitsync-history.os" /opt/projz-sync/tools/gitsync-3.8.0/src/cmd/projz-history.os
    runuser -u projz-sync -- /opt/projz-sync/tools/onescript-2.2.0/bin/oscript -check /opt/projz-sync/tools/gitsync-3.8.0/src/cmd/projz-history.os >/dev/null 2>&1 || die TOOL_ADAPTER_INVALID
    printf '{"oneScriptVersion":"2.2.0","gitsyncVersion":"3.8.0","historyProvider":"native-command-file"}\n' >/opt/projz-sync/tools/verified.json
install -o root -g root -m 0644 /opt/projz-sync/tools/verified.json /etc/projz-sync/installation.json
install -o root -g root -m 0644 "$staging/lib/deployment.sh" /usr/local/libexec/projz-sync-deployment
install -o root -g root -m 0644 "$staging/lib/dispatch.py" /usr/local/libexec/projz-sync-dispatch
install -o root -g root -m 0755 "$staging/projz-admin.sh" /usr/local/libexec/projz-sync-admin
sudoers_file=$(mktemp /etc/sudoers.d/.projz-sync.XXXXXXXX)
printf '%%projz-sync-operators ALL=(root) NOPASSWD: /usr/local/libexec/projz-sync-admin\nprojz-sync ALL=(root) NOPASSWD: /usr/local/libexec/projz-sync-admin\n' >"$sudoers_file"
chmod 0440 "$sudoers_file"
visudo -cf "$sudoers_file" >/dev/null 2>&1 || die SUDOERS_INVALID
mv -T "$sudoers_file" /etc/sudoers.d/projz-sync
install -o root -g root -m 0644 "$staging/systemd/projz-sync@.service.in" "$release/units/projz-sync@.service"
install -o root -g root -m 0644 "$staging/systemd/projz-sync@.timer.in" "$release/units/projz-sync@.timer"
for unit in projz-sync-worker@.service projz-sync-recover.service projz-sync-recover.timer; do install -o root -g root -m 0644 "$staging/systemd/$unit" "$release/units/$unit"; done
deployment_active && die BUSY
# Keep the host key separate from both profiles and the Windows package.
install -d -o root -g root -m 0700 /etc/projz-sync/vault
host_key=/etc/projz-sync/vault/credential.secret
if [[ ! -e "$host_key" ]]; then
    [[ ! -e /etc/projz-sync/vault/initialized ]] || die CREDENTIAL_KEY_MISSING
    SYSTEMD_CREDENTIAL_SECRET="$host_key" systemd-creds setup >/dev/null 2>&1 || die CREDENTIAL_TOOL_REQUIRED
fi
[[ ! -L "$host_key" && -f "$host_key" && $(stat -c '%u:%a' "$host_key") == 0:400 ]] || die CREDENTIAL_KEY_MISSING
touch /etc/projz-sync/vault/initialized
install -o root -g root -m 0644 "$release/lib/credential-vault.py" /usr/local/libexec/projz-sync-vault
for unit in projz-sync-vault.socket projz-sync-vault@.service; do
    install -o root -g root -m 0644 "$staging/systemd/$unit" "/etc/systemd/system/$unit"
done
systemctl daemon-reload
systemctl enable --now projz-sync-vault.socket >/dev/null 2>&1 || die CREDENTIAL_TOOL_REQUIRED
# Probe the actual socket and key before changing the current release.
probe_id=$(cat /proc/sys/kernel/random/uuid)
printf test | runuser -u projz-sync -- /usr/bin/python3 -IB "$release/lib/credential-vault.py" encrypt "$probe_id" setup source >/dev/null || die CREDENTIAL_TOOL_REQUIRED
pending=/etc/projz-sync/credential-migration.pending
migration_was_pending=false
if [[ -f "$pending" ]]; then migration_was_pending=true; fi
install -o root -g root -m 0644 /dev/null "$pending"
deployment_pointer "$release" current
if ! deployment_apply_units "$release/units" ||
    ! systemd-analyze verify /etc/systemd/system/projz-sync-worker@.service /etc/systemd/system/projz-sync@.service /etc/systemd/system/projz-sync@.timer /etc/systemd/system/projz-sync-recover.service /etc/systemd/system/projz-sync-recover.timer >/dev/null 2>&1; then
    if [[ -n "$previous" && "$previous" != "$release" ]]; then
        deployment_pointer "$previous" current
        deployment_apply_units "$previous/units" || true
    fi
    if [[ "$migration_was_pending" == false ]]; then rm -f "$pending"; fi
    die UNIT_INVALID
fi
runuser -u projz-sync -- /usr/bin/python3 -IB "$release/lib/credential-vault.py" migrate || die CREDENTIAL_MIGRATION_FAILED
rm -f "$pending"
if [[ -n "$previous" && "$previous" != "$release" ]]; then deployment_pointer "$previous" previous; fi
rm -f -- "$deployment_paused"
flock -u "$maintenance"
systemctl restart --no-block projz-sync-recover.service >/dev/null 2>&1
systemctl enable --now projz-sync-recover.timer >/dev/null 2>&1
source "$release/lib/platform-version.sh"
ready=false
if platform_history_ready 8.3; then ready=true; fi
printf '{"ok":true,"code":"INSTALLED","scriptVersion":"0.6.1","schemaVersion":2,"executionMode":"production","productionReady":%s,"platformVersion":"%s"}\n' "$ready" "$platform_version"
