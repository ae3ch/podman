#!/usr/bin/env bash
# Builds podman, netavark, aardvark-dns and crun from the verified trees of fetch-sources.sh and
# packages them, with the default configuration of Podman's own module versions, as one .deb.
# Runs as root inside BUILD_IMAGE (Debian 13); scripts/build-in-container.sh starts it.
#
# Usage: scripts/build.sh <source dir> <output dir>
set -euo pipefail

src=$(cd "${1:?usage: build.sh <source dir> <output dir>}" && pwd)
out=${2:?usage: build.sh <source dir> <output dir>}
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../versions.env
. "$root/versions.env"

export DEBIAN_FRONTEND=noninteractive
arch=$(dpkg --print-architecture)
version="${PODMAN_TAG#v}-${REVISION}"
stage=$(mktemp -d)
mkdir -p "$out"
out=$(cd "$out" && pwd)

# Go and Rust from Debian's trixie-backports (signed by Debian), everything else from trixie.
cat > /etc/apt/sources.list.d/backports.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  build-essential pkg-config git ca-certificates make file \
  libseccomp-dev libsystemd-dev libsqlite3-dev \
  protobuf-compiler \
  libcap-dev libjson-c-dev autoconf automake libtool python3 \
  go-md2man dpkg-dev >/dev/null
apt-get install -y -qq --no-install-recommends -t trixie-backports golang-go rustc cargo >/dev/null
export GOTOOLCHAIN=local
# The trees belong to the runner's user, not to root in this container.
git config --global --add safe.directory '*'
go version
rustc --version

jobs=$(nproc)

# Podman. Build tags as upstream's Makefile would detect them on Debian, written out: no AppArmor
# (rootless containers cannot load profiles; Debian builds without it too), no btrfs, Go's OpenPGP
# instead of gpgme, Debian's sqlite (security fixes come with Debian's libsqlite3-0).
tags="grpcnotrace libsqlite3 systemd seccomp exclude_graphdriver_btrfs containers_image_openpgp"
make -C "$src/podman" -j"$jobs" PREFIX=/usr BUILDTAGS="$tags" podman rootlessport quadlet
make -C "$src/podman" -j"$jobs" PREFIX=/usr BUILDTAGS="$tags" docs
make -C "$src/podman" PREFIX=/usr BUILDTAGS="$tags" completions
make -C "$src/podman" PREFIX=/usr DESTDIR="$stage" BUILDTAGS="$tags" \
  install.bin install.man install.systemd install.completions

# The default configuration, from the module versions Podman itself is built with: go.sum in the
# signed tag fixes their content.
config_from() {
  (cd "$src/podman" && GOFLAGS=-mod=mod go mod download -json "$1" | sed -n 's/^\t"Dir": "\(.*\)",$/\1/p')
}
common=$(config_from go.podman.io/common)
image=$(config_from go.podman.io/image/v5)
storage=$(config_from go.podman.io/storage)
install -D -m 0644 "$common/pkg/seccomp/seccomp.json" "$stage/usr/share/containers/seccomp.json"
install -D -m 0644 "$common/pkg/config/containers.conf" "$stage/usr/share/containers/containers.conf"
install -D -m 0644 "$storage/storage.conf" "$stage/usr/share/containers/storage.conf"
install -D -m 0644 "$image/registries.conf" "$stage/etc/containers/registries.conf"
install -D -m 0644 "$image/default-policy.json" "$stage/etc/containers/policy.json"
install -D -m 0644 "$image/default.yaml" "$stage/etc/containers/registries.d/default.yaml"
common_version=$(cd "$src/podman" && go list -m -f '{{.Version}}' go.podman.io/common)

# netavark and aardvark-dns: Cargo.lock in the signed tag fixes every crate.
for c in netavark aardvark-dns; do
  (cd "$src/$c" && cargo build --release --locked --quiet)
done
install -D -m 0755 "$src/netavark/target/release/netavark" "$stage/usr/libexec/podman/netavark"
install -D -m 0755 "$src/netavark/target/release/netavark-dhcp-proxy-client" "$stage/usr/libexec/podman/netavark-dhcp-proxy-client" 2>/dev/null || true
install -D -m 0755 "$src/aardvark-dns/target/release/aardvark-dns" "$stage/usr/libexec/podman/aardvark-dns"
make -C "$src/netavark" PREFIX=/usr DESTDIR="$stage" install.docs install.systemd

# crun is GPL-2.0-or-later: its complete source, submodules included, is published with the package.
mkdir -p "$out/sources"
tar --exclude=.git --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 \
  -C "$src" -czf "$out/sources/crun-$CRUN_TAG.tar.gz" crun

# crun.
(
  cd "$src/crun"
  ./autogen.sh >/dev/null
  ./configure --quiet --prefix=/usr --disable-static --with-python-bindings=no
  make -j"$jobs" --quiet
  make --quiet DESTDIR="$stage" install
)
rm -rf "$stage/usr/lib/"*.la "$stage/usr/lib/"*.a "$stage/usr/include" "$stage/usr/lib/pkgconfig" \
  "$stage/usr/lib/"libcrun* 2>/dev/null || true

# Package. dpkg-shlibdeps finds the shared libraries the binaries link and their Debian packages.
mkdir -p "$stage/DEBIAN" "$stage/usr/share/doc/podman"
work=$(mktemp -d)
mkdir -p "$work/debian"
printf 'Source: podman\n\nPackage: podman\nArchitecture: any\n' > "$work/debian/control"
mapfile -t elves < <(find "$stage/usr" -type f -exec sh -c 'file -b "$1" | grep -q "^ELF" && echo "$1"' _ {} \;)
shlibs=$(cd "$work" && dpkg-shlibdeps -O "${elves[@]}" 2>/dev/null | sed -n 's/^shlibs:Depends=//p')

components="podman ${PODMAN_TAG} ${PODMAN_COMMIT}
netavark ${NETAVARK_TAG} ${NETAVARK_COMMIT}
aardvark-dns ${AARDVARK_DNS_TAG} ${AARDVARK_DNS_COMMIT}
crun ${CRUN_TAG} ${CRUN_COMMIT}
containers-common ${common_version} (go.sum of podman)"
printf '%s\n' "$components" > "$stage/usr/share/doc/podman/components.txt"
cp "$src/podman/LICENSE" "$stage/usr/share/doc/podman/copyright"

netavark_v=${NETAVARK_TAG#v}
aardvark_v=${AARDVARK_DNS_TAG#v}
common_v=${common_version#v}
replaced="netavark, aardvark-dns, crun, golang-github-containers-common, podman-remote"
cat > "$stage/DEBIAN/control" <<EOF
Package: podman
Version: $version
Architecture: $arch
Maintainer: ae3ch <podman@ae3.ch>
Installed-Size: $(du -sk --exclude=DEBIAN "$stage" | cut -f1)
Depends: $shlibs, conmon (>= 2.1.7), passt, catatonit, uidmap, nftables
Recommends: dbus-user-session, ca-certificates
Provides: netavark (= $netavark_v), aardvark-dns (= $aardvark_v), crun (= $CRUN_TAG), golang-github-containers-common (= $common_v), container-network-stack (= 2)
Conflicts: $replaced, runc
Replaces: $replaced, podman, containers-storage, golang-github-containers-image
Section: admin
Priority: optional
Homepage: https://github.com/ae3ch/podman
Description: Podman ${PODMAN_TAG#v} with netavark, aardvark-dns and crun, built from signed upstream tags
 Podman ${PODMAN_TAG#v}, netavark ${NETAVARK_TAG#v}, aardvark-dns ${AARDVARK_DNS_TAG#v}, crun ${CRUN_TAG} and the
 containers-common configuration ${common_version}, built for Debian 13 from release tags signed by their
 maintainers. Replaces Debian's podman, netavark, aardvark-dns, crun and golang-github-containers-common.
EOF
( cd "$stage" && find etc -type f | sed 's|^|/|' ) > "$stage/DEBIAN/conffiles"
( cd "$stage" && find usr etc -type f -print0 | xargs -0 md5sum ) > "$stage/DEBIAN/md5sums"

deb="$out/podman_${version}_${arch}.deb"
dpkg-deb --root-owner-group -Zxz --build "$stage" "$deb" >/dev/null
printf '%s\n' "$components" > "$out/components-${arch}.txt"
echo "built $deb"
dpkg-deb --info "$deb" | sed -n '/Package:/,$p'
