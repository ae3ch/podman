#!/usr/bin/env bash
# Boots a fresh Debian 13 cloud image in QEMU/KVM, copies the package and tests/in-vm.sh into it,
# runs the install tests, reboots it and runs the after-reboot tests. For a Linux runner with
# /dev/kvm (GitHub's standard runners have it).
#
# Usage: tests/vm.sh <package.deb> [previous.deb]
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
deb=$(realpath "${1:?usage: vm.sh <package.deb> [previous.deb]}")
previous=${2:+$(realpath "$2")}
arch=$(dpkg --print-architecture)
work=$(mktemp -d)
port=2222
trap 'kill "$(cat "$work/qemu.pid" 2>/dev/null)" 2>/dev/null || true; rm -rf "$work"' EXIT

image_base=https://cloud.debian.org/images/cloud/trixie/latest
image=debian-13-genericcloud-$arch.qcow2
cache=${VM_IMAGE_CACHE:-$HOME/.cache/podman-vm}
mkdir -p "$cache"
curl -fsSL -o "$work/SHA512SUMS" "$image_base/SHA512SUMS"
if ! (cd "$cache" && grep " $image\$" "$work/SHA512SUMS" | sha512sum -c --quiet >/dev/null 2>&1); then
  curl -fsSL -o "$cache/$image" "$image_base/$image"
  (cd "$cache" && grep " $image\$" "$work/SHA512SUMS" | sha512sum -c --quiet)
fi
qemu-img create -q -f qcow2 -F qcow2 -b "$cache/$image" "$work/disk.qcow2" 20G

ssh-keygen -q -t ed25519 -N '' -f "$work/key"
cat > "$work/user-data" <<EOF
#cloud-config
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$work/key.pub")
EOF
printf 'instance-id: podman-test\nlocal-hostname: podman-test\n' > "$work/meta-data"
cloud-localds "$work/seed.iso" "$work/user-data" "$work/meta-data"

case $arch in
  amd64) qemu=(qemu-system-x86_64 -machine "q35,accel=kvm" -cpu host) ;;
  arm64) qemu=(qemu-system-aarch64 -machine "virt,accel=kvm" -cpu host -bios /usr/share/qemu-efi-aarch64/QEMU_EFI.fd) ;;
esac
"${qemu[@]}" -m 4096 -smp "$(nproc)" -display none -daemonize -pidfile "$work/qemu.pid" \
  -serial "file:$work/console.log" \
  -drive "file=$work/disk.qcow2,if=virtio" -drive "file=$work/seed.iso,if=virtio,format=raw" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0

ssh_opts=(-i "$work/key" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)
vm() { ssh "${ssh_opts[@]}" debian@127.0.0.1 "$@"; }
wait_ssh() {
  for _ in $(seq 90); do
    if vm true 2>/dev/null; then return 0; fi
    sleep 2
  done
  echo "the VM did not come up; console:" >&2
  tail -50 "$work/console.log" >&2
  return 1
}

wait_ssh
vm 'cloud-init status --wait >/dev/null || true; mkdir -p /var/tmp/t/tests /var/tmp/t/host'
scp -q -P "$port" -i "$work/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$root/versions.env" debian@127.0.0.1:/var/tmp/t/
scp -q -P "$port" -i "$work/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$root/host/podman.pref" "$root/host/podman-upgrade-check" debian@127.0.0.1:/var/tmp/t/host/
scp -q -P "$port" -i "$work/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$root/tests/in-vm.sh" "$root/tests/debug-in-vm.sh" debian@127.0.0.1:/var/tmp/t/tests/
scp -q -P "$port" -i "$work/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$deb" ${previous:+"$previous"} debian@127.0.0.1:/var/tmp/t/

args="/var/tmp/t/$(basename "$deb")"
[ -n "$previous" ] && args="$args /var/tmp/t/$(basename "$previous")"
if [ "${VM_SCRIPT:-}" = debug ]; then
  vm "sudo bash /var/tmp/t/tests/debug-in-vm.sh /var/tmp/t/$(basename "$deb")"
  exit 0
fi
vm "sudo bash /var/tmp/t/tests/in-vm.sh install $args"

vm 'sudo systemctl reboot' || true
sleep 5
wait_ssh
vm "sudo bash /var/tmp/t/tests/in-vm.sh after-reboot"
