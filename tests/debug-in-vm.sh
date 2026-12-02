#!/usr/bin/env bash
# Runs a matrix of container variants and prints which start, first with Debian's own Podman, then
# with the package. For finding out what breaks; it never fails. tests/vm.sh runs it with
# VM_SCRIPT=debug.
#
# Usage: tests/debug-in-vm.sh <package.deb>
set -uo pipefail

deb=$(realpath "${1:?package}")
user=tester
PYTHON=docker.io/library/python@sha256:5862d971d1f0ae26b258cefa4e893556b1d3aba81bd2ff30888704ad378bab67
ALPINE=docker.io/library/alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
export DEBIAN_FRONTEND=noninteractive

as_user() {
  local uid
  uid=$(id -u "$user")
  runuser -u "$user" -- env HOME="/home/$user" XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" bash -c "cd ~ && $*"
}

variant() {
  local name=$1
  shift
  local out
  if out=$(as_user "podman run --rm $* 2>&1"); then
    printf 'OK    %-55s %s\n' "$name" "$(tail -1 <<<"$out")"
  else
    printf 'FAIL  %-55s %s\n' "$name" "$(grep -m1 -i -E 'error|no such' <<<"$out" | cut -c1-200)"
  fi
}

matrix() {
  echo "=== $(podman --version), $(crun --version | head -1)"
  as_user "podman secret rm s >/dev/null 2>&1; printf secret-value | podman secret create s - >/dev/null"
  local sec="--secret s,type=mount,target=/run/secrets/t,mode=0400"
  local cat="cat /run/secrets/t"
  for img in PYTHON ALPINE; do
    local ref=${!img}
    variant "$img plain secret" "$sec $ref $cat"
    variant "$img userns=auto" "--userns=auto:size=65536 $sec $ref $cat"
    variant "$img read-only" "--read-only $sec $ref $cat"
    variant "$img read-only, no tmpfs" "--read-only --read-only-tmpfs=false $sec $ref $cat"
    variant "$img userns=auto read-only" "--userns=auto:size=65536 --read-only $sec $ref $cat"
    variant "$img userns=auto read-only, no tmpfs" "--userns=auto:size=65536 --read-only --read-only-tmpfs=false $sec $ref $cat"
    variant "$img userns=auto read-only user 65532 uid/gid" "--userns=auto:size=65536 --read-only --read-only-tmpfs=false --user 65532:65532 --secret s,type=mount,target=/run/secrets/t,uid=65532,gid=65532,mode=0400 $ref $cat"
    variant "$img userns=auto read-only, secret default target" "--userns=auto:size=65536 --read-only --secret s $ref cat /run/secrets/s"
    variant "$img userns=auto read-only, tmpfs /run" "--userns=auto:size=65536 --read-only --tmpfs /run $sec $ref $cat"
    variant "$img userns=auto, no secret" "--userns=auto:size=65536 --read-only $ref echo started"
    variant "$img prod-like, relative target" "--userns=auto:size=65536 --read-only --read-only-tmpfs=false --user 65532:65532 --secret s,type=mount,target=t,uid=65532,gid=65532,mode=0400 $ref $cat"
    variant "$img prod-like, absolute onto existing file" "--userns=auto:size=65536 --read-only --read-only-tmpfs=false --user 65532:65532 --secret s,type=mount,target=/etc/motd,uid=65532,gid=65532,mode=0400 $ref cat /etc/motd"
    variant "$img prod-like, absolute new file in existing dir" "--userns=auto:size=65536 --read-only --read-only-tmpfs=false --user 65532:65532 --secret s,type=mount,target=/etc/new.conf,uid=65532,gid=65532,mode=0400 $ref cat /etc/new.conf"
  done
}

apt-get update -qq
apt-get install -y -qq dbus-user-session uidmap curl >/dev/null
id "$user" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$user"
sed -i "/^$user:/d" /etc/subuid /etc/subgid
usermod --add-subuids 200000-855359 --add-subgids 200000-855359 "$user"
loginctl enable-linger "$user"
systemctl restart "user@$(id -u "$user").service"
sleep 3

apt-get install -y -qq podman >/dev/null 2>&1
as_user "podman pull -q $PYTHON >/dev/null; podman pull -q $ALPINE >/dev/null"
matrix

cat > /etc/apt/sources.list.d/backports.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
apt-get update -qq
apt-get install -y "$deb" > /tmp/apt.log 2>&1 || tail -30 /tmp/apt.log
as_user "podman system migrate"
matrix

echo "=== TMPDIR in the user's services: $(as_user 'systemctl --user show-environment' | grep -i tmpdir || echo unset)"
echo "DEBUG DONE"
