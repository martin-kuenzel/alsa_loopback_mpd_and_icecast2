#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Fills config/templates/*.in with the settings from an env file.
# Only writes to the output directory; installing the result is up to you.
set -euo pipefail
export LC_ALL=C
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
templates=$root/config/templates
example=$root/config/loopback.env.example
envfile=$root/config/loopback.env
outdir=$root/build

usage() {
    cat <<'EOF'
Usage: render-config.sh [-e ENVFILE] [-o OUTDIR]
  -e ENVFILE  settings (default: config/loopback.env in the repository)
  -o OUTDIR   where to write the results (default: build/ in the repository)
EOF
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }

while getopts ':e:o:h' opt; do
    case $opt in
        e) envfile=$OPTARG ;;
        o) outdir=$OPTARG ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))
if (($#)) || [[ -z $envfile || -z $outdir ]]; then
    usage >&2
    exit 1
fi

# --- Settings ---------------------------------------------------------------
# Messages never quote values or raw lines: they could contain the password.

declare -A cfg

# read_env FILE [new]: the example file ("new") defines the known keys and
# their defaults, the user's file may only override them.
read_env() {
    local file=$1 mode=${2:-} line key value n=0
    local -A seen=()
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        [[ $line != *$'\r'* ]] || die "$file:$n: carriage return found, save the file with Unix line endings"
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || die "$file:$n: expected KEY=value"
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then
            value=${BASH_REMATCH[1]}
        fi
        [[ $mode == new || -v cfg[$key] ]] || die "$file:$n: unknown setting $key"
        [[ ! -v seen[$key] ]] || die "$file:$n: $key is set twice"
        seen[$key]=1
        cfg[$key]=$value
    done <"$file"
}

is_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (($1 <= 65535)); }

is_ipv4() {
    local octet='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
    [[ $1 =~ ^$octet(\.$octet){3}$ ]]
}

# Coarse, but nothing it lets through can break out of a quoted string.
is_ipv6() { [[ $1 =~ ^[0-9A-Fa-f:.]{2,45}$ && $1 == *:*:* ]]; }

is_hostname() {
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    ((${#1} <= 253)) && [[ $1 =~ ^$label(\.$label)*$ ]]
}

# An absolute path of plain characters without empty, "." or ".." components.
is_path() {
    [[ $1 =~ ^(/[A-Za-z0-9._-]+)+$ && ! $1 =~ /\.{1,2}(/|$) ]]
}

# Strict allow-lists: no value may contain quotes, backslashes, "@", "<", "&",
# braces or control characters, so none can alter MPD, ALSA or XML syntax.
validate() {
    local key=$1 v=$2 want=
    case $key in
        OUTPUT_CARD)
            [[ $v =~ ^[A-Za-z][A-Za-z0-9_-]{0,14}$ ]] ||
                want='the card name in [] in /proc/asound/cards, not its number' ;;
        LOOPBACK_CARD)
            # The kernel drops everything but letters and digits from the id.
            [[ $v =~ ^[A-Za-z][A-Za-z0-9]{0,14}$ ]] ||
                want='1-15 letters and digits, starting with a letter' ;;
        ICECAST_HOST)
            is_hostname "$v" || is_ipv6 "$v" || want='a host name or IP address' ;;
        HTTPD_BIND)
            is_ipv4 "$v" || is_ipv6 "$v" || want='an IP address' ;;
        ICECAST_PORT | HTTPD_PORT)
            is_port "$v" || want='a port number from 1 to 65535' ;;
        ICECAST_MOUNT)
            { is_path "$v" && [[ ! $v =~ ^/admin(/|$) ]]; } ||
                want='a path like /mpd.ogg (letters, digits, . _ - /) outside /admin' ;;
        ICECAST_AUTH_FILE)
            is_path "$v" || want='an absolute path (letters, digits, . _ - /)' ;;
        ICECAST_SOURCE_PASSWORD)
            [[ -n $v ]] || die "$key is not set; generate one with: openssl rand -hex 24"
            [[ ${v,,} != hackme ]] || die "$key is Icecast's well-known default; generate one with: openssl rand -hex 24"
            [[ $v =~ ^[A-Za-z0-9._~+/=-]{12,128}$ ]] ||
                want='12-128 characters out of A-Z a-z 0-9 . _ ~ + / = - (try: openssl rand -hex 24)' ;;
        STREAM_NAME)
            [[ $v =~ ^[A-Za-z0-9\ ._+-]{1,64}$ ]] ||
                want='1-64 characters out of A-Z a-z 0-9 space . _ + -' ;;
        STREAM_BITRATE)
            { [[ $v =~ ^[1-9][0-9]{1,2}$ ]] && ((v >= 32 && v <= 320)); } ||
                want='a number from 32 to 320 (kbit/s)' ;;
        STREAM_FORMAT)
            [[ $v =~ ^(44100|48000):(8|16|24|32):[12]$ ]] ||
                want='rate:bits:channels like 44100:16:1 (44100/48000, 8/16/24/32, 1/2)' ;;
        *) die "$key has no validation rule in ${BASH_SOURCE[0]}" ;;
    esac
    [[ -z $want ]] || die "$key is invalid; expected $want"
}

# Would the test stream and Icecast listen on the same port of one machine?
icecast_is_local() {
    [[ ${cfg[ICECAST_HOST],,} =~ ^(localhost(\..*)?|127\..*|::1|0\.0\.0\.0|::)$ ||
        ${cfg[ICECAST_HOST]} == "${cfg[HTTPD_BIND]}" ||
        ${cfg[ICECAST_HOST],,} == "${HOSTNAME,,}" ]]
}

[[ -f $envfile && -r $envfile ]] ||
    die "cannot read $envfile; create it with: install -m 0600 $example $envfile"
mode=$(stat -Lc %a -- "$envfile")
(((8#$mode & 8#044) == 0)) ||
    warn "$envfile holds a password but others can read it; run: chmod 600 $envfile"

read_env "$example" new
read_env "$envfile"
for key in "${!cfg[@]}"; do
    validate "$key" "${cfg[$key]}"
done

[[ ${cfg[OUTPUT_CARD]} != "${cfg[LOOPBACK_CARD]}" ]] ||
    die "OUTPUT_CARD and LOOPBACK_CARD must be different cards"
# Outside these limits the Vorbis encoder refuses to start, and MPD then serves
# an empty stream without logging an error.
if [[ ${cfg[STREAM_FORMAT]} == *:1 ]]; then
    ((cfg[STREAM_BITRATE] <= 240)) || die "STREAM_BITRATE must be at most 240 for a mono STREAM_FORMAT"
else
    ((cfg[STREAM_BITRATE] >= 64)) || die "STREAM_BITRATE must be at least 64 for a stereo STREAM_FORMAT"
fi
if [[ ${cfg[HTTPD_PORT]} == "${cfg[ICECAST_PORT]}" ]]; then
    ! icecast_is_local || die "HTTPD_PORT and ICECAST_PORT must differ, both run on this machine"
    warn "HTTPD_PORT equals ICECAST_PORT; that only works if Icecast runs on another machine"
fi

# --- Rendering --------------------------------------------------------------
# Happens in memory and with builtins only: errors leave nothing behind on disk
# and the password never becomes a command argument.

declare -A rendered
for template in "$templates"/*.in; do
    [[ -r $template ]] || die "cannot read templates in $templates"
    text=$(<"$template")
    for key in "${!cfg[@]}"; do
        text=${text//"@$key@"/"${cfg[$key]}"}
    done
    [[ ! $text =~ @[A-Za-z0-9_]+@ ]] || die "$template: unknown placeholder ${BASH_REMATCH[0]}"
    name=${template##*/}
    rendered[${name%.in}]=$text
done

# --- Output -----------------------------------------------------------------

[[ $outdir == /* ]] || outdir=$PWD/$outdir
if [[ ! -e $outdir && ! -L $outdir ]]; then
    mkdir -- "$outdir" || die "cannot create $outdir"
fi
[[ -d $outdir && -O $outdir ]] || die "$outdir is not a directory of yours"
# Refuse instead of chmod: -o might point at a directory others depend on.
mode=$(stat -Lc %a -- "$outdir")
(((8#$mode & 8#077) == 0)) ||
    die "$outdir is accessible to others; use a new directory or run: chmod 700 $outdir"

stage=$(mktemp -d -- "$outdir/.render.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
for name in "${!rendered[@]}"; do
    [[ ! -d $outdir/$name ]] || die "$outdir/$name is a directory"
    printf '%s\n' "${rendered[$name]}" >"$stage/$name"
done
for name in "${!rendered[@]}"; do
    mv -fT -- "$stage/$name" "$outdir/$name"
done

printf 'Wrote to %s:\n' "$outdir"
printf '%s\n' "${!rendered[@]}" | sort | sed 's/^/  /'
echo 'Each file says at the top where it belongs. Nothing has been installed.'
