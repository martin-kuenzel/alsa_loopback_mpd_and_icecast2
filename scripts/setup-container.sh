#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Sets up MPD and Icecast in a FRESH Debian/Ubuntu container that is used for
# nothing else. Normally run by scripts/pve-create-lxc.sh.
# Usage: setup-container.sh DIR    (DIR: files written by render-config.sh)
set -euo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

credentials=/root/icecast-credentials.txt
icecast_xml=/etc/icecast2/icecast.xml

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
secret() { od -An -N 16 -t x1 /dev/urandom | tr -d ' \n'; }

((EUID == 0)) || die "run as root"
[[ $# == 1 && -r ${1:-}/mpd-loopback.conf ]] || die "usage: setup-container.sh DIR"
dir=$1
# This script replaces /etc/mpd.conf, so it must not run on a normal machine.
[[ -e /run/systemd/container ]] || die "this is not a container"
[[ ! -e /etc/mpd-loopback.conf ]] || die "this container is already set up"

# Prints the value of KEY in the rendered shout output.
shout() { sed -n "/\"shout\"/,/^}/s/^ *$1  *\"\(.*\)\"/\1/p" "$dir/mpd-loopback.conf"; }
port=$(shout port) mount=$(shout mount)
auth_file=$(sed -n 's/.*name="filename" value="\(.*\)".*/\1/p' "$dir/icecast-mount.xml")
card=$(sed -n 's/^ *card "\(.*\)"/\1/p' "$dir/asound-container.conf")
[[ -n $port && -n $mount && -n $auth_file && -n $card ]] || die "cannot read the files in $dir"

apt-get update -q
# The timeout is for apt's own timers, which may run right after the first boot.
apt-get -o DPkg::Lock::Timeout=300 install -yq --no-install-recommends mpd mpc icecast2 alsa-utils
systemctl daemon-reload # icecast2 only has an init script
systemctl stop mpd.socket mpd.service icecast2.service
umask 077

auth_dir=${auth_file%/*}/
if [[ ! -e $auth_dir ]]; then
    install -d -o icecast2 -g icecast -m 0750 "$auth_dir"
elif [[ $(stat -Lc %U "$auth_dir") != icecast2 ]]; then
    die "ICECAST_AUTH_FILE needs a directory of its own; $auth_dir already exists and is not Icecast's"
fi

# --- ALSA and MPD ---
install -m 0644 "$dir/asound-container.conf" /etc/asound.conf
install -o mpd -g root -m 0400 "$dir/mpd-loopback.conf" /etc/mpd-loopback.conf
cp -p /etc/mpd.conf /etc/mpd.conf.orig
cat >/etc/mpd.conf <<'EOF'
# Written by setup-container.sh; the original is /etc/mpd.conf.orig.
music_directory     "/var/lib/mpd/music"
playlist_directory  "/var/lib/mpd/playlists"
db_file             "/var/lib/mpd/tag_cache"
state_file          "/var/lib/mpd/state"
user                "mpd"
# Control (mpc) only from inside the container: there is no password.
bind_to_address     "127.0.0.1"
include             "/etc/mpd-loopback.conf"
EOF

# --- Icecast ---
admin_pw=$(secret) listener_pw=$(secret)
xml=$(<"$icecast_xml")
cp -p "$icecast_xml" "$icecast_xml.orig"
# Builtins only, so that no password shows up in the process list.
for element in source relay admin; do
    new=$(secret)
    [[ $element != admin ]] || new=$admin_pw
    [[ $xml =~ \<$element-password\>[^\<]*\</$element-password\> ]] ||
        die "no <$element-password> in $icecast_xml"
    xml=${xml/"${BASH_REMATCH[0]}"/"<$element-password>$new</$element-password>"}
done
xml=${xml/"<port>8000</port>"/"<port>$port</port>"}
xml=${xml%"</icecast>"*}$(<"$dir/icecast-mount.xml")$'\n</icecast>'
printf '%s\n' "$xml" >"$icecast_xml" # keeps owner and mode

install -o icecast2 -g icecast -m 0640 /dev/null "$auth_file"
hash=$(printf %s "$listener_pw" | md5sum)
printf 'listener:%s\n' "${hash%% *}" >"$auth_file"

cat >"$credentials" <<EOF
Listen:          http://<this container>:$port$mount
  user           listener
  password       $listener_pw
Manage accounts: http://<this container>:$port/admin/
  user           admin
  password       $admin_pw
EOF

# --- Start ---
# mpd.socket would open MPD's control port to the whole network. Enabling
# mpd.service enables it too, so it has to be masked afterwards.
systemctl enable mpd.service icecast2.service
systemctl mask --now mpd.socket
systemctl restart icecast2.service
systemctl restart mpd.service

mpc -q clear
mpc -q repeat on
mpc -q add "alsa://hw:$card,1,0"
mpc -q play

stream_is_live() {
    (exec 3<>"/dev/tcp/127.0.0.1/$port" &&
        printf 'GET /status-json.xsl HTTP/1.0\r\n\r\n' >&3 && timeout 5 cat <&3) 2>/dev/null |
        grep -F "$mount" >/dev/null
}
# MPD also streams (silence) if it cannot record: then the time does not advance.
is_recording() { mpc status | grep -E '^\[playing\].* 0:(0[2-9]|[1-5][0-9])/' >/dev/null; }
for ((i = 0; i < 30; i++)); do
    if is_recording && stream_is_live; then
        echo "MPD is streaming to Icecast. Credentials: $credentials"
        exit 0
    fi
    sleep 1
done
mpc status >&2 || true
die "MPD does not record, or does not stream to Icecast; see journalctl -u mpd and /var/log/icecast2/error.log"
