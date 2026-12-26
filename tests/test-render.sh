#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests scripts/render-config.sh. Needs no root and no sound card; checks that
# use mpd, aplay or xmllint are skipped where these are not installed.
# shellcheck disable=SC2016  # "check ... eval '...'" expands its argument later
set -uo pipefail
export LC_ALL=C

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
render=$root/scripts/render-config.sh
password=Test-Secret_0123456789
files=(asound-container.conf asoundrc icecast-mount.xml mpd-loopback.conf snd-aloop.modprobe.conf snd-aloop.modules.conf)

tmp=$(mktemp -d)
mpd_pid=
cleanup() {
    [[ -z $mpd_pid ]] || kill "$mpd_pid" 2>/dev/null
    rm -rf -- "$tmp"
}
trap cleanup EXIT

passed=0 failed=0
ok() { passed=$((passed + 1)); printf 'ok    %s\n' "$1"; }
not_ok() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1"; }
skip() { printf 'skip  %s\n' "$1"; }
check() { # NAME COMMAND...
    local name=$1
    shift
    if "$@"; then ok "$name"; else not_ok "$name"; fi
}

# Writes $tmp/env: the example with a password, minus the keys that the
# arguments (whole lines) set themselves.
make_env() {
    local line key
    install -m 0600 "$root/config/loopback.env.example" "$tmp/env"
    sed -i "s/^ICECAST_SOURCE_PASSWORD=.*/&$password/" "$tmp/env"
    for line in "$@"; do
        key=${line%%=*}
        [[ ! $key =~ ^[A-Z_]+$ ]] || sed -i "/^$key=/d" "$tmp/env"
    done
    (($# == 0)) || printf '%s\n' "$@" >>"$tmp/env"
}

run() { "$render" -e "$tmp/env" -o "$tmp/out" >"$tmp/log" 2>&1; }

accepts() { # NAME LINE...
    local name=$1
    shift
    rm -rf "$tmp/out"
    make_env "$@"
    if run; then ok "accepts $name"; else not_ok "accepts $name: $(<"$tmp/log")"; fi
}

rejects() { # NAME MESSAGE LINE...
    local name=$1 message=$2
    shift 2
    rm -rf "$tmp/out"
    make_env "$@"
    if run; then
        not_ok "rejects $name: accepted"
    elif ! grep -qF -- "$message" "$tmp/log"; then
        not_ok "rejects $name: unexpected message: $(<"$tmp/log")"
    elif [[ -e $tmp/out ]]; then
        not_ok "rejects $name: left output behind"
    else
        ok "rejects $name"
    fi
}

# First four bytes of the body MPD's test stream sends.
fetch_ogg_magic() {
    local line
    exec 3<>"/dev/tcp/127.0.0.1/$port" || return
    printf 'GET / HTTP/1.0\r\n\r\n' >&3
    while IFS= read -r -t 5 line <&3 && [[ $line != $'\r' ]]; do :; done
    timeout 5 head -c 4 <&3
}

echo '# Happy path'
accepts 'the example with a password'
check 'writes exactly the expected files' \
    test "$(ls -A "$tmp/out")" = "$(printf '%s\n' "${files[@]}")"
check 'leaves no placeholders' eval '! grep -rq "@[A-Z_]*@" "$tmp/out"'
check 'never prints the password' eval '! grep -qF "$password" "$tmp/log"'
check 'same password for MPD and Icecast' eval \
    'grep -qF "\"$password\"" "$tmp/out/mpd-loopback.conf" && grep -qF ">$password<" "$tmp/out/icecast-mount.xml"'
check 'no warning about a private env file' eval '! grep -q warning "$tmp/log"'

printf 'ICECAST_SOURCE_PASSWORD=%s' "$password" >"$tmp/env"
check 'uses defaults for missing settings, no final newline needed' run
check 'default test stream is local only' \
    grep -q 'bind_to_address "127.0.0.1"' "$tmp/out/mpd-loopback.conf"

accepts 'other valid settings' OUTPUT_CARD=Headphones LOOPBACK_CARD=Loop2 ICECAST_HOST=radio.example.org \
    ICECAST_PORT=65535 ICECAST_MOUNT=/live/a.ogg HTTPD_BIND=::1 "STREAM_NAME='My + Stream'" \
    STREAM_BITRATE=320 STREAM_FORMAT=48000:16:2
check 'renders the loopback card everywhere' eval \
    'grep -q "hw:Loop2,0,0" "$tmp/out/asoundrc" && grep -q "id=Loop2$" "$tmp/out/snd-aloop.modprobe.conf"'
accepts 'every allowed password character' 'ICECAST_SOURCE_PASSWORD=Aa0._~+/=-Aa0._~+/=-'
accepts 'equal ports on different machines' ICECAST_HOST=radio.example.org HTTPD_PORT=8000

echo '# Rejected settings'
rejects 'an empty password' 'is not set' ICECAST_SOURCE_PASSWORD=
rejects 'the password hackme' 'well-known' ICECAST_SOURCE_PASSWORD=hackme
rejects 'a short password' 'expected 12-128' ICECAST_SOURCE_PASSWORD=short
rejects 'an unknown setting' 'unknown setting FOO' FOO=bar
rejects 'a setting given twice' 'set twice' HTTPD_PORT=8001 HTTPD_PORT=8002
rejects 'a line without =' 'expected KEY=value' 'just some words'
rejects 'export syntax' 'expected KEY=value' 'export HTTPD_PORT=8002'
rejects 'CRLF line endings' 'carriage return' $'HTTPD_PORT=8002\r'
for v in '' 0 65536 99999999999999999999 08 80a -1 '8001 # x' '1+1' 'a[$(id)]'; do
    rejects "port '$v'" 'HTTPD_PORT is invalid' "HTTPD_PORT=$v"
done
for v in '' 0 'A B' 'a,b' ABCDEFGHIJKLMNOP; do
    rejects "output card '$v'" 'OUTPUT_CARD is invalid' "OUTPUT_CARD=$v"
done
rejects 'a loopback card the kernel would rename' 'LOOPBACK_CARD is invalid' LOOPBACK_CARD=Loop_2
rejects 'the loopback as output card' 'different cards' OUTPUT_CARD=Loopback
for v in '' mpd.ogg / // /a//b /a/ /../x /a/.. '/a b' '/a?b' /admin/x; do
    rejects "mount '$v'" 'ICECAST_MOUNT is invalid' "ICECAST_MOUNT=$v"
done
for v in users /etc/../shadow '/etc/a b'; do
    rejects "auth file '$v'" 'ICECAST_AUTH_FILE is invalid' "ICECAST_AUTH_FILE=$v"
done
for v in '' -x a..b 'a b' 'http://x' 'a/b'; do
    rejects "host '$v'" 'ICECAST_HOST is invalid' "ICECAST_HOST=$v"
done
for v in '' localhost 1.2.3 1.2.3.256 '*'; do
    rejects "bind address '$v'" 'HTTPD_BIND is invalid' "HTTPD_BIND=$v"
done
for v in '' 31 321 abc 12.8; do
    rejects "bitrate '$v'" 'STREAM_BITRATE is invalid' "STREAM_BITRATE=$v"
done
rejects 'a bitrate too high for mono' 'at most 240' STREAM_BITRATE=256
rejects 'a bitrate too low for stereo' 'at least 64' STREAM_BITRATE=48 STREAM_FORMAT=44100:16:2
for v in '' 44100 44100:16 44100:16:3 44100:12:2 22050:16:1 '*:*:*'; do
    rejects "format '$v'" 'STREAM_FORMAT is invalid' "STREAM_FORMAT=$v"
done
for host in localhost LOCALHOST 127.0.0.1 ::1 "$HOSTNAME"; do
    rejects "equal ports with Icecast on $host" 'must differ' "ICECAST_HOST=$host" HTTPD_PORT=8000
done
rejects 'equal ports on the same address' 'must differ' ICECAST_HOST=192.0.2.1 HTTPD_BIND=192.0.2.1 HTTPD_PORT=8000

echo '# Injection'
for key in OUTPUT_CARD LOOPBACK_CARD ICECAST_HOST ICECAST_PORT ICECAST_MOUNT ICECAST_SOURCE_PASSWORD \
    ICECAST_AUTH_FILE HTTPD_BIND HTTPD_PORT STREAM_NAME STREAM_BITRATE STREAM_FORMAT; do
    good=$(sed -n "s/^$key=//p" "$root/config/loopback.env.example" | tr -d '"')
    [[ -n $good ]] || good=$password
    survivors=
    for bad in '"' "'" "\\" '@' '@HTTPD_PORT@' '&' '<' '>' '{' '}' ';' '#' '$' '`' $'\t' $'\e' $'\x7f' $'\xc3\xa4' '$(id)'; do
        rm -rf "$tmp/out"
        make_env "$key=$good${bad}x"
        if run || ! grep -q "$key is invalid" "$tmp/log" || [[ -e $tmp/out ]]; then
            survivors+=" $(printf %q "$bad")"
        fi
        ! grep -qF -- "$password" "$tmp/log" || survivors+=' (password printed)'
    done
    check "$key takes no special characters$survivors" test -z "$survivors"
done
make_env "STREAM_NAME=\$(touch $tmp/pwned)" "ICECAST_HOST=\`touch $tmp/pwned\`" "HTTPD_PORT=a[\$(touch $tmp/pwned)]"
printf 'touch %s\n' "$tmp/pwned" >>"$tmp/env"
run
check 'the env file is never executed' test ! -e "$tmp/pwned"
make_env
sed -i "s/^ICECAST_SOURCE_PASSWORD=/&\"/" "$tmp/env"
printf '%s\n' "$password" >>"$tmp/env"
run
check 'errors do not reveal a misplaced password' eval '! grep -qF "$password" "$tmp/log"'

echo '# Files and permissions'
make_env
rm -rf "$tmp/out"
(umask 000 && run)
check 'output directory is 0700' test "$(stat -c %a "$tmp/out")" = 700
check 'all files are 0600' test "$(stat -c %a "$tmp"/out/* | sort -u)" = 600
before=$(cat "$tmp"/out/*)
make_env STREAM_NAME=changed STREAM_BITRATE=nope
run
check 'a failed render keeps the previous output' test "$before" = "$(cat "$tmp"/out/*)"
make_env STREAM_NAME=changed
chmod 644 "$tmp"/out/*
run
check 'rendering again replaces the files' grep -q '"changed"' "$tmp/out/mpd-loopback.conf"
check 'and makes them private again' test "$(stat -c %a "$tmp"/out/* | sort -u)" = 600
echo untouched >"$tmp/victim"
ln -sf "$tmp/victim" "$tmp/out/asoundrc"
run
check 'does not write through a symlink' test "$(<"$tmp/victim")" = untouched
rm -rf "$tmp/out"
mkdir -m 0755 "$tmp/out"
check 'refuses an output directory open to others' eval '! run && [[ -z $(ls -A "$tmp/out") ]]'
check 'and does not change its mode' test "$(stat -c %a "$tmp/out")" = 755
rm -rf "$tmp/out"
chmod 640 "$tmp/env"
check 'warns about a readable env file' eval 'run && grep -q "warning.*others can read" "$tmp/log"'
rm -rf "$tmp/out" "$tmp/env"
check 'explains a missing env file' eval '! run && grep -q "create it with" "$tmp/log"'

# A copy of the repository, to test the defaults and a broken template.
mkdir "$tmp/repo"
cp -r "$root/scripts" "$root/config" "$tmp/repo"
make_env
install -m 0600 "$tmp/env" "$tmp/repo/config/loopback.env"
check 'default paths are relative to the repository' eval \
    '(cd / && "$tmp/repo/scripts/render-config.sh" >/dev/null) && [[ -f $tmp/repo/build/asoundrc ]]'
rm -rf "$tmp/repo/build"
echo 'x @TYPO@' >>"$tmp/repo/config/templates/snd-aloop.modules.conf.in"
check 'fails on an unknown placeholder without output' eval \
    '! "$tmp/repo/scripts/render-config.sh" >"$tmp/log" 2>&1 && grep -q "@TYPO@" "$tmp/log" && [[ ! -e $tmp/repo/build ]]'

echo '# Acceptance by the real programs'
# Ports below the ephemeral range, picked at random to avoid running servers.
port=$((20000 + RANDOM % 10000))
make_env "HTTPD_PORT=$port" "ICECAST_PORT=$((port + 1))"
rm -rf "$tmp/out"
run

if command -v xmllint >/dev/null; then
    check 'xmllint: mount is well-formed' xmllint --noout "$tmp/out/icecast-mount.xml"
    check 'xmllint: mount has the expected content' test "$(xmllint --xpath \
        'concat(/mount/mount-name, " ", /mount/username, " ", /mount/password, " ", //option[@name="filename"]/@value)' \
        "$tmp/out/icecast-mount.xml")" = "/mpd.ogg source $password /var/lib/icecast2/listeners.htpasswd"
else
    skip 'xmllint not installed'
fi

if command -v aplay >/dev/null; then
    mkdir "$tmp/home"
    cp "$tmp/out/asoundrc" "$tmp/home/.asoundrc"
    # aplay exits 0 even if the file has syntax errors, so look at its output.
    HOME=$tmp/home aplay -L >"$tmp/pcms" 2>"$tmp/log"
    check 'aplay: asoundrc parses' test ! -s "$tmp/log"
    for pcm in multi default output loopin loopout; do
        check "aplay: knows pcm $pcm" grep -qx "$pcm" "$tmp/pcms"
    done
else
    skip 'aplay not installed'
fi

if command -v mpd >/dev/null; then
    # Included the way the README describes it. Only a local socket for control.
    cat >"$tmp/mpd.conf" <<EOF
db_file "$tmp/mpd.db"
bind_to_address "$tmp/mpd.sock"
include "$tmp/out/mpd-loopback.conf"
EOF
    HOME=$tmp mpd --no-daemon --stderr "$tmp/mpd.conf" >"$tmp/log" 2>&1 &
    mpd_pid=$!
    for ((i = 0; i < 50; i++)); do
        if [[ -S $tmp/mpd.sock ]] || ! kill -0 "$mpd_pid" 2>/dev/null; then break; fi
        sleep 0.1
    done
    if [[ -S $tmp/mpd.sock ]] && kill -0 "$mpd_pid" 2>/dev/null; then
        ok 'mpd: starts with the included file'
        if command -v mpc >/dev/null; then
            check 'mpd: has both outputs enabled' \
                test "$(mpc -h "$tmp/mpd.sock" outputs | grep -c 'ALSA loopback.*is enabled')" = 2
            # MPD opens the outputs on playback: play 60 s of silence as WAV.
            {
                printf 'RIFF\x24\xc1\x50\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00'
                printf '\x44\xac\x00\x00\x88\x58\x01\x00\x02\x00\x10\x00data\x00\xc1\x50\x00'
                head -c 5292288 /dev/zero
            } >"$tmp/silence.wav"
            mpc -q -h "$tmp/mpd.sock" add "file://$tmp/silence.wav"
            mpc -q -h "$tmp/mpd.sock" play
            magic=
            for ((i = 0; i < 50; i++)); do
                magic=$(fetch_ogg_magic 2>/dev/null) && break
                sleep 0.1
            done
            check 'mpd: test stream delivers Ogg on the configured port' test "$magic" = OggS
        else
            skip 'mpc not installed'
        fi
    else
        not_ok "mpd: starts with the included file: $(<"$tmp/log")"
    fi
    kill "$mpd_pid" 2>/dev/null
    wait "$mpd_pid" 2>/dev/null
    mpd_pid=
else
    skip 'mpd not installed'
fi

printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
