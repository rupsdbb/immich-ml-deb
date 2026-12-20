#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run build-immich-ml-deb.sh in a fresh, disposable Debian container (Docker or Podman).
#
#   build-in-container.sh [--suite bookworm|trixie] [--workspace DIR] [build options...]
#
# --suite      Debian release of the build container (default bookworm). The package runs
#              on both bookworm and trixie whichever builds it; bookworm, the older one,
#              is the default so the Depends computed from the libraries fit both.
# --workspace  host directory for downloads, sources and out/ (default ./ws)
# --tree-dir   host directory (emptied first) mounted at /usr/lib/immich-machine-learning
#              while building, to keep the large build tree out of the container's layer
# Everything else is passed to build-immich-ml-deb.sh (VERSION, --revision, --no-lintian).
#
# Environment: ENGINE (docker or podman; default: docker if found), ENGINE_OPTS (global
# options for it, e.g. "--root /big/disk/podman"), ENGINE_RUN_OPTS (options for "run",
# e.g. "--network slirp4netns" where the default bridge has no way out), SUDO (prefix for the
# engine, default "sudo" unless run as root), APT_SOURCES (a deb822 .sources file to mount
# over the container's debian.sources, e.g. a faster mirror), APT_CONF (an apt.conf
# snippet to mount, e.g. timeouts/retries).
set -euo pipefail
KIT=$(cd "$(dirname "$0")" && pwd)
SUITE=bookworm; WS=$PWD/ws; TREE=""; ARGS=()
while [ $# -gt 0 ]; do
  case $1 in
    --suite) SUITE=$2; shift 2 ;;
    --workspace) WS=$2; shift 2 ;;
    --tree-dir) TREE=$2; shift 2 ;;
    -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
case $SUITE in bookworm|trixie) ;; *) echo "unsupported suite $SUITE" >&2; exit 2 ;; esac
ENGINE=${ENGINE:-$(command -v docker >/dev/null && echo docker || echo podman)}
SUDO=${SUDO-$([ "$(id -u)" = 0 ] || echo sudo)}
mkdir -p "$WS"; WS=$(realpath "$WS")
MOUNTS=(-v "$KIT:/kit:ro" -v "$WS:/ws")
if [ -n "$TREE" ]; then
  mkdir -p "$TREE"; TREE=$(realpath "$TREE")
  [ "$TREE" != / ] && [ "$TREE" != "$WS" ] || { echo "unsafe --tree-dir $TREE" >&2; exit 2; }
  $SUDO find "$TREE" -mindepth 1 -delete
  MOUNTS+=(-v "$TREE:/usr/lib/immich-machine-learning")
fi
[ -z "${APT_SOURCES:-}" ] || MOUNTS+=(-v "$(realpath "$APT_SOURCES"):/etc/apt/sources.list.d/debian.sources:ro")
[ -z "${APT_CONF:-}" ] || MOUNTS+=(-v "$(realpath "$APT_CONF"):/etc/apt/apt.conf.d/99local:ro")
# shellcheck disable=SC2086
exec $SUDO "$ENGINE" ${ENGINE_OPTS:-} run ${ENGINE_RUN_OPTS:-} --rm --init "${MOUNTS[@]}" -e DEBIAN_FRONTEND=noninteractive \
  ${SOURCE_DATE_EPOCH:+-e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"} \
  "docker.io/library/debian:$SUITE" /kit/build-immich-ml-deb.sh --workspace /ws "${ARGS[@]}"
