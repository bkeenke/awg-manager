#!/usr/bin/env bash
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
release=v3.0.20260805
home=/etc/amnezia/amneziawg
unit=awg-quick@awg0
backup=/var/backups/awg-manager
action=${1:-}
die() { echo "ERROR: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die 'Run as root'
case $action in
    status) awg --version; amneziawg-go --version; exit ;;
    install|update|rollback) ;;
    *) die 'Usage: init.sh install|update|status|rollback' ;;
esac
. /etc/os-release
[[ $ID == ubuntu || $ID == debian ]] && [[ $(uname -m) == x86_64 ]] ||
    die 'Requires Debian or Ubuntu on AMD64'
[[ -d /run/systemd/system ]] || die 'Requires systemd'
if [[ $action == install && -e $home/awg-manager.sh ]]; then
    die 'Already installed. Use update'
fi
if [[ $action == rollback ]]; then
    [[ -f $backup/complete && -f $backup$home/awg-manager.sh ]] || die 'No previous manager installation'
    if [[ ! -f $backup/was-awg3 && -f $home/awg0.conf ]] && grep -iq '^[[:space:]]*HeaderProtectionKey' "$home/awg0.conf"; then
        die 'Restore the legacy profile before downgrading binaries'
    fi
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
stage=$work/stage
files=(/usr/bin/awg /usr/bin/awg-quick /usr/bin/amneziawg-go
       /usr/lib/systemd/system/awg-quick@.service /usr/lib/systemd/system/awg-quick.target
       /etc/sysctl.d/90-awg-manager.conf "$home/awg-manager.sh")

fetch() {
    curl -fsSL --retry 3 "$1" -o "$2"
    echo "$3  $2" | sha256sum -c -
}

build() {
    apt-get update
    apt-get install -y build-essential ca-certificates curl iproute2 iptables \
        qrencode procps util-linux
    mkdir -p "$stage/usr/bin" "$stage/etc/sysctl.d" "$stage$home"
    if [[ -n ${BASH_SOURCE[0]:-} && -f $(dirname "${BASH_SOURCE[0]}")/awg-manager.sh ]]; then
        cp "$(dirname "${BASH_SOURCE[0]}")/awg-manager.sh" "$stage$home/"
    else
        curl -fsSL https://raw.githubusercontent.com/jafnhaar/awg-manager/master/awg-manager.sh \
            -o "$stage$home/awg-manager.sh"
    fi
    bash -n "$stage$home/awg-manager.sh"
    grep -q 'HeaderProtectionKey' "$stage$home/awg-manager.sh" || die 'Manager lacks AWG 3.0 support'
    chmod 700 "$stage$home/awg-manager.sh"
    cd "$work"
    fetch https://go.dev/dl/go1.27.5.linux-amd64.tar.gz go.tar.gz \
        174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
    tar -xzf go.tar.gz
    fetch "https://codeload.github.com/amnezia-vpn/amneziawg-go/tar.gz/refs/tags/$release" daemon.tar.gz \
        c3cff49b71955228017f0b939d8ec9aaa5a9b16ae95749a0f5f6b8cf27a19d47
    fetch "https://codeload.github.com/amnezia-vpn/amneziawg-tools/tar.gz/refs/tags/$release" tools.tar.gz \
        ac0966e4cab36bf40c7a621d269c47d94bd153b3fc3f205b371dd0f21d54f36d
    tar -xzf daemon.tar.gz
    tar -xzf tools.tar.gz
    cd "amneziawg-go-${release#v}"
    printf 'package main\nconst Version = "%s"\n' "$release" > version.go
    GOTOOLCHAIN=local "$work/go/bin/go" build -mod=readonly -o "$stage/usr/bin/amneziawg-go" .
    chmod 755 "$stage/usr/bin/amneziawg-go"
    cd "$work/amneziawg-tools-${release#v}/src"
    make
    make install DESTDIR="$stage" WITH_WGQUICK=yes WITH_SYSTEMDUNITS=yes \
        SYSTEMDUNITDIR=/usr/lib/systemd/system
    printf 'net.ipv4.ip_forward=1\n' > "$stage/etc/sysctl.d/90-awg-manager.conf"
    "$stage/usr/bin/awg" --version | grep -F "$release"
    "$stage/usr/bin/amneziawg-go" --version | grep -F "$release"
}

if [[ $action != rollback ]]; then build; fi
mkdir -p "$home"
exec 9>"$home/.manager.lock"
flock -n 9 || die 'Manager is busy'
running=0
if systemctl is-active --quiet "$unit"; then
    running=1
elif ip link show awg0 >/dev/null 2>&1; then
    running=2
fi

restore() {
    local file
    for file in "${files[@]}"; do
        if [[ -f $backup$file ]]; then
            cp -p "$backup$file" "$file.new" && mv -f "$file.new" "$file" || return 1
        else
            rm -f "$file" || return 1
        fi
    done
    systemctl daemon-reload || return 1
    if ((running)); then
        systemctl restart "$unit" || return 1
        awg show awg0 >/dev/null || return 1
    fi
}

if [[ $action == rollback ]]; then
    if ((running == 2)); then awg-quick down awg0; fi
    restore
    echo 'Installation restored'
    exit
fi
mkdir -p "$work/previous" /var/backups
for file in "${files[@]}"; do
    [[ -s $stage$file ]] || die "Missing staged file $file"
    if [[ -f $file ]]; then
        mkdir -p "$work/previous$(dirname "$file")"
        cp -p "$file" "$work/previous$file"
    fi
done
if [[ -f $home/awg0.conf ]] && grep -iq '^[[:space:]]*HeaderProtectionKey' "$home/awg0.conf"; then
    touch "$work/previous/was-awg3"
fi
touch "$work/previous/complete"
if [[ -d $backup ]]; then mv "$backup" "$work/older"; fi
mv "$work/previous" "$backup"
if ((running == 2)); then awg-quick down awg0; fi
trap 'restore || echo "Recovery failed. Inspect $backup" >&2; rm -rf -- "$work"' EXIT
for file in "${files[@]}"; do
    cp -p "$stage$file" "$file.new"
    mv -f "$file.new" "$file"
done
systemctl daemon-reload
if ((running)); then
    systemctl restart "$unit"
    awg show awg0 >/dev/null
fi
trap 'rm -rf -- "$work"' EXIT
echo "Installed $release. Existing profiles are unchanged."
