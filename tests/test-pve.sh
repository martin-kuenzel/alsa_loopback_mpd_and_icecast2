#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs scripts/pve-create-lxc.sh with stubbed Proxmox VE commands: a Docker
# container with systemd takes the place of the LXC, everything else is real.
# Then plays a tone in it and listens to the stream.
#
# Loads snd-aloop and writes to /etc on this machine, hence only runs with
# PVE_TEST_MODIFY_HOST=1. Undoes all that at the end. Needs root and Docker.
# PVE_TEST_BASE=IMAGE uses another base image than debian:13.
# shellcheck disable=SC2317,SC2329  # functions are called through "check"
set -uo pipefail
export LC_ALL=C
umask 022

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
base=${PVE_TEST_BASE:-debian:13}
ctid=101
modules_conf=/etc/modules-load.d/snd-aloop.conf
modprobe_conf=/etc/modprobe.d/snd-aloop.conf
passed=0 failed=0 tmp='' host_changed='' tone_pid=''
export PVE_STUB_PREFIX=pve-test-$$- PVE_STUB_IMAGE=pve-test-$$ PVE_STUB_VERSION=9.1.4
container=$PVE_STUB_PREFIX$ctid

# --- Helpers ----------------------------------------------------------------

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

check() { # NAME COMMAND...
    local name=$1
    shift
    if "$@"; then
        passed=$((passed + 1)); printf 'ok    %s\n' "$name"
    else
        failed=$((failed + 1)); printf 'FAIL  %s\n' "$name"
    fi
}

cleanup() {
    local rc=$?
    if [[ -n $tmp ]] && ((rc)) && docker inspect "$container" >/dev/null 2>&1; then
        echo '--- journal and Icecast log of the container'
        docker exec "$container" journalctl --no-pager -n 60 -u mpd -u icecast2
        docker exec "$container" tail -n 20 /var/log/icecast2/error.log
    fi >&2
    stop_tone
    if [[ -n $tmp ]]; then
        docker rm -f "$container" >/dev/null 2>&1
        docker rmi "$PVE_STUB_IMAGE" >/dev/null 2>&1
        rm -rf -- "$tmp"
    fi
    if [[ -n $host_changed ]]; then
        rm -f "$modules_conf" "$modprobe_conf"
        modprobe -r snd-aloop
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

wait_until() { # SECONDS COMMAND...
    local end=$((SECONDS + $1))
    shift
    until "$@"; do
        ((SECONDS < end)) || return 1
        sleep 1
    done
}

create() { "$root/scripts/pve-create-lxc.sh" -e "$tmp/loopback.env" "$@"; }
inside() { docker exec "$container" "$@"; }
# shellcheck disable=SC2016  # expanded by the inner shell
connects() { timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$ip" "$1" 2>/dev/null; }

# refuses NAME MESSAGE COMMAND...: the command (stdin: $input) has to fail with
# the message before it changes anything.
host_state() {
    ls -l /etc/modules-load.d /etc/modprobe.d "$tmp"/loopback.env 2>&1
    ls -d /sys/module/snd_aloop 2>&1
    docker ps -aq
}
input=''
refuses() {
    local name=$1 message=$2 before
    shift 2
    : >"$PVE_STUB_DIR/calls.log"
    before=$(host_state)
    if "$@" <<<"$input" >"$tmp/out" 2>&1; then
        echo "      it did not fail"
        check "$name" false
    elif ! grep -q "$message" "$tmp/out" || [[ $(host_state) != "$before" ]] ||
        grep -E '^(pct|pveam (update|download))' "$PVE_STUB_DIR/calls.log"; then
        sed 's/^/      /' "$tmp/out"
        check "$name" false
    else
        check "$name" true
    fi
}

request() { # USER:PASSWORD|"" [CURL-OPTION...]
    printf '%s = "%s"\n' url "$url" ${1:+user "$1"} | curl -q --noproxy '*' -s -K - "${@:2}"
}
status() { request "$1" -m 3 -o /dev/null -w '%{http_code}'; }

# Sets $volume to the mean level, in -dB, of 2 s of the stream as the listener.
# It starts with some seconds of the past (Icecast's burst).
listen() {
    local samples
    ffmpeg -nostdin -hide_banner -nostats -xerror -i - -t 2 -af volumedetect -f null - \
        < <(request "listener:$listener_pw" -m 15) >"$tmp/ffmpeg.log" 2>&1 || return
    grep -q 'Audio: vorbis' "$tmp/ffmpeg.log" || return
    samples=$(sed -n 's/.*n_samples: \([0-9]*\).*/\1/p' "$tmp/ffmpeg.log" | tail -n 1)
    volume=$(sed -n 's/.*mean_volume: -\([0-9]*\).*/\1/p' "$tmp/ffmpeg.log")
    [[ -n $samples && -n $volume ]] && ((samples >= 44100))
}
is_silent() { listen && ((volume > 60)); }
is_audible() { listen && ((volume < 30)); }

start_tone() { # the test sound that the script suggests, but endless
    inside speaker-test -c 2 -t sine -l 0 >"$tmp/tone.log" 2>&1 &
    tone_pid=$!
    sleep 1
    kill -0 "$tone_pid" 2>/dev/null || { cat "$tmp/tone.log"; return 1; }
}
stop_tone() {
    [[ -n $tone_pid ]] || return 0
    inside pkill speaker-test
    wait "$tone_pid"
    tone_pid=''
} 2>/dev/null

services_run() { inside systemctl is-active --quiet mpd.service icecast2.service; }
mpd_is_private() { inside mpc status >/dev/null && ! connects 6600 && ! connects 8001; }
no_password_in() { # FILE
    local secret
    for secret in "$source_pw" "$listener_pw" "$admin_pw"; do
        [[ -n $secret ]] || return
        ! grep -qF -- "$secret" "$1" || return
    done
}

# --- Setup ------------------------------------------------------------------

[[ ${PVE_TEST_MODIFY_HOST:-} == 1 ]] ||
    die "this changes the machine it runs on; to do that, set PVE_TEST_MODIFY_HOST=1"
((EUID == 0)) || die "run as root"
for tool in curl docker ffmpeg modprobe unshare; do
    command -v "$tool" >/dev/null || die "required but not installed: $tool"
done
docker info >/dev/null 2>&1 || die "the Docker daemon is not running"
modprobe -n snd-aloop || die "this kernel has no snd-aloop (Ubuntu: package linux-modules-extra-$(uname -r))"
[[ ! -e $modules_conf && ! -e $modprobe_conf && ! -d /sys/module/snd_aloop ]] ||
    die "snd-aloop is already set up here; use another machine"

tmp=$(mktemp -d) || die "cannot create a temporary directory"
export PVE_STUB_DIR=$tmp/state
mkdir "$tmp/bin" "$PVE_STUB_DIR" "$tmp/image"
for tool in pct pveam pvesm pvesh pveversion; do
    ln -s "$root/tests/pve-stub.sh" "$tmp/bin/$tool"
done
export PATH=$tmp/bin:$PATH

# What a Proxmox template has and a Docker image has not. policy-rc.d would keep
# packages from starting their services.
cat >"$tmp/image/Dockerfile" <<END
FROM $base
RUN apt-get update && apt-get install -y systemd-sysv dbus procps iproute2 && rm -f /usr/sbin/policy-rc.d
END
docker build -q -t "$PVE_STUB_IMAGE" "$tmp/image" >/dev/null || die "cannot build the container image"

# --- Refusals ---------------------------------------------------------------

# Without its capabilities, root can only read files of its own: use a copy.
install -D "$root/scripts/pve-create-lxc.sh" "$tmp/scripts/pve-create-lxc.sh"
refuses "needs root" 'run as root' unshare --user "$tmp/scripts/pve-create-lxc.sh" -y
PVE_STUB_VERSION=8.3.5 refuses "old Proxmox VE" '8.4 or newer' create -y
refuses "id in use" 'id 100 is in use' create -y -i 100
refuses "invalid id" 'invalid container id' create -y -i 12
refuses "unsuitable storage" 'cannot hold containers' create -y -s local
input=n refuses "cancelled" cancelled create
refuses "no answer" cancelled create

# --- The real thing ---------------------------------------------------------

host_changed=1
create -i "$ctid" <<<y >"$tmp/create.log" 2>&1
rc=$?
cat "$tmp/create.log"
echo
((rc == 0)) || die "pve-create-lxc.sh failed"

ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$container")
url=http://$ip:8000/mpd.ogg
credentials=$(inside cat /root/icecast-credentials.txt)
mapfile -t passwords < <(sed -n 's/^ *password *//p' <<<"$credentials")
listener_pw=${passwords[0]:-} admin_pw=${passwords[1]:-}
source_pw=$(sed -n 's/^ICECAST_SOURCE_PASSWORD=//p' "$tmp/loopback.env")

check "snd-aloop is set up for the next boot" grep -qx snd-aloop "$modules_conf"
check "settings are private" test "$(stat -c %a "$tmp/loopback.env")" = 600
check "credentials are private" test "$(inside stat -c %a /root/icecast-credentials.txt)" = 600
check "no password in the output" no_password_in "$tmp/create.log"
check "no password in any command line" no_password_in "$PVE_STUB_DIR/calls.log"
check "no setup files left behind" inside test ! -e /root/loopback-setup
check "second container with this id" test "$(create -y -i "$ctid" 2>&1)" = "error: id $ctid is in use or not allowed"
check "services run" services_run
check "anonymous listener gets 401" test "$(status '')" = 401
check "MPD and its test stream are private" mpd_is_private
check "silence while nothing plays" wait_until 20 is_silent
check "sound plays to the default device" start_tone
check "listener hears it" wait_until 120 is_audible
stop_tone

docker restart -t 60 "$container" >/dev/null || die "cannot restart the container"
ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$container")
url=http://$ip:8000/mpd.ogg
check "restart: services run" wait_until 60 services_run
check "restart: sound plays to the default device" start_tone
check "restart: listener hears it" wait_until 120 is_audible
check "restart: anonymous listener gets 401" test "$(status '')" = 401
check "restart: MPD and its test stream are private" mpd_is_private
stop_tone

printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
