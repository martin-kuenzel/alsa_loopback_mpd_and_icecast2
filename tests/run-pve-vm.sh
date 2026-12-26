#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs tests/test-pve.sh in a throwaway Debian 13 VM, which has the snd-aloop
# that the kernels of hosted CI runners lack, and leaves this machine unchanged.
# Needs /dev/kvm, qemu, cloud-localds (package cloud-image-utils), curl and ssh.
set -euo pipefail
export LC_ALL=C
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# Not "genericcloud": its kernel has no sound modules.
image=debian-13-generic-amd64.qcow2
images=https://cloud.debian.org/images/cloud/trixie/latest
port=${PVE_VM_SSH_PORT:-2222}
vm_pid=''

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for tool in cloud-localds curl qemu-img qemu-system-x86_64 ssh ssh-keygen; do
    command -v "$tool" >/dev/null || die "required but not installed: $tool"
done
[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm does not exist or is not accessible"

tmp=$(mktemp -d)
cleanup() {
    if [[ -n $vm_pid ]]; then
        kill "$vm_pid" 2>/dev/null || true
        wait "$vm_pid" 2>/dev/null || true
    fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

echo "==> Downloading $image"
fetch() { curl -fsSL --proto '=https' --retry 3 --max-time 240 -o "$tmp/$1" "$images/$1"; }
fetch SHA512SUMS
fetch "$image"
(cd "$tmp" && grep -E "^[0-9a-f]{128}  $image\$" SHA512SUMS | sha512sum -c -) || die "wrong checksum"
qemu-img resize -q "$tmp/$image" 12G

echo '==> Booting the VM'
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
cat >"$tmp/user-data" <<END
#cloud-config
ssh_authorized_keys:
  - $(<"$tmp/key.pub")
END
cloud-localds "$tmp/seed.img" "$tmp/user-data"
qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m 3072 -display none \
    -serial "file:$tmp/serial.log" -monitor none \
    -drive "file=$tmp/$image,if=virtio,format=qcow2" \
    -drive "file=$tmp/seed.img,if=virtio,format=raw" \
    -nic "user,model=virtio-net-pci,ipv6=off,hostfwd=tcp:127.0.0.1:$port-:22" </dev/null &
vm_pid=$!

# The VM is brand new and only reachable from here: no host key to compare with.
vm() {
    ssh -i "$tmp/key" -p "$port" -F none -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=5 -o ServerAliveInterval=15 debian@127.0.0.1 "$@"
}
end=$((SECONDS + 180))
until vm true 2>/dev/null </dev/null; do
    if ! kill -0 "$vm_pid" 2>/dev/null || ((SECONDS >= end)); then
        tail -n 80 "$tmp/serial.log" >&2 || true
        die "the VM did not come up"
    fi
    sleep 2
done

echo '==> Preparing the VM'
tar -C "$root" -c scripts config tests | vm 'mkdir repo && tar -C repo -x'
vm 'sudo timeout 300 bash -eu' <<'END'
cloud-init status --wait >/dev/null || true
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get -o DPkg::Lock::Timeout=120 install -yqq --no-install-recommends \
    apparmor ca-certificates curl docker-cli docker.io ffmpeg >/dev/null
uname -r
END

echo '==> Running tests/test-pve.sh in the VM'
vm 'sudo PVE_TEST_MODIFY_HOST=1 timeout 600 repo/tests/test-pve.sh' </dev/null
