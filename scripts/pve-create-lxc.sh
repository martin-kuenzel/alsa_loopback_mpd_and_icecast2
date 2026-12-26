#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Proxmox VE helper: creates an unprivileged Debian container that streams what
# is played on a loopback sound card. Run as root on the Proxmox VE host.
set -euo pipefail
export LC_ALL=C
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
envfile=$root/config/loopback.env
ctid='' storage=local-lvm template_storage=local bridge=vmbr0 address=dhcp name=loopback-stream yes=''
index=7        # of the loopback card, as in config/templates/snd-aloop.modprobe.conf.in
audio_gid=29   # group "audio" in Debian

usage() {
    cat <<'EOF'
Usage: pve-create-lxc.sh [OPTION...]
  -i CTID      container id (default: next free one)
  -n NAME      host name (default: loopback-stream)
  -s STORAGE   storage for the container (default: local-lvm)
  -t STORAGE   storage for the Debian template (default: local)
  -b BRIDGE    network bridge (default: vmbr0)
  -a ADDRESS   "dhcp" (default) or eg. 192.168.1.50/24,gw=192.168.1.1
  -e ENVFILE   settings (default: config/loopback.env, created if missing)
  -y           do not ask for confirmation
EOF
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

while getopts ':i:n:s:t:b:a:e:yh' opt; do
    case $opt in
        i) ctid=$OPTARG ;;
        n) name=$OPTARG ;;
        s) storage=$OPTARG ;;
        t) template_storage=$OPTARG ;;
        b) bridge=$OPTARG ;;
        a) address=$OPTARG ;;
        e) envfile=$OPTARG ;;
        y) yes=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))
(($# == 0)) || { usage >&2; exit 1; }

# --- Checks, nothing is changed yet -----------------------------------------

((EUID == 0)) || die "run as root on the Proxmox VE host"
for cmd in pct pveam pvesm pvesh pveversion modprobe; do
    command -v "$cmd" >/dev/null || die "$cmd not found; this script runs on a Proxmox VE host"
done
version=$(pveversion | sed -n 's|^pve-manager/\([0-9.]*\).*|\1|p')
[[ $(printf '%s\n' 8.4 "$version" | sort -V | head -n 1) == 8.4 ]] ||
    die "Proxmox VE 8.4 or newer is required, this is ${version:-unknown}"
[[ -n $ctid ]] || ctid=$(pvesh get /cluster/nextid)
[[ $ctid =~ ^[1-9][0-9]{2,8}$ ]] || die "invalid container id"
# Knows the guests of all cluster nodes.
pvesh get /cluster/nextid --vmid "$ctid" >/dev/null 2>&1 || die "id $ctid is in use or not allowed"
pvesm status --storage "$storage" --content rootdir >/dev/null ||
    die "storage $storage cannot hold containers; choose one with -s"
pvesm status --storage "$template_storage" --content vztmpl >/dev/null ||
    die "storage $template_storage cannot hold templates; choose one with -t"
modprobe -n snd-aloop || die "the kernel has no snd-aloop module"

cat <<EOF
This will
  - load the kernel module snd-aloop on this host, now and at every boot
    (/etc/modules-load.d/snd-aloop.conf, /etc/modprobe.d/snd-aloop.conf)
  - create and start the unprivileged Debian container $ctid ($name)
    on $storage, network $bridge, address $address
  - install MPD and Icecast in it; Icecast is reachable from the network
EOF
if [[ -z $yes ]]; then
    read -rp 'Continue? [y/N] ' answer || echo
    [[ $answer == [yY]* ]] || die "cancelled"
fi

# --- Configuration ----------------------------------------------------------

work=$(mktemp -d)
created=''
cleanup() {
    local rc=$?
    rm -rf -- "$work"
    if ((rc)) && [[ -n $created ]]; then
        printf '\nSetup failed. Container %s is kept for inspection. To remove it:\n  pct stop %s; pct destroy %s\n' \
            "$ctid" "$ctid" "$ctid" >&2
    fi
}
trap cleanup EXIT

if [[ ! -e $envfile ]]; then
    step "Creating $envfile with a random source password"
    password=$(od -An -N 24 -t x1 /dev/urandom | tr -d ' \n')
    printf 'ICECAST_SOURCE_PASSWORD=%s\n' "$password" >"$envfile"
fi
"$root/scripts/render-config.sh" -e "$envfile" -o "$work/out" >/dev/null
grep -Eq '^ *host +"(localhost|127\.0\.0\.1)"' "$work/out/mpd-loopback.conf" ||
    die "ICECAST_HOST must be localhost, as Icecast runs in the container"
card=$(sed -n 's/^options snd-aloop .*id=//p' "$work/out/snd-aloop.modprobe.conf")

# --- Host -------------------------------------------------------------------

# Everything secret has been written. PVE creates the container's directories
# with our umask, and the container's own root must be able to enter them.
umask 022

install_config() { # SOURCE TARGET
    cmp -s "$1" "$2" || install -m 0644 --backup=numbered "$1" "$2"
}

step "Loading snd-aloop on the host"
install_config "$work/out/snd-aloop.modules.conf" /etc/modules-load.d/snd-aloop.conf
# modprobe ignores files not ending in .conf, so backups there do no harm.
install_config "$work/out/snd-aloop.modprobe.conf" /etc/modprobe.d/snd-aloop.conf
modprobe snd-aloop
[[ $(readlink "/proc/asound/$card") == "card$index" ]] ||
    die "snd-aloop was already loaded with other options; run: modprobe -r snd-aloop, then try again"

devices=() n=0
for device in "controlC$index" "pcmC${index}D0p" "pcmC${index}D0c" "pcmC${index}D1p" "pcmC${index}D1c"; do
    for ((i = 0; i < 20; i++)); do [[ -c /dev/snd/$device ]] && break; sleep 0.1; done
    [[ -c /dev/snd/$device ]] || die "/dev/snd/$device does not exist"
    devices+=("--dev$n" "/dev/snd/$device,gid=$audio_gid,mode=0660")
    n=$((n + 1))
done

# --- Container --------------------------------------------------------------

step "Creating container $ctid"
pveam update >/dev/null || echo "warning: could not update the template list" >&2
arch=$(dpkg --print-architecture)
template=$(pveam available --section system |
    awk -v arch="_$arch." '$2 ~ /^debian-13-standard_/ && index($2, arch) { print $2 }' | sort -V | tail -n 1)
[[ -n $template ]] || die "no Debian 13 template for $arch available"
pveam list "$template_storage" | grep -F "vztmpl/$template" >/dev/null || pveam download "$template_storage" "$template"

pct create "$ctid" "$template_storage:vztmpl/$template" --hostname "$name" \
    --unprivileged 1 --features nesting=1 --onboot 1 \
    --cores 1 --memory 512 --swap 256 --rootfs "$storage:4" \
    --net0 "name=eth0,bridge=$bridge,ip=$address" "${devices[@]}"
created=1
pct start "$ctid"

step "Waiting for the network"
for ((i = 0; i < 60; i++)); do
    pct exec "$ctid" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
    sleep 1
done
((i < 60)) || die "container $ctid has no network or name resolution"

step "Installing MPD and Icecast"
pct exec "$ctid" -- mkdir -m 0700 /root/loopback-setup
for file in mpd-loopback.conf icecast-mount.xml asound-container.conf; do
    pct push "$ctid" "$work/out/$file" "/root/loopback-setup/$file" --perms 0600
done
pct push "$ctid" "$root/scripts/setup-container.sh" /root/loopback-setup/setup.sh --perms 0700
pct push "$ctid" "$root/scripts/check-setup.sh" /usr/local/sbin/check-setup --perms 0755
pct exec "$ctid" -- /root/loopback-setup/setup.sh /root/loopback-setup
pct exec "$ctid" -- rm -r /root/loopback-setup

step "Checking"
pct exec "$ctid" -- /usr/local/sbin/check-setup

cat <<EOF

Done. Container $ctid has the address(es): $(pct exec "$ctid" -- hostname -I)
Accounts and passwords:  pct exec $ctid -- cat /root/icecast-credentials.txt
Test sound:              pct exec $ctid -- speaker-test -c 2 -t sine -l 1
EOF
