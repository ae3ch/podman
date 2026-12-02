#!/usr/bin/env bash
# Clones each upstream release at the tag of versions.env into <dir>/<component> and stops unless
# the tag is an annotated tag signed by a key of keyring/<component>/ and points at the commit
# that versions.env names. Nothing is built from a tree that did not pass.
#
# Usage: scripts/fetch-sources.sh <dir>
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?usage: fetch-sources.sh <dir>}
# shellcheck source=../versions.env
. "$root/versions.env"

mkdir -p "$out"
out=$(cd "$out" && pwd)

fetch() {
  local name=$1 url=$2 tag=$3 commit=$4
  local dir="$out/$name"
  local gnupghome
  gnupghome=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$gnupghome'" RETURN

  rm -rf "$dir"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$tag" "$url" "$dir"

  if [ "$(git -C "$dir" cat-file -t "refs/tags/$tag")" != tag ]; then
    echo "$name $tag: not an annotated tag" >&2
    return 1
  fi
  local actual
  actual=$(git -C "$dir" rev-parse "refs/tags/$tag^{commit}")
  if [ "$actual" != "$commit" ]; then
    echo "$name $tag: points at $actual, versions.env names $commit" >&2
    return 1
  fi

  # Only the keys of this component, in a keyring of its own.
  chmod 700 "$gnupghome"
  GNUPGHOME=$gnupghome gpg --batch --quiet --import "$root/keyring/$name"/*.asc 2>/dev/null
  local status
  if ! status=$(GNUPGHOME=$gnupghome git -C "$dir" verify-tag --raw "$tag" 2>&1); then
    echo "$name $tag: signature does not verify against keyring/$name" >&2
    echo "$status" >&2
    return 1
  fi
  # A good signature from a key that has expired or was revoked is not enough.
  if ! grep -q '^\[GNUPG:\] VALIDSIG ' <<<"$status" || grep -qE '^\[GNUPG:\] (EXPKEYSIG|REVKEYSIG|EXPSIG|BADSIG|ERRSIG)' <<<"$status"; then
    echo "$name $tag: no valid signature" >&2
    echo "$status" >&2
    return 1
  fi
  local signer
  signer=$(awk '$2 == "VALIDSIG" { print $NF; exit }' <<<"$status")
  echo "$name $tag ($commit): signed by $signer"

  if [ -f "$dir/.gitmodules" ]; then
    # Submodule commits are fixed by the signed tree.
    git -C "$dir" submodule --quiet update --init --recursive --depth 1
  fi
}

fetch podman https://github.com/podman-container-tools/podman.git "$PODMAN_TAG" "$PODMAN_COMMIT"
fetch netavark https://github.com/containers/netavark.git "$NETAVARK_TAG" "$NETAVARK_COMMIT"
fetch aardvark-dns https://github.com/containers/aardvark-dns.git "$AARDVARK_DNS_TAG" "$AARDVARK_DNS_COMMIT"
fetch crun https://github.com/containers/crun.git "$CRUN_TAG" "$CRUN_COMMIT"
