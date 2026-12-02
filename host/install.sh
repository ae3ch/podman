#!/usr/bin/env bash
# Sets up a Debian 13 host for the packages of ae3ch/podman: the signed apt repository, the pins,
# unattended-upgrades for Debian and the package, the check after each Podman upgrade with its
# rollback, and alerts through ntfy. Run as root from a checkout of the repository.
#
# Before: /etc/host-alert.conf and /etc/host-alert.token (see host-alert.conf.example), and
# /etc/podman-upgrade-check.conf (podman-upgrade-check.conf.example).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo_url=https://ae3ch.github.io/podman
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
. /etc/os-release
[ "$VERSION_CODENAME" = trixie ] || { echo "Debian 13 (trixie) only" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq unattended-upgrades apt-listchanges curl ca-certificates >/dev/null

install -D -m 0644 "$here/../keyring/apt/ae3ch-podman.asc" /usr/share/keyrings/ae3ch-podman.asc
cat > /etc/apt/sources.list.d/ae3ch-podman.sources <<SRC
Types: deb
URIs: $repo_url
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/ae3ch-podman.asc
SRC
# Backports, unless the host has them already.
if ! apt-cache policy | grep 'n=trixie-backports' >/dev/null; then
cat > /etc/apt/sources.list.d/backports.sources <<'SRC'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SRC
fi
install -m 0644 "$here/podman.pref" /etc/apt/preferences.d/podman.pref
install -m 0644 "$here/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades
install -m 0644 "$here/52podman-unattended" /etc/apt/apt.conf.d/52podman-unattended
install -m 0644 "$here/99podman-upgrade-check" /etc/apt/apt.conf.d/99podman-upgrade-check

install -m 0755 "$here/host-alert" /usr/local/bin/host-alert
install -m 0755 "$here/podman-upgrade-check" /usr/local/sbin/podman-upgrade-check
install -m 0644 "$here/host-alert@.service" "$here/podman-upgrade-check.service" "$here/podman-upgrade-check.timer" /etc/systemd/system/
for unit in apt-daily-upgrade apt-daily; do
  install -D -m 0644 "$here/apt-daily-upgrade-alert.conf" "/etc/systemd/system/$unit.service.d/alert.conf"
done
systemctl daemon-reload
systemctl enable --now podman-upgrade-check.timer apt-daily.timer apt-daily-upgrade.timer

apt-get update -qq
apt-get install -y -qq podman passt dbus-user-session uidmap >/dev/null
podman --version
/usr/local/sbin/podman-upgrade-check
/usr/local/bin/host-alert low "$(hostname): podman $(dpkg-query -W -f '${Version}' podman) installed from ae3ch/podman; automatic updates on"
