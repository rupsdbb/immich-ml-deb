#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests of publish-immich-ml-deb.sh, run as root inside a disposable test machine
# (tests/run-tests.sh). Uses tiny stand-in packages named immich-machine-learning: the
# repository logic does not depend on their contents.
#
#   publish-test.sh SUITE
#
#  1. --init: layout, signed indexes that verify, client .sources files with the key
#  2. clients over HTTP: apt update, install, upgrade from the repository
#  3. re-publishing an identical file is a no-op; the same version with other content,
#     a missing or wrong .sha256, another package or architecture are refused, and a
#     refused publish leaves the repository unchanged
#  4. --keep N prunes the pool and the indexes to the N newest versions (N >= 2)
#  5. a second publish while one runs is refused (lock)
#  6. a key expiring within 180 days warns; an expired key stops the publish
#  7. every publish leaves exactly one index copy per suite (dists/<suite> is a link)
set -euo pipefail
SUITE=$1
PKG=immich-machine-learning; REPO=/srv/apt/immich-ml; PORT=18080
ARCH=$(dpkg --print-architecture)
step() { printf '\n--- %s  %s\n' "$(date +%H:%M:%S)" "$*"; }
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS $*"; }

export GNUPGHOME=/root/.gnupg-publish-test; rm -rf "$GNUPGHOME"; mkdir -m 0700 "$GNUPGHOME"
KIT=$(mktemp -d); cp -a /kit/. "$KIT/"; rm -f "$KIT/config.env"
PUB=$KIT/publish-immich-ml-deb.sh
D=$(mktemp -d)
rm -rf "$REPO"

# fake VERSION [CONTENT] [PACKAGE] [ARCH]: a stand-in package with a .sha256 like a passing build's
fake() {
  local v=$1 c=${2:-$1} p=${3:-$PKG} a=${4:-$ARCH} r
  r=$(mktemp -d); mkdir -p "$r/DEBIAN" "$r/usr/share/doc/$p"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test <test@example.invalid>\nDescription: stand-in for the publish tests\n' \
    "$p" "$v" "$a" > "$r/DEBIAN/control"
  echo "$c" > "$r/usr/share/doc/$p/content"
  local f=$D/${p}_${v}_$a.deb; rm -f "$f"
  dpkg-deb --root-owner-group --build "$r" "$f" >/dev/null; rm -rf "$r"
  (cd "$D" && sha256sum "$(basename "$f")" > "$(basename "$f").sha256")
  echo "$f"
}
state() { (cd "$REPO" && find . -path ./.publish.lock -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) ; }
refused() {  # refused "what" ARGS...: the publish must fail and change nothing
  local what=$1; shift; local before; before=$(state)
  if "$PUB" --repo "$REPO" "$@" > /tmp/out 2>&1; then cat /tmp/out; fail "$what was accepted"; fi
  [ "$(state)" = "$before" ] || fail "$what: refused, but the repository changed"
  ok "$what refused ($(grep -m1 ERROR /tmp/out | cut -c1-110)), repository unchanged"
}
one_copy() {
  for s in bookworm trixie; do
    [ -L "$REPO/dists/$s" ] || fail "dists/$s is not a link"
    n=$(find "$REPO/dists" -maxdepth 1 -name ".$s-*" | wc -l); [ "$n" = 1 ] || fail "dists has $n copies of $s"
  done
}
pool() { (cd "$REPO/pool/main/i/$PKG" && ls ./*.deb | sed 's|^\./||' | sort -V | paste -sd' '); }

step "1. --init"
V1=$(fake 4.0.0-1)
"$PUB" --init --repo "$REPO" --url "http://127.0.0.1:$PORT/immich-ml" "$V1"
for s in bookworm trixie; do
  gpgv --keyring "$REPO/immich-ml-archive-keyring.gpg" "$REPO/dists/$s/InRelease" 2>/dev/null || fail "InRelease ($s) does not verify"
  gpgv --keyring "$REPO/immich-ml-archive-keyring.gpg" "$REPO/dists/$s/Release.gpg" "$REPO/dists/$s/Release" 2>/dev/null || fail "Release.gpg ($s)"
  grep -q "^Suite: $s$" "$REPO/dists/$s/Release" || fail "Release of $s names another suite"
  grep -q "^Version: 4.0.0-1$" "$REPO/dists/$s/main/binary-$ARCH/Packages" || fail "Packages ($s) lacks the package"
  grep -q "^Suites: $s$" "$REPO/immich-ml-$s.sources" || fail "immich-ml-$s.sources"
  grep -q "^URIs: http://127.0.0.1:$PORT/immich-ml$" "$REPO/immich-ml-$s.sources" || fail "URL in immich-ml-$s.sources"
done
fpr=$(sed -n 's/^REPO_KEY=//p' "$KIT/config.env")
emb=$(sed -n 's/^ //; s/^\.$//; /BEGIN PGP/,/END PGP/p' "$REPO/immich-ml-$SUITE.sources" | gpg --show-keys --with-colons 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')
[ "$emb" = "$fpr" ] || fail "the key in the .sources file ($emb) is not the signing key ($fpr)"
[ "$(stat -c %U "$REPO")" = root ] && [ "$(stat -c %a "$REPO")" = 755 ] || fail "repository root ownership/mode"
one_copy
ok "layout, signatures (InRelease and Release.gpg, both suites), .sources with the signing key $fpr"
"$PUB" --init --repo "$REPO" > /tmp/out 2>&1 || { cat /tmp/out; fail "second --init"; }
[ "$(sed -n 's/^REPO_KEY=//p' "$KIT/config.env")" = "$fpr" ] || fail "second --init changed the key"
grep -q "^URIs: http://127.0.0.1:$PORT/immich-ml$" "$REPO/immich-ml-$SUITE.sources" || fail "second --init lost the URL"
ok "--init again: same key, URL kept"

step "2. clients over HTTP"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory /srv/apt >/tmp/http.log 2>&1 &
HTTP=$!; trap 'kill $HTTP 2>/dev/null || true' EXIT
for _ in $(seq 20); do curl -fsS -o /dev/null "http://127.0.0.1:$PORT/immich-ml/immich-ml-$SUITE.sources" 2>/dev/null && break; sleep 0.5; done
curl -fsS -o /etc/apt/sources.list.d/immich-ml.sources "http://127.0.0.1:$PORT/immich-ml/immich-ml-$SUITE.sources"
apt-get update > /tmp/apt-update.log 2>&1 || { cat /tmp/apt-update.log; fail "apt update over HTTP"; }
! grep -qiE "^(W|E):.*127\.0\.0\.1" /tmp/apt-update.log || { cat /tmp/apt-update.log; fail "apt complains about the repository"; }
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKG >/dev/null 2>&1 || fail "install over HTTP"
[ "$(dpkg-query -W -f '${Version}' $PKG)" = 4.0.0-1 ] || fail "installed version"
grep -q 'GET /immich-ml/pool/main/i/immich-machine-learning/immich-machine-learning_4.0.0-1' /tmp/http.log || fail "the package did not come over HTTP"
ok "apt update (signature trusted from the .sources file) and install over HTTP"
"$PUB" --repo "$REPO" "$(fake 4.0.0-2)" >/dev/null
apt-get update -qq >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKG >/dev/null 2>&1
[ "$(dpkg-query -W -f '${Version}' $PKG)" = 4.0.0-2 ] || fail "upgrade over HTTP"
one_copy
ok "a newer version is published and installed as an upgrade"

step "3. refusals"
before=$(state)
"$PUB" --repo "$REPO" "$V1" > /tmp/out 2>&1 || { cat /tmp/out; fail "identical re-publish"; }
grep -q "already published" /tmp/out || fail "identical re-publish not reported"
diff <(echo "$before" | grep pool/) <(state | grep pool/) >/dev/null || fail "identical re-publish changed the pool"
ok "identical file again: 'already published', pool unchanged"
refused "same version, other content" "$(fake 4.0.0-1 changed)"
f=$(fake 4.0.0-3); rm "$f.sha256"
refused "package without .sha256" "$f"
f=$(fake 4.0.0-4); echo "0000000000000000000000000000000000000000000000000000000000000000  x" > "$f.sha256"
refused "package not matching its .sha256" "$f"
refused "another package" "$(fake 1.0-1 x other-package)"
refused "an architecture not indexed" "$(fake 4.0.0-5 x $PKG s390x)"
refused "--keep 1" --keep 1
"$PUB" --repo "$REPO" --unchecked "$(fake 4.0.0-3)" >/dev/null 2>&1 || fail "--unchecked"
f=$D/${PKG}_4.0.0-3_$ARCH.deb; rm -f "$f.sha256"
"$PUB" --repo "$REPO" --unchecked "$f" >/dev/null 2>&1 || fail "--unchecked without .sha256"
ok "--unchecked accepts a package without .sha256"

step "4. --keep"
"$PUB" --repo "$REPO" "$(fake 4.0.1-1)" >/dev/null
echo "pool before: $(pool)"
"$PUB" --repo "$REPO" --keep 2 > /tmp/out 2>&1 || { cat /tmp/out; fail "--keep 2"; }
grep pruned: /tmp/out
[ "$(pool)" = "${PKG}_4.0.0-3_$ARCH.deb ${PKG}_4.0.1-1_$ARCH.deb" ] || fail "pool after --keep 2: $(pool)"
for s in bookworm trixie; do
  [ "$(grep -c '^Version:' "$REPO/dists/$s/main/binary-$ARCH/Packages")" = 2 ] || fail "index of $s after --keep"
  gpgv --keyring "$REPO/immich-ml-archive-keyring.gpg" "$REPO/dists/$s/InRelease" 2>/dev/null || fail "InRelease ($s) after --keep"
done
apt-get update -qq >/dev/null 2>&1 || fail "apt update after --keep"
[ "$(apt-cache policy $PKG | awk '/Candidate/{print $2}')" = 4.0.1-1 ] || fail "candidate after --keep"
one_copy
ok "--keep 2: pool and indexes hold the 2 newest versions; clients still update"

step "5. lock"
flock "$REPO/.publish.lock" sleep 4 & L=$!; sleep 1
refused "a publish while another runs" "$(fake 4.0.1-2)"
wait $L   # the lock is free again once it ends

step "6. key expiry"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-set-expire "$fpr" 30d 2>/dev/null
"$PUB" --repo "$REPO" > /tmp/out 2>&1 || { cat /tmp/out; fail "publish with a key expiring in 30 days"; }
grep -qE "WARNING: signing key .* expires in (29|30) days" /tmp/out || { cat /tmp/out; fail "no expiry warning"; }
ok "key expiring in 30 days: $(grep -m1 WARNING /tmp/out | cut -c1-80)"
if faketime '+40 days' "$PUB" --repo "$REPO" > /tmp/out 2>&1; then cat /tmp/out; fail "an expired key was used"; fi
grep -q "has expired" /tmp/out || { cat /tmp/out; fail "expired key: wrong error"; }
ok "expired key: publish refused"

# leave the machine as it was for the package tests
DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq $PKG >/dev/null 2>&1
rm -f /etc/apt/sources.list.d/immich-ml.sources; rm -rf "$REPO" "$D" "$KIT" "$GNUPGHOME"
apt-get update -qq >/dev/null 2>&1 || true

printf '\nALL PUBLISH TESTS PASSED (%s)\n' "$SUITE"
