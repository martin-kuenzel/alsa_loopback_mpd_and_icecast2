#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Streams a test tone from a real MPD to a real Icecast, using the rendered
# configuration, and listens to the result. Needs no sound card and no root and
# touches neither installed configuration nor running services.
# shellcheck disable=SC2016  # "wait_for ... eval '...'" expands its argument later
set -uo pipefail
export LC_ALL=C
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
mount=/smoke/test.ogg
passed=0 failed=0
icecast_pid='' mpd_pid='' tmp='' secrets=()

# --- Helpers ----------------------------------------------------------------

show_logs() {
    local file text secret
    for file in "$tmp"/*.log "$tmp"/icecast/*.log; do
        [[ -s $file ]] || continue
        text=$(tail -n 40 -- "$file")
        for secret in "${secrets[@]}"; do text=${text//"$secret"/***}; done
        printf '\n--- %s\n%s\n' "${file#"$tmp"/}" "$text"
    done >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    [[ -z $tmp ]] || show_logs
    exit 1
}

check() { # NAME COMMAND...
    local name=$1
    shift
    if "$@"; then
        passed=$((passed + 1)); printf 'ok    %s\n' "$name"
    else
        failed=$((failed + 1)); printf 'FAIL  %s\n' "$name"
    fi
}

alive() { kill -0 "$1" 2>/dev/null; }

stop() { # PID
    local i
    [[ -n $1 ]] || return 0
    kill "$1" 2>/dev/null
    for ((i = 0; i < 50; i++)); do
        alive "$1" || break
        sleep 0.1
    done
    kill -KILL "$1" 2>/dev/null
    wait "$1" 2>/dev/null
}

cleanup() {
    stop "$mpd_pid"
    stop "$icecast_pid"
    [[ -z $tmp ]] || rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Polls for up to about 10 s; gives up at once if one of our daemons died.
wait_for() { # WHAT COMMAND...
    local what=$1 end=$((SECONDS + 10))
    shift
    until "$@"; do
        [[ -z $icecast_pid ]] || alive "$icecast_pid" || die "icecast2 exited while waiting for $what"
        [[ -z $mpd_pid ]] || alive "$mpd_pid" || die "mpd exited while waiting for $what"
        ((SECONDS < end)) || die "timed out waiting for $what"
        sleep 0.1
    done
}

secret() { od -An -N 16 -t x1 /dev/urandom | tr -d ' \n'; }

listening() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# Below the range the kernel hands out to outgoing connections.
free_port() { # sets $port
    local i
    for ((i = 0; i < 100; i++)); do
        port=$((20000 + RANDOM % 12000))
        [[ " $used " == *" $port "* ]] || listening "$port" && continue
        used+=" $port"
        return
    done
    die "found no free port"
}

# URL and credentials go through stdin to keep them out of the process list.
request() { # USER:PASSWORD|"" URL [CURL-OPTION...]
    local login=$1 url=$2
    shift 2
    printf '%s = "%s"\n' url "$url" ${login:+user "$login"} |
        curl -q --noproxy '*' -s -K - "$@"
}

# A listener who is let in gets an endless stream, so this always has a limit.
status() { # LOGIN URL [CURL-OPTION...]
    request "$1" "$2" -m 3 -o /dev/null -w '%{http_code}' "${@:3}"
}

# An empty source connection: Icecast answers before it expects any audio.
source_status() { # LOGIN MOUNT
    status "$1" "$icecast$2" -X PUT -H 'Content-Type: application/ogg' -H 'Expect:' -d ''
}

# Decodes 2 s of a stream: must be Vorbis, complete and clearly
# audible (the tone has -21 dB; digital silence would be -91 dB).
plays_tone() { # LOGIN URL
    local samples volume
    ffmpeg -nostdin -hide_banner -nostats -xerror -i - -t 2 -af volumedetect -f null - \
        < <(request "$1" "$2" -m 15) >"$tmp/ffmpeg.log" 2>&1 || return
    grep -q 'Audio: vorbis' "$tmp/ffmpeg.log" || return
    # The filter also reports 0 samples once while ffmpeg starts up.
    samples=$(sed -n 's/.*n_samples: \([0-9]*\).*/\1/p' "$tmp/ffmpeg.log" | tail -n 1)
    volume=$(sed -n 's/.*mean_volume: -\([0-9]*\).*/\1/p' "$tmp/ffmpeg.log")
    [[ -n $samples && -n $volume ]] && ((samples >= 44100 && volume < 30))
}

# --- Setup ------------------------------------------------------------------

missing=()
for tool in curl ffmpeg icecast2 mpc mpd setpriv; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
((${#missing[@]} == 0)) || die "required but not installed: ${missing[*]}"

tmp=$(mktemp -d) || die "cannot create a temporary directory"
mkdir "$tmp/icecast" "$tmp/mpd"

# Icecast refuses to run as root.
run_as=()
if ((EUID == 0)); then
    uid=$(id -u nobody) gid=$(id -g nobody) || die "there is no user nobody"
    run_as=(setpriv "--reuid=$uid" "--regid=$gid" --clear-groups)
fi

used='' port=''
free_port; icecast_port=$port
free_port; httpd_port=$port
icecast=http://127.0.0.1:$icecast_port
mount_pw=$(secret) global_pw=$(secret) admin_pw=$(secret) listener_pw=$(secret)
secrets=("$mount_pw" "$global_pw" "$admin_pw" "$listener_pw")

cat >"$tmp/env" <<EOF
ICECAST_HOST=127.0.0.1
ICECAST_PORT=$icecast_port
ICECAST_MOUNT=$mount
ICECAST_SOURCE_PASSWORD=$mount_pw
ICECAST_AUTH_FILE=$tmp/icecast/listeners.htpasswd
HTTPD_BIND=127.0.0.1
HTTPD_PORT=$httpd_port
EOF
"$root/scripts/render-config.sh" -e "$tmp/env" -o "$tmp/out" >"$tmp/render.log" 2>&1 ||
    die "render-config.sh failed"

cat >"$tmp/icecast/icecast.xml" <<EOF
<icecast>
    <hostname>localhost</hostname>
    <authentication>
        <source-password>$global_pw</source-password>
        <admin-user>admin</admin-user>
        <admin-password>$admin_pw</admin-password>
    </authentication>
    <listen-socket>
        <port>$icecast_port</port>
        <bind-address>127.0.0.1</bind-address>
    </listen-socket>
$(<"$tmp/out/icecast-mount.xml")
    <paths>
        <logdir>$tmp/icecast</logdir>
        <webroot>/usr/share/icecast2/web</webroot>
        <adminroot>/usr/share/icecast2/admin</adminroot>
    </paths>
    <logging>
        <accesslog>access.log</accesslog>
        <errorlog>error.log</errorlog>
        <loglevel>3</loglevel>
    </logging>
</icecast>
EOF
cat >"$tmp/mpd/mpd.conf" <<EOF
bind_to_address "$tmp/mpd/socket"
zeroconf_enabled "no"
include "$tmp/out/mpd-loopback.conf"
EOF
ffmpeg -nostdin -v error -f lavfi -i sine=frequency=440:sample_rate=44100:duration=30 \
    "$tmp/mpd/tone.wav" >"$tmp/tone.log" 2>&1 || die "cannot generate the test tone"

if ((EUID == 0)); then
    chown -R "$uid:$gid" "$tmp"
    "${run_as[@]}" test -r "$tmp/mpd/mpd.conf" ||
        die "user nobody cannot reach $tmp; set TMPDIR to a directory open to all users"
fi

"${run_as[@]}" icecast2 -c "$tmp/icecast/icecast.xml" >"$tmp/icecast.log" 2>&1 &
icecast_pid=$!
wait_for 'Icecast to listen' listening "$icecast_port"

HOME=$tmp/mpd "${run_as[@]}" mpd --no-daemon --stderr "$tmp/mpd/mpd.conf" >"$tmp/mpd.log" 2>&1 &
mpd_pid=$!
# MPD only plays local files for clients running as the same user.
control() { "${run_as[@]}" mpc -q -h "$tmp/mpd/socket" "$@"; }
wait_for 'MPD to accept commands' eval 'control status >/dev/null 2>&1'
{ control repeat on && control add "file://$tmp/mpd/tone.wav" && control play; } >>"$tmp/mpc.log" 2>&1 ||
    die "MPD does not play the test tone"

# --- Tests ------------------------------------------------------------------

mount_is_live() {
    request "admin:$admin_pw" "$icecast/admin/listmounts" -m 3 | grep -qF "mount=\"$mount\""
}
wait_for 'MPD to connect to Icecast' mount_is_live

check 'Icecast: anonymous listener is refused' test "$(status '' "$icecast$mount")" = 401
check 'Icecast: unknown account is refused' test "$(status "smoke:$listener_pw" "$icecast$mount")" = 401
check 'Icecast: admin interface creates an account' test 200 = "$(status "admin:$admin_pw" \
    "$icecast/admin/manageauth?mount=$mount&action=add&username=smoke&password=$listener_pw")"
check 'Icecast: account is in the configured file' grep -q '^smoke:' "$tmp/icecast/listeners.htpasswd"
check 'Icecast: wrong password is refused' test "$(status "smoke:$global_pw" "$icecast$mount")" = 401
check 'Icecast: account hears the tone' plays_tone "smoke:$listener_pw" "$icecast$mount"

# The mount is in use by MPD, so 403 means the password itself was accepted.
check 'Icecast: global source password is refused on the mount' \
    test "$(source_status "source:$global_pw" "$mount")" = 401
check 'Icecast: mount password is accepted on the mount' \
    test "$(source_status "source:$mount_pw" "$mount")" = 403

wait_for 'the test stream' listening "$httpd_port"
check 'MPD: test stream plays the tone' plays_tone '' "http://127.0.0.1:$httpd_port/"

printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0)) || { show_logs; exit 1; }
