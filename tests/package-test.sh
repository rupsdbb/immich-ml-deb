#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Package tests, run as root inside a disposable Debian machine with systemd as PID 1
# (tests/run-tests.sh starts one per suite). The kit is at /kit, the packages at /out.
#
#   package-test.sh SUITE PACKAGE.deb FACE-IMAGE
#
# 1. publish the package to a signed file:// repository and install it from there with apt
# 2. the service is installed but neither enabled nor running; the configuration exists
# 3. start it: it runs as a dynamic user, downloads the models and answers face, CLIP
#    image/text and OCR requests (tests/predict-test.py)
# 4. stop/start: the port closes and opens again; the models stay in the cache
# 5. upgrade in place (a re-versioned copy of the package, published to the same repo):
#    local configuration, enabled state and the model cache survive; a running service
#    is restarted
# 6. purge: nothing of the package is left
set -euo pipefail
SUITE=$1; DEB=$2; FACE=$3
PKG=immich-machine-learning; UNIT=$PKG.service
REPO=/srv/apt/immich-ml; CACHE=/var/cache/private/$PKG
step() { printf '\n--- %s  %s\n' "$(date +%H:%M:%S)" "$*"; }
fail() { echo "FAIL: $*"; journalctl -u "$UNIT" --no-pager -n 60 || true; exit 1; }
ok() { echo "PASS $*"; }
port() { curl -fsS -m 3 "http://127.0.0.1:${1:-3003}/ping" 2>/dev/null; }
wait_ping() {
  for _ in $(seq "${2:-180}"); do [ "$(port "${1:-3003}")" = pong ] && return 0; sleep 1; done
  fail "the service does not answer /ping on port ${1:-3003}"
}
VENV_PY=/usr/lib/$PKG/venv/bin/python

step "publish to a signed repository and install with apt ($SUITE)"
export GNUPGHOME=/root/.gnupg-test; mkdir -p -m 0700 "$GNUPGHOME"
WORKKIT=$(mktemp -d); cp -a /kit/. "$WORKKIT/"; rm -f "$WORKKIT/config.env"
"$WORKKIT/publish-immich-ml-deb.sh" --init --repo "$REPO" --url "file://$REPO" --suites "bookworm trixie" "$DEB"
cp "$REPO/immich-ml-$SUITE.sources" /etc/apt/sources.list.d/
apt-get update -qq 2>&1 | tee /tmp/apt-update.log
! grep -qiE 'NO_PUBKEY|not signed|InRelease.*(invalid|fail)' /tmp/apt-update.log || fail "apt does not trust the repository"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q $PKG > /tmp/install.log 2>&1 || { cat /tmp/install.log; fail "apt install"; }
v=$(dpkg-query -W -f '${Version}' $PKG); ok "installed $PKG $v from $REPO"
apt-cache policy $PKG | sed -n '1,6p'

step "installed state"
[ "$(systemctl is-enabled $UNIT 2>/dev/null || true)" = disabled ] || fail "the unit should be disabled after install, is $(systemctl is-enabled $UNIT)"
systemctl is-active --quiet $UNIT && fail "the service should not be running after install"
[ -f /etc/$PKG/machine-learning.env ] || fail "configuration file missing"
grep -qx /etc/$PKG/machine-learning.env /var/lib/dpkg/info/$PKG.conffiles || fail "configuration is not a conffile"
ok "unit disabled and stopped, configuration installed as conffile"
systemd-analyze verify $UNIT 2>&1 | grep -v 'Unknown key name\|^$' || true
echo "systemd-analyze security: $(systemd-analyze security $UNIT --no-pager 2>/dev/null | tail -1)"

step "start, download models, real predictions"
systemctl start $UNIT
wait_ping 3003 120
ok "service answers /ping"
pid=$(systemctl show -p MainPID --value $UNIT)
user=$(ps -o user= -p "$pid"); uid=$(ps -o uid= -p "$pid" | tr -d ' ')
[ "$uid" != 0 ] || fail "the service runs as root"
ok "service runs as $user (uid $uid), not root"
nsenter -t "$pid" -m findmnt -no OPTIONS --target /usr | tr , '\n' | grep -qx ro || fail "/usr is writable for the service"
ok "/usr is read-only for the service"
listen=$(ss -Hltn 'sport = :3003' | awk '{print $4}' | sort -u | paste -sd' ')
[ "$listen" = 127.0.0.1:3003 ] || fail "by default the service should listen on 127.0.0.1:3003 only, listens on: $listen"
ok "listens on 127.0.0.1:3003 only (default)"
"$VENV_PY" -I /kit/tests/predict-test.py --url http://127.0.0.1:3003 --face-image "$FACE" || fail "predictions"
du -sh "$CACHE" | sed 's/^/model cache: /'
[ -d "$CACHE" ] && [ "$(stat -c %U "$CACHE")" != root ] || fail "model cache missing or owned by root"
journalctl -u $UNIT --no-pager | grep -E 'Downloading|Loading|ERROR|Traceback' | head -20 || true
! journalctl -u $UNIT --no-pager | grep -q Traceback || fail "a traceback in the service log"
downloads=$(journalctl -u $UNIT --no-pager | grep -c Downloading || true)

step "stop / start"
systemctl stop $UNIT
systemctl is-active --quiet $UNIT && fail "still active after stop"
[ -z "$(port)" ] || fail "port 3003 still answers after stop"
ok "stopped, port closed"
systemctl start $UNIT; wait_ping 3003 120
"$VENV_PY" -I /kit/tests/predict-test.py --url http://127.0.0.1:3003 --face-image "$FACE" >/tmp/predict2.log || { cat /tmp/predict2.log; fail "predictions after restart"; }
[ "$(journalctl -u $UNIT --no-pager | grep -c Downloading || true)" = "$downloads" ] || fail "models were downloaded again after a restart"
ok "started again; predictions work from the cached models (no new download)"

step "upgrade in place"
NEWV=$v+upgradetest1
R=$(mktemp -d); dpkg-deb -R "$DEB" "$R/p"
sed -i "s/^Version: .*/Version: $NEWV/" "$R/p/DEBIAN/control"
NEWDEB=/tmp/${PKG}_${NEWV}_$(dpkg --print-architecture).deb
dpkg-deb --root-owner-group -Zxz -z1 --build "$R/p" "$NEWDEB" >/dev/null; rm -rf "$R"
"$WORKKIT/publish-immich-ml-deb.sh" --repo "$REPO" --suites "bookworm trixie" --unchecked "$NEWDEB"
sed -i 's/^IMMICH_PORT=.*/IMMICH_PORT=3004/; s/^IMMICH_HOST=.*/IMMICH_HOST=0.0.0.0/' /etc/$PKG/machine-learning.env
systemctl enable $UNIT 2>/dev/null
systemctl restart $UNIT; wait_ping 3004 120
[ "$(ss -Hltn 'sport = :3004' | awk '{print $4}' | sort -u)" = 0.0.0.0:3004 ] || fail "IMMICH_HOST=0.0.0.0 from the settings file not applied"
ok "IMMICH_HOST/IMMICH_PORT from the settings file applied (0.0.0.0:3004)"
oldpid=$(systemctl show -p MainPID --value $UNIT)
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o Dpkg::Options::=--force-confold $PKG > /tmp/upgrade.log 2>&1 || { cat /tmp/upgrade.log; fail "upgrade"; }
[ "$(dpkg-query -W -f '${Version}' $PKG)" = "$NEWV" ] || fail "not upgraded"
grep -qx 'IMMICH_PORT=3004' /etc/$PKG/machine-learning.env && grep -qx 'IMMICH_HOST=0.0.0.0' /etc/$PKG/machine-learning.env \
  || fail "local configuration lost in the upgrade"
[ "$(systemctl is-enabled $UNIT)" = enabled ] || fail "enabled state lost in the upgrade"
wait_ping 3004 120
newpid=$(systemctl show -p MainPID --value $UNIT)
[ "$newpid" != "$oldpid" ] || fail "the running service was not restarted by the upgrade"
[ -d "$CACHE" ] && [ -n "$(ls -A "$CACHE")" ] || fail "model cache lost in the upgrade"
"$VENV_PY" -I /kit/tests/predict-test.py --url http://127.0.0.1:3004 --face-image "$FACE" >/tmp/predict3.log || { cat /tmp/predict3.log; fail "predictions after upgrade"; }
ok "upgraded $v -> $NEWV: configuration, enabled state and model cache kept; service restarted and working"

step "purge"
DEBIAN_FRONTEND=noninteractive apt-get purge -y -q $PKG > /tmp/purge.log 2>&1 || { cat /tmp/purge.log; fail "purge"; }
systemctl is-active --quiet $UNIT && fail "service still running after purge"
left=()
for p in /usr/lib/$PKG /etc/$PKG /var/cache/$PKG "$CACHE" /usr/lib/systemd/system/$UNIT /lib/systemd/system/$UNIT \
         /etc/systemd/system/multi-user.target.wants/$UNIT /var/lib/systemd/deb-systemd-helper-enabled/$UNIT.dsh-also \
         /usr/share/doc/$PKG; do
  [ ! -e "$p" ] && [ ! -L "$p" ] || left+=("$p")
done
[ ${#left[@]} = 0 ] || fail "left after purge: ${left[*]}"
if dpkg -s $PKG >/dev/null 2>&1; then fail "still installed according to dpkg"; fi
ok "purged: no files, configuration, cache or unit links left"
# leave the machine as it was for the next tests
rm -f /etc/apt/sources.list.d/immich-ml-$SUITE.sources; rm -rf "$REPO" "$WORKKIT" "$GNUPGHOME"
apt-get update -qq >/dev/null 2>&1 || true

printf '\nALL PACKAGE TESTS PASSED (%s, %s)\n' "$SUITE" "$v"
