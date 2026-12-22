#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upgrade from a previous release, as a user gets it: run as root inside a disposable test
# machine (tests/run-tests.sh --upgrade-from OLD.deb).
#
#   upgrade-test.sh SUITE OLD.deb NEW.deb FACE-IMAGE
#
# 1. publish OLD to a signed file:// repository, install it with apt, change a setting,
#    enable and start the service, let it download the models and answer requests
# 2. publish NEW to the same repository and upgrade with apt
# 3. NEW is installed (build-info names its release), the setting, the enabled state and
#    the model cache are kept, the running service was restarted, predictions work
#    without downloading the models again
# 4. purge leaves nothing
set -euo pipefail
SUITE=$1; OLD=$2; NEW=$3; FACE=$4
PKG=immich-machine-learning; UNIT=$PKG.service
REPO=/srv/apt/immich-ml-upgrade; CACHE=/var/cache/private/$PKG; ENV=/etc/$PKG/machine-learning.env
PY=/usr/lib/$PKG/venv/bin/python
step() { printf '\n--- %s  %s\n' "$(date +%H:%M:%S)" "$*"; }
fail() { echo "FAIL: $*"; journalctl -u "$UNIT" --no-pager -n 40 || true; exit 1; }
ok() { echo "PASS $*"; }
wait_ping() {
  for _ in $(seq 180); do [ "$(curl -fsS -m 3 "http://127.0.0.1:$1/ping" 2>/dev/null)" = pong ] && return 0; sleep 1; done
  fail "the service does not answer /ping on port $1"
}
OLDV=$(dpkg-deb -f "$OLD" Version); NEWV=$(dpkg-deb -f "$NEW" Version)
dpkg --compare-versions "$NEWV" gt "$OLDV" || fail "$NEWV is not newer than $OLDV"

step "install $OLDV from a signed repository ($SUITE)"
export GNUPGHOME=/root/.gnupg-upgrade-test; rm -rf "$GNUPGHOME"; mkdir -m 0700 "$GNUPGHOME"
KIT=$(mktemp -d); cp -a /kit/. "$KIT/"; rm -f "$KIT/config.env"
# a package downloaded from CI or copied around may come without its .sha256 file
for d in "$OLD" "$NEW"; do [ -f "$d.sha256" ] || UNCHECKED=--unchecked; done
"$KIT/publish-immich-ml-deb.sh" --init --repo "$REPO" --url "file://$REPO" --suites "$SUITE" ${UNCHECKED:-} "$OLD" >/dev/null
cp "$REPO/immich-ml-$SUITE.sources" /etc/apt/sources.list.d/immich-ml-upgrade.sources
apt-get update -qq >/dev/null 2>&1
DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$PKG=$OLDV" > /tmp/up-install.log 2>&1 || { cat /tmp/up-install.log; fail "install $OLDV"; }
[ "$(dpkg-query -W -f '${Version}' $PKG)" = "$OLDV" ] || fail "installed version is not $OLDV"
sed -i 's/^IMMICH_PORT=.*/IMMICH_PORT=3005/; s/^MACHINE_LEARNING_MODEL_TTL=.*/MACHINE_LEARNING_MODEL_TTL=600/' "$ENV"
systemctl enable --now $UNIT 2>/dev/null; wait_ping 3005
"$PY" -I /kit/tests/predict-test.py --url http://127.0.0.1:3005 --face-image "$FACE" > /tmp/up-predict1.log 2>&1 \
  || { cat /tmp/up-predict1.log; fail "predictions with $OLDV"; }
downloads=$(journalctl -u $UNIT --no-pager | grep -c Downloading || true)
oldpid=$(systemctl show -p MainPID --value $UNIT)
ok "$OLDV installed, settings changed, enabled, running, models downloaded ($downloads), predictions work"

step "upgrade $OLDV -> $NEWV with apt"
"$KIT/publish-immich-ml-deb.sh" --repo "$REPO" --suites "$SUITE" ${UNCHECKED:-} "$NEW" >/dev/null
apt-get update -qq >/dev/null 2>&1
DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o Dpkg::Options::=--force-confold $PKG > /tmp/up-upgrade.log 2>&1 \
  || { cat /tmp/up-upgrade.log; fail "upgrade"; }
grep -q "Unpacking $PKG ($NEWV) over ($OLDV)" /tmp/up-upgrade.log || { cat /tmp/up-upgrade.log; fail "apt did not upgrade $OLDV to $NEWV"; }
[ "$(dpkg-query -W -f '${Version}' $PKG)" = "$NEWV" ] || fail "installed version is not $NEWV"
want=${NEWV%-*}
grep -qx "IMMICH_VERSION=$want" /usr/lib/$PKG/build-info || fail "build-info does not name $want: $(cat /usr/lib/$PKG/build-info)"
ok "$NEWV installed; build-info: $(grep -E '^IMMICH_(VERSION|SOURCE_REF)=' /usr/lib/$PKG/build-info | paste -sd' ')"

step "after the upgrade"
grep -qx 'IMMICH_PORT=3005' "$ENV" && grep -qx 'MACHINE_LEARNING_MODEL_TTL=600' "$ENV" || fail "changed settings lost"
[ "$(systemctl is-enabled $UNIT)" = enabled ] || fail "enabled state lost"
wait_ping 3005
newpid=$(systemctl show -p MainPID --value $UNIT)
[ "$newpid" != "$oldpid" ] || fail "the running service was not restarted"
[ -d "$CACHE" ] && [ -n "$(ls -A "$CACHE")" ] || fail "model cache lost"
"$PY" -I /kit/tests/predict-test.py --url http://127.0.0.1:3005 --face-image "$FACE" > /tmp/up-predict2.log 2>&1 \
  || { cat /tmp/up-predict2.log; fail "predictions with $NEWV"; }
[ "$(journalctl -u $UNIT --no-pager | grep -c Downloading || true)" = "$downloads" ] || fail "models were downloaded again"
ok "settings, enabled state and model cache kept; service restarted (pid $oldpid -> $newpid); predictions work without new downloads"
grep -E '^PASS' /tmp/up-predict2.log | sed 's/^/     /'

step "purge"
DEBIAN_FRONTEND=noninteractive apt-get purge -y -q $PKG > /tmp/up-purge.log 2>&1 || { cat /tmp/up-purge.log; fail "purge"; }
for p in /usr/lib/$PKG /etc/$PKG "$CACHE" /var/cache/$PKG /etc/systemd/system/multi-user.target.wants/$UNIT; do
  [ ! -e "$p" ] && [ ! -L "$p" ] || fail "left after purge: $p"
done
rm -f /etc/apt/sources.list.d/immich-ml-upgrade.sources; rm -rf "$REPO" "$KIT" "$GNUPGHOME"
apt-get update -qq >/dev/null 2>&1 || true
ok "purged"
printf '\nUPGRADE TEST PASSED (%s, %s -> %s)\n' "$SUITE" "$OLDV" "$NEWV"
