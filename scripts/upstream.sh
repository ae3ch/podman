#!/usr/bin/env bash
# Compares versions.env with the newest stable upstream releases and updates the file in place.
# A new major version is not taken: it is printed as "major: ..." and left for a person, because
# it can change configuration (Podman 6 dropped cgroups v1, iptables and slirp4netns).
# Prints "changed" when versions.env was updated. Needs gh (GITHUB_TOKEN for the API).
#
# Usage: scripts/upstream.sh [--allow-major]
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
file="$root/versions.env"
allow_major=false
[ "${1:-}" = --allow-major ] && allow_major=true
# shellcheck source=../versions.env
. "$file"

latest_tag() {
  gh api "repos/$1/releases/latest" --jq .tag_name
}
commit_of() {
  local repo=$1 tag=$2 type sha
  read -r type sha < <(gh api "repos/$repo/git/refs/tags/$tag" --jq '.object.type + " " + .object.sha')
  [ "$type" = tag ] || { echo "$repo $tag is not an annotated tag" >&2; return 1; }
  sha=$(gh api "repos/$repo/git/tags/$sha" --jq .object.sha)
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "$repo $tag: unexpected commit '$sha'" >&2; return 1; }
  echo "$sha"
}
major() { local v=${1#v}; echo "${v%%.*}"; }
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | tail -1)" = "${2#v}" ]; }
set_var() { sed -i.bak "s|^$1=.*|$1=$2|" "$file" && rm -f "$file.bak"; }

changed=false
podman_changed=false
check() {
  local name=$1 repo=$2 var=$3 current=$4 latest
  latest=$(latest_tag "$repo")
  # Only plain version tags: the value ends up in versions.env, which scripts source.
  [[ $latest =~ ^v?[0-9]+(\.[0-9]+){1,3}$ ]] || { echo "$name: unexpected tag '$latest'" >&2; return 1; }
  if ! newer "$current" "$latest"; then
    return 0
  fi
  if [ "$(major "$current")" != "$(major "$latest")" ] && ! $allow_major; then
    echo "major: $name $current -> $latest (not taken automatically)"
    return 0
  fi
  echo "update: $name $current -> $latest"
  set_var "${var}_TAG" "$latest"
  set_var "${var}_COMMIT" "$(commit_of "$repo" "$latest")"
  changed=true
  [ "$name" = podman ] && podman_changed=true
  return 0
}

check podman podman-container-tools/podman PODMAN "$PODMAN_TAG"
check netavark containers/netavark NETAVARK "$NETAVARK_TAG"
check aardvark-dns containers/aardvark-dns AARDVARK_DNS "$AARDVARK_DNS_TAG"
check crun containers/crun CRUN "$CRUN_TAG"

if $podman_changed; then
  set_var REVISION 1
elif $changed; then
  set_var REVISION $((REVISION + 1))
fi
$changed && echo changed
exit 0
