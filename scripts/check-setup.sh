#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Read-only diagnostics for the ALSA loopback -> MPD -> Icecast2 setup.
# Changes nothing, never prints passwords. Exit status: 1 if any check FAILs, else 0.
# Usage: [sudo] scripts/check-setup.sh
# CHECK_ROOT=/some/dir prefixes every path that is inspected (used by the tests).
set -u

root=${CHECK_ROOT:-}
mpd_conf=/etc/mpd.conf
icecast_xml=/etc/icecast2/icecast.xml
in_container=''
[ ! -e "$root/run/systemd/container" ] || in_container=1
failed=0

# result STATUS MESSAGE [HINT]
result() {
    printf '%-4s  %s\n' "$1" "$2"
    [ -z "${3:-}" ] || printf '      -> %s\n' "$3"
    [ "$1" != FAIL ] || failed=1
}

# file_state PATH: readable | unreadable | missing
file_state() {
    local dir=${1%/*}
    if [ -f "$1" ] && [ -r "$1" ]; then echo readable
    elif [ -e "$1" ]; then echo unreadable
    else
        # A file (or glob match) below a directory we may not access only looks missing.
        while [ -n "$dir" ] && [ ! -e "$dir" ]; do dir=${dir%/*}; done
        if [ -r "${dir:-/}" ] && [ -x "${dir:-/}" ]; then echo missing; else echo unreadable; fi
    fi
}

# Prints, separated by "|":  output|TYPE|ENABLED|PORT|BIND  include|KEYWORD|PATH  password
# (only the fact that a password is set, not its value).
parse_mpd() {
    awk '
        { sub(/\r$/, ""); sub(/^[ \t]+/, "") }
        /^(#|$)/ { next }
        /^}/ {
            if (block == "audio_output")
                print "output|" v["type"] "|" v["enabled"] "|" v["port"] "|" v["bind_to_address"]
            block = ""; next
        }
        /^[A-Za-z_]+[ \t]*[{]/ {
            block = $0; sub(/[ \t]*[{].*/, "", block)
            split("", v); next
        }
        {
            key = $1; val = substr($0, length(key) + 1); sub(/^[ \t]+/, "", val)
            if (val ~ /^"/) { val = substr(val, 2); sub(/".*/, "", val) }
            else sub(/[ \t#].*/, "", val)
            if (key ~ /password$/ && val != "") print "password"
            else if (block != "") v[key] = val
            else if (key ~ /^include(_optional)?$/) print "include|" key "|" val
        }' "$1"
}

# Prints, separated by "|":  root  port|NUMBER  password  default|ELEMENT
parse_icecast() {
    awk '
        { text = text " " $0 }
        END {
            while (start = index(text, "<!--")) {
                clean = clean substr(text, 1, start - 1)
                text = substr(text, start + 4)
                end = index(text, "-->")
                text = end ? substr(text, end + 3) : ""
            }
            n = split(clean text, part, "<")
            for (i = 2; i <= n; i++) {
                if (part[i] ~ /^[?!]/) continue
                if (part[i] ~ /^\//) { if (depth) depth--; continue }
                close_at = index(part[i], ">")
                tag = substr(part[i], 1, close_at - 1); val = substr(part[i], close_at + 1)
                name = tag; sub(/[ \t\r\/].*/, "", name)
                if (name == "icecast") print "root"
                if (name == "port" && (parent[depth] == "listen-socket" || parent[depth] == "icecast")) {
                    gsub(/[ \t\r]/, "", val); print "port|" val
                }
                if (name ~ /password$/ && val != "") print "password"
                if (name ~ /password$/ && val == "hackme") print "default|" name
                if (tag !~ /\/$/) parent[++depth] = name
            }
        }' "$1"
}

# check_mode FILE: FILE holds a password, so other users must not read it.
check_mode() {
    case $(stat -L -c %a "$1") in
        *[4567]) result WARN "$1 contains a password and is world-readable" \
            "sudo chmod o= $1 (mpd or icecast2 must still be able to read it)" ;;
        *) result OK "$1 contains a password and is not world-readable" ;;
    esac
}

check_commands() {
    local cmd search="$PATH:/usr/sbin:/sbin"
    [ -z "$root" ] || search="$root/usr/bin:$root/usr/sbin"
    for cmd in mpd:mpd mpc:mpc icecast2:icecast2 aplay:alsa-utils modprobe:kmod; do
        if [ "$cmd" = modprobe:kmod ] && [ -n "$in_container" ]; then
            result SKIP "command modprobe: only needed on the container's host"
            continue
        fi
        if (PATH=$search; command -v "${cmd%:*}" >/dev/null); then
            result OK "command ${cmd%:*} found"
        else
            result FAIL "command ${cmd%:*} not found" "sudo apt install ${cmd#*:}"
        fi
    done
}

check_loopback() {
    local file found='' unreadable=''
    # The driver name is matched, as the card id in [] can be changed.
    if grep -qs '\]: Loopback - ' "$root/proc/asound/cards"; then
        result OK "Loopback sound card present"
    elif [ -n "$in_container" ]; then
        result FAIL "no Loopback card in $root/proc/asound/cards" \
            "on the container's host: sudo modprobe snd-aloop, and pass its /dev/snd devices to this container"
    else
        result FAIL "no Loopback card in $root/proc/asound/cards" "sudo modprobe snd-aloop"
    fi

    if [ -n "$in_container" ]; then
        result SKIP "snd-aloop at boot: loaded by the container's host" "check it there"
        return
    fi
    for file in "$root"/etc/modules "$root"/{etc,run,usr/lib}/modules-load.d/*.conf; do
        [ -e "$file" ] || continue
        if [ ! -r "$file" ]; then unreadable=$file
        elif grep -Eq '^[[:space:]]*snd[-_]aloop[[:space:]]*$' "$file"; then found=$file
        fi
    done
    if [ -n "$found" ]; then
        result OK "snd-aloop is loaded at boot ($found)"
    elif [ -n "$unreadable" ]; then
        result SKIP "snd-aloop at boot: cannot read $unreadable" "run with sudo"
    else
        result WARN "snd-aloop is not loaded at boot" \
            "echo snd-aloop | sudo tee /etc/modules-load.d/snd-aloop.conf"
    fi
}

check_services() {
    local unit exposed
    if [ ! -d "$root/run/systemd/system" ] || ! command -v systemctl >/dev/null; then
        result SKIP "services: systemd is not running" "check by hand that mpd and icecast2 run"
        return
    fi
    for unit in mpd icecast2; do
        if systemctl is-active --quiet "$unit.service"; then
            result OK "$unit.service is active"
        else
            result FAIL "$unit.service is not active" \
                "sudo systemctl restart $unit; then: journalctl -u $unit"
        fi
    done

    # Lines like "Listen=[::]:6600 (Stream)", with drop-ins applied.
    exposed=$(systemctl show -p Listen mpd.socket 2>/dev/null |
        grep -Ev '^(Listen=(/.*|127\..*|\[::1\].*)?)?$')
    if [ -n "$exposed" ] && { systemctl is-enabled --quiet mpd.socket 2>/dev/null ||
        systemctl is-active --quiet mpd.socket; }; then
        result WARN "mpd.socket opens MPD's control port to the network, ignoring bind_to_address" \
            "sudo systemctl disable --now mpd.socket && sudo systemctl restart mpd.service"
    else
        result OK "mpd.socket is off or only reachable from this machine"
    fi
}

# Sets icecast_ports: list with surrounding spaces, or empty if unknown.
check_icecast() {
    local file=$root$icecast_xml parsed ports defaults
    icecast_ports=''
    case $(file_state "$file") in
        missing)
            result SKIP "$file not found" "sudo apt install icecast2 (unless Icecast is on another host)"
            return ;;
        unreadable)
            result SKIP "cannot read $file" "run with sudo"
            return ;;
    esac
    parsed=$(parse_icecast "$file")
    if ! grep -qx root <<<"$parsed"; then
        result FAIL "$file has no <icecast> element" "restore or reinstall the file"
        return
    fi
    ports=$(sed -n 's/^port|//p' <<<"$parsed" | tr '\n' ' ')
    icecast_ports=" ${ports:-8000 }" # 8000 is Icecast's built-in default
    defaults=$(sed -n 's/^default|//p' <<<"$parsed" | sort -u | tr '\n' ' ')
    if [ -n "$defaults" ]; then
        result FAIL "$file uses the default password for: ${defaults% }" \
            "set own passwords there (and in the MPD shout output), then restart icecast2"
    else
        result OK "$file does not use the default password"
    fi
    if grep -qx password <<<"$parsed"; then check_mode "$file"; fi
}

check_mpd() {
    local -a files=("$root$mpd_conf") keywords=(main)
    local i path file state parsed kind a b port bind
    local outputs=0 alsa=0 httpd=0 conflict=0 partial=''

    for ((i = 0; i < ${#files[@]}; i++)); do # grows while include lines are found
        file=${files[i]}
        state=$(file_state "$file")
        if [ "$state" = unreadable ]; then
            result SKIP "cannot read $file" "run with sudo"
            partial=1
            continue
        elif [ "$state" = missing ]; then
            [ "${keywords[i]}" = include_optional ] && continue
            # MPD accepts a glob without matches, but not a missing directory.
            [[ $file == *[*?[]* && -d ${file%/*} ]] && continue
            result FAIL "$file not found" "install mpd or fix the include line"
            partial=1
            continue
        fi
        parsed=$(parse_mpd "$file")
        while IFS='|' read -r kind a b port bind; do
            case $kind in
                include)
                    # As in MPD: relative to the including file, globs allowed.
                    case $b in /*) b=$root$b ;; *) b=${file%/*}/$b ;; esac
                    while IFS= read -r path; do
                        if [[ $'\n'$(printf '%s\n' "${files[@]}")$'\n' != *$'\n'"$path"$'\n'* ]]; then
                            files+=("$path"); keywords+=("$a")
                        fi
                    done < <(compgen -G "$b" || printf '%s\n' "$b")
                    ;;
                output)
                    outputs=$((outputs + 1))
                    case ${b,,} in no | false | 0) continue ;; esac
                    if [ "$a" = alsa ]; then
                        alsa=1
                        result FAIL "$file has an enabled \"alsa\" audio_output (feedback or doubled sound)" \
                            "remove it or set: enabled \"no\"; then run: mpc outputs"
                    elif [ "$a" = httpd ]; then
                        httpd=1
                        port=${port:-8000} # MPD's built-in default
                        if [[ $icecast_ports == *" $port "* ]]; then
                            conflict=1
                            result FAIL "MPD httpd output and Icecast both use port $port" \
                                "set another port in $file, e.g. port \"8001\""
                        fi
                        case $bind in
                            '' | any | 0.0.0.0 | '*' | :: | '[::]')
                                result WARN "MPD httpd output on port $port listens on all interfaces, without a password" \
                                    "set in $file: bind_to_address \"127.0.0.1\"" ;;
                            127.* | ::1 | '[::1]' | localhost)
                                result OK "MPD httpd output on port $port only listens on this machine" ;;
                            *)
                                result WARN "MPD httpd output on port $port is reachable at $bind, without a password" \
                                    "unless intended, set in $file: bind_to_address \"127.0.0.1\"" ;;
                        esac
                    fi
                    ;;
            esac
        done <<<"$parsed"
        if grep -qx password <<<"$parsed"; then check_mode "$file"; fi
    done

    # Statements about the whole configuration need all of its files.
    if [ -n "$partial" ]; then
        result SKIP "MPD outputs: configuration only partly checked" "fix the unread files listed above"
        return
    fi
    if [ "$outputs" = 0 ]; then
        result FAIL "MPD has no audio_output, so it picks a local sound card itself" \
            "add the shout output for Icecast to $root$mpd_conf"
    elif [ "$alsa" = 0 ]; then
        result OK "no enabled \"alsa\" output in the MPD configuration (runtime state: mpc outputs)"
    fi
    if [ "$httpd" = 1 ] && [ "$conflict" = 0 ]; then
        if [ -n "$icecast_ports" ]; then
            result OK "MPD httpd output and Icecast use different ports"
        else
            result SKIP "port conflict of MPD httpd and Icecast: Icecast port unknown" "see the icecast.xml result above"
        fi
    fi
}

check_commands
check_loopback
check_services
check_icecast
check_mpd
exit "$failed"
