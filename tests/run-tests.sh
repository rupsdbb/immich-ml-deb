#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run the package tests in a clean systemd container of each Debian release.
#
#   tests/run-tests.sh [--suites "bookworm trixie"] [--cache DIR] PACKAGE.deb
#
# For each suite: build a minimal systemd machine of that release (tests/systemd.Containerfile),
# run Lintian of that release on the package, tests/publish-test.sh (the signed repository
# script, with stand-in packages), then tests/package-test.sh inside it (install
# from a signed repository, start, real predictions, stop/start, upgrade, purge). The
# container is removed afterwards, also when a test fails.
#
# --cache DIR  keeps the test photo and the Lintian reports between runs (default: test-cache
#              next to the package, or ~/.cache/immich-ml-tests if that is not writable)
# --prepare    only build the test machines (images), run nothing
# --upgrade-from OLD.deb
#              afterwards also test the upgrade from that earlier release with apt
#              (tests/upgrade-test.sh): settings, enabled state and models kept
#
# Environment as for build-in-container.sh: ENGINE, ENGINE_OPTS, ENGINE_RUN_OPTS (also used
# for building the test images), SUDO, APT_CONF, and
# APT_SOURCES_<suite> (a deb822 .sources file for that suite's containers; default
# deb.debian.org).
set -euo pipefail
KIT=$(cd "$(dirname "$0")/.." && pwd)
SUITES="bookworm trixie"; CACHE=""; DEB=""; PREPARE=0; OLD=""
while [ $# -gt 0 ]; do
  case $1 in
    --suites) SUITES=$2; shift 2 ;;
    --cache) CACHE=$2; shift 2 ;;
    --prepare) PREPARE=1; shift ;;
    --upgrade-from) OLD=$(realpath "$2"); shift 2 ;;
    -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) DEB=$(realpath "$1"); shift ;;
  esac
done
[ -z "$OLD" ] || [ -f "$OLD" ] || { echo "--upgrade-from: $OLD not found" >&2; exit 2; }
[ "$PREPARE" = 1 ] || [ -f "$DEB" ] || { echo "usage: $0 [--suites LIST] PACKAGE.deb" >&2; exit 2; }
ENGINE=${ENGINE:-$(command -v docker >/dev/null && echo docker || echo podman)}
SUDO=${SUDO-$([ "$(id -u)" = 0 ] || echo sudo)}
# shellcheck disable=SC2086
eng() { $SUDO "$ENGINE" ${ENGINE_OPTS:-} "$@"; }
# default: next to the package, or the user's cache when that directory is not writable
# (the build container writes out/ as root)
if [ -z "$CACHE" ]; then
  CACHE=$(dirname "${DEB:-$PWD/x}")/test-cache
  mkdir -p "$CACHE" 2>/dev/null || CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/immich-ml-tests
fi
mkdir -p "$CACHE"
step() { printf '\n=== %s  %s\n' "$(date +%H:%M:%S)" "$*"; }

# The test photo: a public-domain portrait (Wikimedia Commons, "Albert Einstein Head.jpg",
# photograph by Orren Jack Turner, 1947), pinned by sha256.
FACE=$CACHE/face.jpg
FACE_URL=https://upload.wikimedia.org/wikipedia/commons/d/d3/Albert_Einstein_Head.jpg
FACE_SHA=855317ee9e69adf8fe7ae6428bf286515baa4afc77fe31a260564998ee8571f8
if ! echo "$FACE_SHA  $FACE" | sha256sum -c --quiet >/dev/null 2>&1; then
  curl -fsSL --retry 3 -A "immich-machine-learning-package-tests/1.0" -o "$FACE.part" "$FACE_URL"
  echo "$FACE_SHA  $FACE.part" | sha256sum -c --quiet || { echo "test photo does not match its sha256" >&2; exit 1; }
  mv "$FACE.part" "$FACE"
fi

CT=""
cleanup() { [ -z "$CT" ] || eng rm -f "$CT" >/dev/null 2>&1 || true; }
trap cleanup EXIT
for SUITE in $SUITES; do
  step "$SUITE: test machine"
  CTX=$(mktemp -d)
  cp "$KIT/tests/systemd.Containerfile" "$CTX/"
  src_var=APT_SOURCES_$SUITE
  if [ -n "${!src_var:-}" ]; then cp "${!src_var}" "$CTX/apt-sources.$SUITE"; else
    kr=/usr/share/keyrings/debian-archive-keyring.gpg; [ "$SUITE" = bookworm ] || kr=${kr%.gpg}.pgp
    printf 'Types: deb\nURIs: http://deb.debian.org/debian\nSuites: %s %s-updates\nComponents: main\nSigned-By: %s\n\nTypes: deb\nURIs: http://deb.debian.org/debian-security\nSuites: %s-security\nComponents: main\nSigned-By: %s\n' \
      "$SUITE" "$SUITE" "$kr" "$SUITE" "$kr" > "$CTX/apt-sources.$SUITE"
  fi
  if [ -n "${APT_CONF:-}" ]; then cp "$APT_CONF" "$CTX/apt.conf"; else : > "$CTX/apt.conf"; fi
  eng build ${ENGINE_RUN_OPTS:-} -q --build-arg SUITE="$SUITE" -t "immich-ml-test-$SUITE" -f "$CTX/systemd.Containerfile" "$CTX" >/dev/null
  rm -rf "$CTX"
  [ "$PREPARE" = 0 ] || continue
  CT=immich-ml-test-$SUITE-$$
  # Podman runs an image whose command is /sbin/init in systemd mode by itself; Docker
  # needs the host's cgroup tree.
  SYSD=(--systemd=always); [[ $ENGINE == *podman* ]] || SYSD=(--cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw)
  eng run ${ENGINE_RUN_OPTS:-} -d --name "$CT" --privileged "${SYSD[@]}" \
    -v "$KIT:/kit:ro" -v "$(dirname "$DEB"):/out:ro" -v "$FACE:/test/face.jpg:ro" \
    ${OLD:+-v "$(dirname "$OLD"):/old:ro"} \
    "immich-ml-test-$SUITE" >/dev/null
  for _ in $(seq 90); do
    case $(eng exec "$CT" systemctl is-system-running 2>/dev/null || true) in running|degraded) break ;; esac
    sleep 1
  done

  step "$SUITE: Lintian $(eng exec "$CT" lintian --version | awk '{print $2}')"
  eng exec "$CT" lintian -I --pedantic --tag-display-limit 0 "/out/$(basename "$DEB")" > "$CACHE/lintian-$SUITE.log" 2>&1 || true
  if grep -qE '^[EW]: ' "$CACHE/lintian-$SUITE.log"; then
    grep -E '^[EW]: ' "$CACHE/lintian-$SUITE.log"; echo "FAIL: Lintian errors/warnings on $SUITE"; exit 1
  fi
  if grep -qE '^[IP]: ' "$CACHE/lintian-$SUITE.log"; then grep -E '^[IP]: ' "$CACHE/lintian-$SUITE.log" | awk '{print $1, $3}' | sort | uniq -c
  else echo "Lintian ($SUITE): clean"; fi

  step "$SUITE: publish script tests"
  eng exec "$CT" bash /kit/tests/publish-test.sh "$SUITE"

  step "$SUITE: package tests"
  eng exec "$CT" bash /kit/tests/package-test.sh "$SUITE" "/out/$(basename "$DEB")" /test/face.jpg
  if [ -n "$OLD" ]; then
    step "$SUITE: upgrade test from $(basename "$OLD")"
    eng exec "$CT" bash /kit/tests/upgrade-test.sh "$SUITE" "/old/$(basename "$OLD")" "/out/$(basename "$DEB")" /test/face.jpg
  fi
  eng rm -f "$CT" >/dev/null; CT=""
done
if [ "$PREPARE" = 1 ]; then step "test machines ready ($SUITES)"; else step "ALL TESTS PASSED ($SUITES)"; fi
