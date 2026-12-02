#!/usr/bin/env bash
# Runs scripts/build.sh inside BUILD_IMAGE with Docker or Podman (CONTAINER_RUNTIME), for the
# platform given (default: the host's).
#
# Usage: scripts/build-in-container.sh <source dir> <output dir> [linux/amd64|linux/arm64]
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
src=$(cd "${1:?usage: build-in-container.sh <source dir> <output dir> [platform]}" && pwd)
mkdir -p "${2:?}"
out=$(cd "$2" && pwd)
platform=${3:-}
runtime=${CONTAINER_RUNTIME:-docker}
# shellcheck source=../versions.env
. "$root/versions.env"

args=(--rm -v "$root:/repo:ro" -v "$src:/src" -v "$out:/out")
[ -n "$platform" ] && args+=(--platform "$platform")
exec "$runtime" run "${args[@]}" "$BUILD_IMAGE" /repo/scripts/build.sh /src /out
