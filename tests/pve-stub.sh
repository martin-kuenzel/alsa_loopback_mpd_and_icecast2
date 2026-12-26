#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Stands in for pct, pveam, pvesm, pvesh and pveversion in tests/test-pve.sh,
# depending on the name it is called by. Containers are Docker containers.
# Anything the real tools would reject, or this does not know, is an error.
#   PVE_STUB_DIR      state; every call is recorded in calls.log there
#   PVE_STUB_IMAGE    image that takes the place of the Debian template
#   PVE_STUB_PREFIX   prefix of the names of the Docker containers
#   PVE_STUB_VERSION  version of Proxmox VE to report
set -euo pipefail

tool=${0##*/}
newest=debian-13-standard_13.10-1_$(dpkg --print-architecture).tar.zst
used_id=100

die() { printf '%s stub: %s\n' "$tool" "$*" >&2; exit 2; }
expect() { [[ $1 =~ ^($2)$ ]] || die "unexpected argument: $1 (expected $2)"; }
in_use() { [[ $1 == "$used_id" ]] || docker inspect "$PVE_STUB_PREFIX$1" >/dev/null 2>&1; }
running() { [[ $(docker inspect -f '{{.State.Running}}' "$1") == true ]] || die "container is not running"; }

printf '%s %s\n' "$tool" "$*" >>"$PVE_STUB_DIR/calls.log"

pct_create() { # CTID TEMPLATE OPTION...
    local ctid=$1 template=$2 key value path gid mode n=0
    local -A opt=()
    local init='mount -o remount,rw /sys/fs/cgroup; umount /proc/asound'
    local -a devices=()
    [[ $(umask) == *022 ]] || die "umask $(umask): PVE would create directories the container cannot enter"
    expect "$ctid" '[1-9][0-9]{2,8}'
    ! in_use "$ctid" || die "id in use"
    expect "$template" "local:vztmpl/$newest"
    [[ -e $PVE_STUB_DIR/template ]] || die "the template was not downloaded"
    shift 2
    while (($#)); do
        (($# >= 2)) || die "no value for $1"
        key=$1 value=$2
        shift 2
        [[ ! -v opt[$key] ]] || die "$key is given twice"
        opt[$key]=$value
        case $key in
            --hostname) expect "$value" '[a-z0-9-]+' ;;
            --unprivileged | --onboot) expect "$value" 1 ;;
            --features) expect "$value" nesting=1 ;;
            --cores | --memory | --swap) expect "$value" '[0-9]+' ;;
            --rootfs) expect "$value" 'local-lvm:[0-9]+' ;;
            --net0) expect "$value" 'name=eth0,bridge=vmbr0,ip=(dhcp|[0-9.]+/[0-9]+,gw=[0-9.]+)' ;;
            --dev[0-9])
                expect "$value" '/dev/snd/(controlC7|pcmC7D[01][pc]),gid=[0-9]+,mode=0[0-7]{3}'
                IFS=, read -r path gid mode <<<"$value"
                [[ -c $path ]] || die "$path is not a device"
                devices+=(--device "$path")
                # Like PVE: the options decide who may use the device, not the host.
                init+="; chown 0:${gid#gid=} $path; chmod ${mode#mode=} $path"
                n=$((n + 1)) ;;
            *) die "unknown option $key" ;;
        esac
    done
    for key in --hostname --unprivileged --features --rootfs --net0; do
        [[ -v opt[$key] ]] || die "$key is missing"
    done
    ((n == 5)) || die "expected 5 devices, got $n"

    # Closest to an LXC: systemd as init, writable cgroup, visible /proc/asound,
    # but no user namespace. Stopping cleanly needs systemd's own signal.
    docker create --name "$PVE_STUB_PREFIX$ctid" --hostname "${opt[--hostname]}" \
        --cgroupns private --cap-add SYS_ADMIN --security-opt apparmor=unconfined \
        --tmpfs /run --tmpfs /run/lock --stop-signal SIGRTMIN+3 --env container=lxc \
        "${devices[@]}" "$PVE_STUB_IMAGE" sh -c "$init; exec /sbin/init" >/dev/null
}

pct_push() { # CTID FILE DESTINATION --perms MODE
    [[ $# == 5 && $4 == --perms ]] || die "unexpected arguments"
    expect "$5" '0[0-7]{3}'
    running "$PVE_STUB_PREFIX$1"
    # shellcheck disable=SC2016  # expanded in the container
    docker exec -i "$PVE_STUB_PREFIX$1" \
        sh -c 'umask 077; cat >"$1" && chmod "$2" "$1"' sh "$3" "$5" <"$2"
}

pct_exec() { # CTID -- COMMAND...
    local ctid=$1 separator=$2
    shift 2
    expect "$separator" --
    running "$PVE_STUB_PREFIX$ctid"
    # As with lxc-attach, stdin and umask are those of the caller.
    # shellcheck disable=SC2016
    exec docker exec -i --env LC_ALL "$PVE_STUB_PREFIX$ctid" \
        sh -c 'umask "$1"; shift; exec "$@"' sh "$(umask)" "$@"
}

case "$tool ${1:-}" in
    'pveversion ')
        echo "pve-manager/$PVE_STUB_VERSION/0123456789abcdef (running kernel: $(uname -r))" ;;
    'pvesh get')
        expect "$*" 'get /cluster/nextid( --vmid [0-9]+)?'
        if (($# == 4)); then
            ! in_use "$4" || die "guest ID $4 is already in use"
            echo "$4"
        else
            id=$used_id
            while in_use "$id"; do id=$((id + 1)); done
            echo "$id"
        fi ;;
    'pvesm status')
        expect "$*" 'status --storage (local-lvm --content rootdir|local --content vztmpl)'
        printf 'Name Type Status\n%s x active\n' "$3" ;;
    'pveam update') expect "$*" update ;;
    'pveam available')
        expect "$*" 'available --section system'
        printf 'system          %s\n' debian-12-standard_12.12-1_amd64.tar.zst \
            "$newest" "${newest/13.10/13.9}" debian-13-standard_13.11-1_other.tar.zst ;;
    'pveam list')
        expect "$*" 'list local'
        echo 'NAME                         SIZE'
        [[ ! -e $PVE_STUB_DIR/template ]] || echo "local:vztmpl/$newest  123.00MB" ;;
    'pveam download')
        expect "$*" "download local $newest"
        touch "$PVE_STUB_DIR/template" ;;
    'pct create') pct_create "${@:2}" ;;
    'pct start')
        (($# == 2)) || die "unexpected arguments"
        docker start "$PVE_STUB_PREFIX$2" >/dev/null ;;
    'pct push') pct_push "${@:2}" ;;
    'pct exec') pct_exec "${@:2}" ;;
    *) die "unknown command: ${1:-}" ;;
esac
