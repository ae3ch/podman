#!/usr/bin/env bash
# Adds packages to the apt repository in <site dir> (the gh-pages checkout), keeps the newest
# KEEP versions per architecture (older ones stay installable for a rollback), and writes the
# signed indexes. The signing key must be in GPG's keyring; APT_SIGNING_KEY names it.
#
# Usage: APT_SIGNING_KEY=<fingerprint> scripts/publish-apt.sh <site dir> <package.deb>...
set -euo pipefail

site=${1:?usage: publish-apt.sh <site dir> <package.deb>...}
shift
key=${APT_SIGNING_KEY:?APT_SIGNING_KEY not set}
keep=${KEEP:-5}
suite=trixie
pool="$site/pool/main/p/podman"
mkdir -p "$pool"
cp "$(dirname "$0")/../pages/index.html" "$site/index.html"

for deb in "$@"; do
  cp "$deb" "$pool/"
  # crun is GPL: its complete source goes next to the binaries (written by build.sh).
  for tarball in "$(dirname "$deb")"/sources/*.tar.gz; do
    [ -e "$tarball" ] || continue
    mkdir -p "$site/sources"
    cp "$tarball" "$site/sources/"
  done
done

# Newest $keep versions per architecture.
for arch in amd64 arm64; do
  mapfile -t files < <(find "$pool" -name "podman_*_$arch.deb" -printf '%f\n')
  [ "${#files[@]}" -le "$keep" ] && continue
  mapfile -t sorted < <(for f in "${files[@]}"; do
    v=${f#podman_}; v=${v%_"$arch".deb}; echo "$v $f"
  done | sort -k1,1 -V -r | awk '{ print $2 }')
  for f in "${sorted[@]:$keep}"; do rm -f "$pool/$f"; done
done

cd "$site"
rm -rf "dists/$suite"
for arch in amd64 arm64; do
  dir="dists/$suite/main/binary-$arch"
  mkdir -p "$dir"
  apt-ftparchive --arch "$arch" packages pool > "$dir/Packages"
  gzip -9nk "$dir/Packages"
done
apt-ftparchive \
  -o APT::FTPArchive::Release::Origin=ae3ch-podman \
  -o APT::FTPArchive::Release::Label=ae3ch-podman \
  -o APT::FTPArchive::Release::Suite=$suite \
  -o APT::FTPArchive::Release::Codename=$suite \
  -o APT::FTPArchive::Release::Architectures="amd64 arm64" \
  -o APT::FTPArchive::Release::Components=main \
  -o APT::FTPArchive::Release::Description="Podman for Debian 13, built from signed upstream tags" \
  release "dists/$suite" > "dists/$suite/Release"
gpg --batch --yes --local-user "$key" --clearsign -o "dists/$suite/InRelease" "dists/$suite/Release"
gpg --batch --yes --local-user "$key" --armor --detach-sign -o "dists/$suite/Release.gpg" "dists/$suite/Release"
gpg --batch --armor --export "$key" > ae3ch-podman.asc
touch .nojekyll
echo "published: $(find pool -name '*.deb' | sort | tr '\n' ' ')"
