#!/usr/bin/env bash
# Runs as root inside a fresh Debian 13 machine with systemd (tests/vm.sh starts one).
#
#   tests/in-vm.sh install <package.deb> [previous.deb]
#       Installs Debian's own Podman first and runs a container, then upgrades to the previous
#       release if given and to the new package, and checks everything below.
#   tests/in-vm.sh after-reboot
#       Checks that the rootless Quadlet units came back after a reboot.
#
# Every check that fails stops the script with a message; the last line is "ALL TESTS PASSED".
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../versions.env
. "$here/../versions.env"

ALPINE=docker.io/library/alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
PYTHON=docker.io/library/python@sha256:5862d971d1f0ae26b258cefa4e893556b1d3aba81bd2ff30888704ad378bab67
REGISTRY=docker.io/library/registry@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
COSIGN_VERSION=v3.1.6
declare -A COSIGN_SHA256=(
  [amd64]=318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6
  [arm64]=bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334
)

user=tester
export DEBIAN_FRONTEND=noninteractive

step() { printf '\n=== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# Runs a command as the test user inside their systemd session.
as_user() {
  local uid
  uid=$(id -u "$user")
  runuser -u "$user" -- env HOME="/home/$user" XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" bash -c "cd ~ && $*"
}
wait_for() {
  local what=$1 tries=$2
  shift 2
  for _ in $(seq "$tries"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  fail "$what"
}

setup_user() {
  step "user $user with linger and 10 ranges of subordinate IDs"
  # The user's D-Bus (dbus-user-session) must exist before the user's systemd starts.
  apt-get update -qq
  apt-get install -y -qq dbus-user-session uidmap curl >/dev/null
  id "$user" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$user"
  # Same layout as the production host: UserNS=auto needs 65536 IDs per container.
  sed -i "/^$user:/d" /etc/subuid /etc/subgid
  usermod --add-subuids 200000-855359 --add-subgids 200000-855359 "$user"
  loginctl enable-linger "$user"
  systemctl restart "user@$(id -u "$user").service"
  wait_for "user session of $user" 30 test -S "/run/user/$(id -u "$user")/bus"
}

install_debian_podman() {
  step "Debian's own podman (the upgrade starts from it)"
  apt-get install -y podman > /tmp/apt-debian.log 2>&1 || { tail -60 /tmp/apt-debian.log; fail "apt could not install Debian's podman"; }
  as_user podman --version
  as_user "podman pull -q $ALPINE >/dev/null"
  as_user "podman volume create keep >/dev/null"
  as_user "podman run --rm -v keep:/keep $ALPINE sh -c 'echo before-upgrade > /keep/marker'"
}

install_package() {
  local deb=$1
  step "install $(basename "$deb")"
  # passt from trixie-backports: newer than trixie's, as on the hosts.
  cat > /etc/apt/sources.list.d/backports.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  # The pins the hosts get, so that a mistake in the file shows here.
  install -m 0644 "$(dirname "$0")/../host/podman.pref" /etc/apt/preferences.d/podman.pref
  apt-get update -qq
  apt-get install -y "$deb" > /tmp/apt-install.log 2>&1 || { tail -60 /tmp/apt-install.log; fail "apt could not install $(basename "$deb")"; }
  for gone in netavark aardvark-dns crun golang-github-containers-common; do
    if dpkg-query -W -f '${Status}' "$gone" 2>/dev/null | grep -q 'install ok installed'; then
      fail "Debian's $gone is still installed next to the package"
    fi
  done
  as_user podman system migrate
}

check_versions() {
  step "versions"
  local want=${PODMAN_TAG#v} got
  got=$(podman version --format '{{.Client.Version}}')
  [ "$got" = "$want" ] || fail "podman $got, expected $want"
  /usr/libexec/podman/netavark --version | grep -qF "${NETAVARK_TAG#v}" || fail "netavark version"
  /usr/libexec/podman/aardvark-dns --version | grep -qF "${AARDVARK_DNS_TAG#v}" || fail "aardvark-dns version"
  crun --version | grep -qx "crun version $CRUN_TAG" || fail "crun version"
  local info
  info=$(as_user "podman info --format '{{.Host.OCIRuntime.Name}} {{.Host.NetworkBackend}} {{.Host.CgroupsVersion}} {{.Host.Security.Rootless}} {{.Store.GraphDriverName}}'")
  echo "$info"
  [ "$info" = "crun netavark v2 true overlay" ] || fail "podman info: $info"
  grep -q '"SCMP_CMP_MASKED_EQ"' /usr/share/containers/seccomp.json || fail "seccomp profile without masked socket rules (CVE-2026-123876)"
}

check_upgrade_kept_data() {
  step "data from before the upgrade"
  as_user "podman run --rm -v keep:/keep $ALPINE cat /keep/marker" | grep -qx before-upgrade || fail "volume lost in the upgrade"
}

check_networks() {
  step "bridge network, DNS between containers, internal network"
  as_user "podman network create front >/dev/null && podman network create --internal inside >/dev/null"
  as_user "podman pull -q $PYTHON >/dev/null"
  as_user "podman run -d --name peer --network front,inside $PYTHON sh -c 'mkdir /w && echo peer-ok > /w/index.html && cd /w && exec python -m http.server 8080' >/dev/null"
  # By name, as Caddy reaches the servers in production.
  peer_answers() { as_user "podman run --rm --network $1 $ALPINE wget -q -T 5 -O- http://peer:8080/" 2>/dev/null | grep -qx peer-ok; }
  local ok=false
  for _ in $(seq 15); do
    if peer_answers front; then ok=true; break; fi
    sleep 2
  done
  $ok || { network_diagnostics; fail "no answer from peer by name on the bridge network (aardvark-dns or netavark)"; }
  peer_answers inside || { network_diagnostics; fail "no answer from peer by name inside the internal network"; }
  if as_user "podman run --rm --network inside $ALPINE wget -q -T 5 -O /dev/null http://deb.debian.org/" 2>/dev/null; then
    fail "the internal network reached the internet"
  fi
  as_user "podman run --rm --network front $ALPINE wget -q -T 10 -O /dev/null http://deb.debian.org/" || fail "bridge network without internet"
  as_user "podman rm -f -t0 peer >/dev/null && podman network rm front inside >/dev/null"
}

network_diagnostics() {
  set +e
  echo "--- diagnostics"
  as_user "podman network inspect front inside --format '{{.Name}} dns={{.DNSEnabled}} internal={{.Internal}} {{range .Subnets}}{{.Subnet}} gw={{.Gateway}}{{end}}'"
  as_user "podman inspect peer --format '{{.State.Status}} {{range \$n, \$v := .NetworkSettings.Networks}}{{\$n}}={{\$v.IPAddress}} {{end}}'"
  as_user "podman logs peer 2>&1 | tail -5"
  as_user "podman run --rm --network front $ALPINE sh -c 'cat /etc/resolv.conf; nslookup peer; nslookup peer.dns.podman; wget -T 5 -O- http://peer:8080/'" 2>&1
  pgrep -a aardvark-dns || echo "aardvark-dns is not running"
  as_user "podman unshare --rootless-netns sh -c 'ip -br addr; nft list ruleset 2>&1 | head -60; ss -lunp 2>/dev/null | head'" 2>&1
  as_user "cat \$XDG_RUNTIME_DIR/containers/networks/aardvark-dns/front 2>/dev/null"
  journalctl --no-pager -n 40 -t aardvark-dns -t netavark 2>/dev/null
  as_user "journalctl --user --no-pager -n 40" 2>/dev/null | grep -i -E 'aardvark|netavark|dns' | tail -20
  echo "--- end of diagnostics"
  set -e
}

check_quadlet() {
  step "Quadlet units (keys of the production files) and socket activation"
  as_user "printf secret-value | podman secret create t-secret - >/dev/null"
  as_user "podman pull -q $PYTHON >/dev/null"
  as_user "mkdir -p ~/.config/containers/systemd"
  as_user "cat > ~/.config/containers/systemd/t-net.network" <<'EOF'
[Network]
NetworkName=t-net
Subnet=10.89.50.0/24
Internal=true
EOF
  as_user "cat > ~/.config/containers/systemd/t-app.container" <<EOF
[Unit]
Description=Quadlet test service
[Container]
ContainerName=t-app
Image=$PYTHON
Exec=python -c "import http.server as h; h.HTTPServer(('0.0.0.0', 8080), h.SimpleHTTPRequestHandler).serve_forever()"
Network=t-net.network
UserNS=auto:size=65536
ReadOnly=true
NoNewPrivileges=true
DropCapability=all
Memory=128m
PidsLimit=64
# The two forms of the production files: a target relative to /run/secrets (an absolute one there
# fails with Podman 6.2.1 and crun 1.31, podman#30301), and an absolute target outside of it.
Secret=t-secret,type=mount,target=t,uid=0,gid=0,mode=0400
Secret=t-secret,type=mount,target=/etc/t.conf,mode=0400
HealthCmd=python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/')"
HealthInterval=2s
HealthRetries=3
HealthOnFailure=kill
Notify=healthy
[Service]
Restart=always
TimeoutStartSec=120
[Install]
WantedBy=default.target
EOF
  as_user "cat > ~/.config/containers/systemd/t-sock.container" <<EOF
[Unit]
Description=Socket activated test service
Requires=t-sock.socket
After=t-sock.socket
[Container]
ContainerName=t-sock
Image=$PYTHON
Exec=python -c "import socket; s = socket.socket(fileno=3); c, _ = s.accept(); c.sendall(b'socket-ok'); c.close()"
UserNS=auto:size=65536
ReadOnly=true
DropCapability=all
EOF
  as_user "mkdir -p ~/.config/systemd/user && cat > ~/.config/systemd/user/t-sock.socket" <<'EOF'
[Socket]
ListenStream=127.0.0.1:18080
[Install]
WantedBy=sockets.target
EOF
  as_user "/usr/libexec/podman/quadlet -dryrun -user >/dev/null" || fail "quadlet rejected the units"
  as_user "systemctl --user daemon-reload"
  as_user "systemctl --user start t-app.service" || { as_user "journalctl --user -u t-app -n 50 --no-pager" || true; fail "t-app did not start"; }
  as_user "systemctl --user is-active t-app.service" | grep -qx active || fail "t-app not active"
  [ "$(as_user "podman inspect t-app --format '{{.HostConfig.Memory}}'")" = 134217728 ] || fail "Memory= not applied"
  as_user "podman exec t-app cat /run/secrets/t" | grep -qx secret-value || fail "secret not mounted at /run/secrets/t"
  as_user "podman exec t-app cat /etc/t.conf" | grep -qx secret-value || fail "secret not mounted at /etc/t.conf"
  t_app_healthy || fail "t-app not healthy"
  as_user "systemctl --user enable --now t-sock.socket"
  wait_for "socket activation" 30 socket_answers
}

# The script that restarts the services after an upgrade on the hosts. The check needs DNS between two
# containers: after podman system migrate an old aardvark-dns once stayed behind and broke it.
check_upgrade_script() {
  step "podman-upgrade-check restarts the services, and they find each other by name"
  install -m 0755 "$here/../host/podman-upgrade-check" /usr/local/sbin/podman-upgrade-check
  printf '#!/bin/sh\necho "alert: $*"\n' > /usr/local/bin/host-alert
  chmod 0755 /usr/local/bin/host-alert
  cat > /etc/podman-upgrade-check.conf <<EOF
USERS="$user"
UNITS_$user="t-app.service"
CHECK="systemd-run --machine=$user@ --user --quiet --wait --collect podman run --rm --network t-net $ALPINE wget -q -T 5 -O /dev/null http://t-app:8080/"
CHECK_TIMEOUT=60
EOF
  local run
  for run in 1 2; do
    mkdir -p /var/lib/podman-upgrade-check
    echo 0-0 > /var/lib/podman-upgrade-check/last-good
    /usr/local/sbin/podman-upgrade-check || fail "podman-upgrade-check, run $run"
    [ "$(cat /var/lib/podman-upgrade-check/last-good)" = "$(dpkg-query -W -f '${Version}' podman)" ] || fail "the version was not accepted, run $run"
  done
  rm /etc/podman-upgrade-check.conf /usr/local/bin/host-alert /usr/local/sbin/podman-upgrade-check
}

check_signatures() {
  step "signature policy: signed image accepted, unsigned and moved tags rejected"
  local arch
  arch=$(dpkg --print-architecture)
  curl -fsSL -o /usr/local/bin/cosign "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$arch"
  echo "${COSIGN_SHA256[$arch]}  /usr/local/bin/cosign" | sha256sum -c --quiet || fail "cosign checksum"
  chmod 0755 /usr/local/bin/cosign

  as_user "podman run -d --name registry -p 127.0.0.1:5000:5000 $REGISTRY >/dev/null"
  wait_for "local registry" 30 curl -fsS http://127.0.0.1:5000/v2/
  as_user "podman tag $ALPINE localhost:5000/signed:1 && podman push -q --tls-verify=false --digestfile signed.digest localhost:5000/signed:1"
  as_user "podman tag $ALPINE localhost:5000/unsigned:1 && podman push -q --tls-verify=false localhost:5000/unsigned:1"
  as_user "COSIGN_PASSWORD= cosign generate-key-pair >/dev/null 2>&1"
  local digest
  digest=$(as_user "cat signed.digest")
  as_user "COSIGN_PASSWORD= cosign sign --yes --key cosign.key --allow-insecure-registry --allow-http-registry \
    --use-signing-config=false --tlog-upload=false --new-bundle-format=false localhost:5000/signed@$digest >/dev/null 2>&1" \
    || fail "cosign sign"

  as_user "mkdir -p ~/.config/containers/registries.d"
  as_user "cat > ~/.config/containers/registries.d/test.yaml" <<'EOF'
docker:
  localhost:5000:
    use-sigstore-attachments: true
EOF
  as_user "cat > ~/.config/containers/policy.json" <<EOF
{
  "default": [{"type": "reject"}],
  "transports": {
    "docker": {
      "localhost:5000/signed": [{"type": "sigstoreSigned", "keyPath": "/home/$user/cosign.pub", "signedIdentity": {"type": "matchRepository"}}]
    },
    "containers-storage": {"": [{"type": "insecureAcceptAnything"}]}
  }
}
EOF
  as_user "podman rmi -f localhost:5000/signed:1 localhost:5000/unsigned:1 >/dev/null"
  as_user "podman pull -q --tls-verify=false localhost:5000/signed:1 >/dev/null" || fail "signed image rejected"
  if as_user "podman pull -q --tls-verify=false localhost:5000/unsigned:1" >/dev/null 2>&1; then
    fail "unsigned image accepted"
  fi
  if as_user "podman pull -q --tls-verify=false $ALPINE" >/dev/null 2>&1; then
    fail "image outside the policy accepted"
  fi
  # A different image under the signed tag: its digest has no signature.
  as_user "cp ~/.config/containers/policy.json ~/policy.strict && echo '{\"default\":[{\"type\":\"insecureAcceptAnything\"}]}' > ~/.config/containers/policy.json"
  as_user "podman tag $PYTHON localhost:5000/signed:1 && podman push -q --tls-verify=false localhost:5000/signed:1"
  as_user "mv ~/policy.strict ~/.config/containers/policy.json && podman rmi -f localhost:5000/signed:1 >/dev/null"
  if as_user "podman pull -q --tls-verify=false localhost:5000/signed:1" >/dev/null 2>&1; then
    fail "a moved tag without signature was accepted"
  fi
  as_user "rm ~/.config/containers/policy.json ~/.config/containers/registries.d/test.yaml && podman rm -f -t0 registry >/dev/null"
}

t_app_healthy() { as_user "podman inspect t-app --format '{{.State.Health.Status}}'" | grep -qx healthy; }
socket_answers() { ( exec 3<>/dev/tcp/127.0.0.1/18080 && grep -q socket-ok <&3 ); }

check_after_reboot() {
  step "after reboot"
  wait_for "t-app active after boot" 60 as_user "systemctl --user is-active t-app.service"
  wait_for "t-app healthy after boot" 30 t_app_healthy
  wait_for "socket activation after boot" 30 socket_answers
  check_versions
}

case ${1:-} in
  install)
    deb=$(realpath "${2:?package}")
    previous=${3:-}
    setup_user
    install_debian_podman
    if [ -n "$previous" ]; then
      install_package "$(realpath "$previous")"
    fi
    install_package "$deb"
    check_versions
    check_upgrade_kept_data
    check_networks
    check_quadlet
    check_upgrade_script
    check_signatures
    ;;
  after-reboot)
    check_after_reboot
    ;;
  *)
    echo "usage: in-vm.sh install <package.deb> [previous.deb] | after-reboot" >&2
    exit 2
    ;;
esac
echo
echo "ALL TESTS PASSED"
