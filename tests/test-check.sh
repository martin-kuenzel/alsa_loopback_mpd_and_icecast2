#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests scripts/check-setup.sh against fixture roots. Exit status: 0 if all pass.
set -u
umask 022
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
chmod 755 "$tmp" # an unprivileged user must get in, see "unreadable" below
cp "$here/../scripts/check-setup.sh" "$tmp/check-setup.sh"
chmod 755 "$tmp/check-setup.sh"
failures=0
secret=S3cret-value

# systemctl stub: units listed in $STUB_ACTIVE are active, mpd.socket is enabled
# if $STUB_LISTEN is set and listens there.
mkdir "$tmp/stub"
cat >"$tmp/stub/systemctl" <<'STUB'
#!/bin/sh
case $1 in
    is-enabled) [ -n "$STUB_LISTEN" ]; exit ;;
    show) printf 'Listen=/run/mpd/socket (Stream)\nListen=%s (Stream)\n' "${STUB_LISTEN:-[::]:6600}"; exit ;;
esac
case " $STUB_ACTIVE " in *" $3 "*) exit 0 ;; esac
exit 3
STUB
chmod 755 "$tmp/stub/systemctl"
export PATH="$tmp/stub:$PATH" STUB_ACTIVE="mpd.service icecast2.service" STUB_LISTEN=

mpd_output() { # TYPE [EXTRA LINES]
    printf 'audio_output {\n    type "%s" # comment\n    name "%s"\n%s\n}\n' "$1" "$1" "${2:-}"
}

icecast_xml() { # PASSWORD PORT
    cat <<XML
<icecast>
  <!-- <source-password>hackme</source-password> -->
  <authentication><source-password>$1</source-password></authentication>
  <listen-socket>
    <port>$2</port>
  </listen-socket>
  <!--
  <listen-socket><port>8001</port></listen-socket>
  -->
  <relay><server>example.org</server><port>8001</port></relay>
</icecast>
XML
}

new_root() { # a healthy setup in $r
    local cmd
    r=$(mktemp -d "$tmp/root.XXXXXX")
    chmod 755 "$r"
    mkdir -p "$r"/{proc/asound,run/systemd/system,usr/bin,etc/modules-load.d,etc/icecast2}
    for cmd in mpd mpc icecast2 aplay modprobe; do
        printf '#!/bin/sh\n' >"$r/usr/bin/$cmd"
        chmod 755 "$r/usr/bin/$cmd"
    done
    printf ' 0 [ALSA           ]: bcm2835 - bcm2835 ALSA\n 1 [Loopback       ]: Loopback - Loopback\n' \
        >"$r/proc/asound/cards"
    echo snd-aloop >"$r/etc/modules-load.d/snd-aloop.conf"
    icecast_xml "$secret" 8000 >"$r/etc/icecast2/icecast.xml"
    {
        printf '#audio_output {\n#type "alsa"\n#}\n'
        mpd_output alsa 'enabled "no"'
        mpd_output shout "password \"$secret\""
        mpd_output httpd $'port "8001"\nbind_to_address "127.0.0.1"'
    } >"$r/etc/mpd.conf"
    chmod 640 "$r/etc/mpd.conf" "$r/etc/icecast2/icecast.xml"
}

# check NAME EXPECTED_EXIT PATTERN...   A pattern starting with "!" must not match.
check() {
    local name=$1 want=$2 out got pattern bad=''
    shift 2
    out=$(CHECK_ROOT=$r "${as_user[@]}" bash "$tmp/check-setup.sh" 2>&1)
    got=$?
    [ "$got" = "$want" ] || bad="exit status $got, expected $want"
    for pattern in "$@" "!$secret" '!line [0-9]+:' '!awk:'; do
        if [ "${pattern#!}" != "$pattern" ]; then
            ! grep -Eq -- "${pattern#!}" <<<"$out" || bad+="; unexpected: ${pattern#!}"
        else
            grep -Eq -- "$pattern" <<<"$out" || bad+="; missing: $pattern"
        fi
    done
    if [ -z "$bad" ]; then
        echo "ok    $name"
    else
        printf 'FAIL  %s: %s\n%s\n' "$name" "$bad" "$out"
        failures=$((failures + 1))
    fi
}
as_user=()

new_root
before=$(cd "$r" && find . -type f -exec cksum {} + | sort)
check "healthy setup" 0 '!^(WARN|FAIL|SKIP)' '^OK .*no enabled "alsa"' '^OK .*different ports' \
    '^OK .*only listens on this machine' '^OK .*default password' '^OK .*mpd.conf contains a password and is not' \
    '^OK .*mpd.socket' '^OK .*icecast.xml contains a password and is not' '^OK .*at boot' '^OK .*icecast2.service'
[ "$before" = "$(cd "$r" && find . -type f -exec cksum {} + | sort)" ] ||
    { echo "FAIL  files were modified"; failures=$((failures + 1)); }

rm "$r/usr/bin/mpc"
check "missing command" 1 '^FAIL .*command mpc not found'

new_root; sed -i /Loopback/d "$r/proc/asound/cards"
check "no Loopback card" 1 '^FAIL .*no Loopback card'

new_root; echo '# snd-aloop' >"$r/etc/modules-load.d/snd-aloop.conf"
check "module only in a comment" 0 '^WARN .*not loaded at boot'
echo snd_aloop >"$r/etc/modules"
check "module in /etc/modules" 0 '^OK .*at boot .*/etc/modules'

new_root; echo lxc >"$r/run/systemd/container"
rm "$r/usr/bin/modprobe" "$r/etc/modules-load.d/snd-aloop.conf"
check "container" 0 '^SKIP .*modprobe' '^SKIP .*at boot' '^OK .*Loopback' '!^(WARN|FAIL)'
sed -i /Loopback/d "$r/proc/asound/cards"
check "container without Loopback card" 1 '^FAIL .*no Loopback card' '-> on the container.s host'

new_root
STUB_ACTIVE=mpd.service check "icecast2 inactive" 1 '^OK .*mpd.service' '^FAIL .*icecast2.service'
for address in '[::]:6600' 0.0.0.0:6600 192.168.1.42:6600; do
    STUB_LISTEN=$address check "mpd.socket on $address" 0 '^WARN .*mpd.socket opens'
done
for address in 127.0.0.1:6600 '[::1]:6600'; do
    STUB_LISTEN=$address check "mpd.socket on $address" 0 '^OK .*mpd.socket' '!^WARN'
done
rm -r "$r/run"
check "no systemd" 0 '^SKIP .*systemd'

new_root; mpd_output alsa >>"$r/etc/mpd.conf"
check "alsa output enabled" 1 '^FAIL .*"alsa"' '!^OK .*"alsa"'

new_root; echo 'music_directory "/music"' >"$r/etc/mpd.conf"
check "no audio_output" 1 '^FAIL .*no audio_output'

new_root; mpd_output httpd 'port "8000"' >"$r/etc/mpd.conf"
check "port conflict, no bind address" 1 '^FAIL .*both use port 8000' '^WARN .*all interfaces' '!different ports'
mpd_output httpd '#port "8001"' >"$r/etc/mpd.conf"
check "port conflict by default port" 1 '^FAIL .*both use port 8000'
mpd_output httpd $'port "8000"\nenabled "No"' >"$r/etc/mpd.conf"
check "disabled httpd is ignored" 0 '!^(WARN|FAIL)'
for address in 0.0.0.0 any ::; do
    mpd_output httpd "port \"8001\"
        bind_to_address \"$address\"" >"$r/etc/mpd.conf"
    check "httpd bound to $address" 0 '^WARN .*all interfaces'
done

new_root; mpd_output httpd $'port "8001"\nbind_to_address "192.168.1.42"' >"$r/etc/mpd.conf"
check "httpd bound to a LAN address" 0 '^WARN .*reachable at 192.168.1.42'

new_root; icecast_xml hackme 8000 >"$r/etc/icecast2/icecast.xml"
check "default Icecast password" 1 '^FAIL .*default password for: source-password' '!hackme'
echo '<html/>' >"$r/etc/icecast2/icecast.xml"
check "not an Icecast configuration" 1 '^FAIL .*no <icecast>' '^SKIP .*port conflict'
rm "$r/etc/icecast2/icecast.xml"
check "no icecast.xml" 0 '^SKIP .*icecast.xml not found' '^SKIP .*port conflict' '!different ports'

new_root; chmod 644 "$r/etc/mpd.conf" "$r/etc/icecast2/icecast.xml"
check "world-readable passwords" 0 '^WARN .*mpd.conf .*world' '^WARN .*icecast.xml .*world'

# Includes: absolute, relative to the including file, glob, nested, cyclic.
new_root; mkdir "$r/etc/mpd.d"
printf 'include "/etc/mpd.d/a.conf"\ninclude_optional "none.conf"\n' >"$r/etc/mpd.conf"
printf 'include "b*.conf"\n' >"$r/etc/mpd.d/a.conf"
{ mpd_output shout "password \"$secret\""; mpd_output alsa; echo 'include "a.conf"'; } >"$r/etc/mpd.d/b1.conf"
check "included files" 1 '^FAIL .*b1.conf has an enabled "alsa"' '^WARN .*b1.conf .*world' '!none.conf'
rm "$r/etc/mpd.d/b1.conf"
check "glob without matches" 1 '^FAIL .*no audio_output' '!not found'
rm "$r/etc/mpd.d/a.conf"
check "missing include" 1 '^FAIL .*mpd.d/a.conf not found' '^SKIP .*partly'

# Root can read everything, so these cases need another user.
if [ "$(id -u)" != 0 ]; then
    unprivileged=()
elif command -v runuser >/dev/null && runuser -u nobody -- test -x "$tmp/check-setup.sh"; then
    unprivileged=(runuser -u nobody --)
else
    echo "skip  unreadable files (running as root and cannot switch to nobody)"
    exit $((failures > 0))
fi
as_user=("${unprivileged[@]}")
new_root
echo '# nothing' >"$r/etc/modules-load.d/snd-aloop.conf"
chmod 000 "$r/etc/mpd.conf" "$r/etc/icecast2/icecast.xml" "$r/etc/modules-load.d/snd-aloop.conf"
check "unreadable files" 0 '^SKIP .*mpd.conf' '^SKIP .*icecast.xml' '^SKIP .*at boot' 'run with sudo' \
    '!^(OK|WARN|FAIL).*(at boot|"alsa"|audio_output|default password|port|contains a password)'
new_root; chmod 000 "$r/etc/icecast2"; chmod 644 "$r/etc/mpd.conf"
check "unreadable directory" 0 '^SKIP  cannot read .*icecast.xml' '^SKIP .*port conflict'
chmod 755 "$r/etc/icecast2"
new_root; mkdir "$r/etc/mpd.d"
{ mpd_output null; echo 'include_optional "mpd.d/*.conf"'; } >"$r/etc/mpd.conf"
chmod 644 "$r/etc/mpd.conf" "$r/etc/icecast2/icecast.xml"; chmod 311 "$r/etc/mpd.d"
check "unreadable include directory" 0 '^SKIP .*mpd.d' '^SKIP .*partly' '!no enabled "alsa"'
chmod 755 "$r/etc/mpd.d"

exit $((failures > 0))
