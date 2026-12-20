#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Add immich-machine-learning .deb files to a signed APT repository and re-sign its indexes.
#
#   publish-immich-ml-deb.sh [options] [file.deb ...]
#
# With no .deb it only rebuilds and re-signs the indexes (e.g. after extending the key).
# The package runs on Debian 12 bookworm and 13 trixie alike, so every package goes into
# each suite of --suites; clients name their own release in their .sources file.
#
# Options (defaults from config.env, then from here):
#   --repo DIR       repository root (default /srv/apt/immich-ml); must be owned by root
#   --suites LIST    suites to publish (default "bookworm trixie")
#   --arches LIST    architectures to index (default "amd64 arm64")
#   --url URL        repository URL clients use, written into the .sources files
#                    (default http://<this host's name>/immich-ml)
#   --init           create the repository layout and, unless REPO_KEY is set in config.env,
#                    a passphrase-less signing key (fingerprint saved to config.env)
#   --keep N         keep only the N newest versions per architecture in the pool
#                    (N >= 2, so the previous one stays available for a downgrade)
#   --unchecked      accept a .deb without the .sha256 file a passing build writes
#
# Clients get, from the repository root:
#   immich-ml-<suite>.sources       a deb822 source with the public key embedded
#   immich-ml-archive-keyring.gpg   the public key on its own
#
# Needs: dpkg-dev, apt-utils, gpg, gpgv, xz-utils, python3, sudo (for writing the
# root-owned repository).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
for arg in "$@"; do
  case $arg in -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;; esac
done
[ ! -f "$KIT/config.env" ] || . "$KIT/config.env"
REPO=${REPO:-/srv/apt/immich-ml}; SUITES=${SUITES:-bookworm trixie}; ARCHES=${ARCHES:-amd64 arm64}
URL=${URL:-}; KEY=${REPO_KEY:-}; INIT=0; KEEP=0; UNCHECKED=0; DEBS=()
while [ $# -gt 0 ]; do
  case $1 in
    --repo) REPO=$2; shift 2 ;;
    --suites) SUITES=$2; shift 2 ;;
    --arches) ARCHES=$2; shift 2 ;;
    --url) URL=${2%/}; shift 2 ;;
    --init) INIT=1; shift ;;
    --keep) KEEP=$2; shift 2 ;;
    --unchecked) UNCHECKED=1; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) DEBS+=("$(readlink -f "$1")"); shift ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
PKG=immich-machine-learning
for n in $SUITES $ARCHES; do [[ $n =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid suite/architecture name '$n'"; done
[[ $KEEP =~ ^[0-9]+$ ]] && { [ "$KEEP" = 0 ] || [ "$KEEP" -ge 2 ]; } || die "--keep needs a number of at least 2"
for t in dpkg-scanpackages apt-ftparchive gpg gpgv flock xz python3; do
  command -v "$t" >/dev/null || die "missing $t (apt install dpkg-dev apt-utils gpg gpgv util-linux xz-utils python3)"
done

REPO=$(realpath -m "$REPO")
if [ "$INIT" = 1 ] && [ ! -d "$REPO" ]; then sudo install -d -m 0755 -o root -g root "$REPO"; fi
[ -d "$REPO" ] || die "$REPO does not exist (run with --init)"
[ ! -L "$REPO" ] && [ "$(stat -c %u "$REPO")" = 0 ] && (( (8#$(stat -c %a "$REPO") & 8#022) == 0 )) \
  || die "$REPO must be a directory owned by root that only root can write to"
LOCK=$REPO/.publish.lock
[ -f "$LOCK" ] || sudo install -m 0644 /dev/null "$LOCK"
exec 8<"$LOCK"; flock -n 8 || die "another publish to $REPO is running"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- key
if [ "$INIT" = 1 ] && [ -z "$KEY" ]; then
  uid="immich-machine-learning APT repository ($(date +%F))"
  gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key "$uid" ed25519 sign 5y 2>/dev/null
  KEY=$(gpg --batch --with-colons --list-secret-keys "=$uid" | awk -F: '/^fpr/{print $10; exit}')
  [[ $KEY =~ ^[0-9A-F]{40}$ ]] || die "key generation failed"
  printf '# Repository signing key (written by publish-immich-ml-deb.sh --init)\nREPO_KEY=%s\n' "$KEY" >> "$KIT/config.env"
  echo "generated signing key $KEY (no passphrase, 5 years); saved as REPO_KEY in config.env — back up ~/.gnupg"
fi
[ -n "$KEY" ] || die "no signing key: set REPO_KEY in config.env or run with --init"
gpg --batch --list-secret-keys "$KEY" >/dev/null 2>&1 || die "secret key $KEY is not in this user's keyring"
exp=$(gpg --batch --with-colons --list-keys "$KEY" | awk -F: '$1=="pub"{print $7; exit}')
if [ -n "$exp" ]; then
  days=$(( (exp - $(date +%s)) / 86400 ))
  [ "$days" -gt 0 ] || die "signing key $KEY has expired (gpg --quick-set-expire, then give clients the new key)"
  [ "$days" -gt 180 ] || echo "WARNING: signing key $KEY expires in $days days" >&2
fi
gpg --batch --export "$KEY" > "$WORK/keyring.gpg"
gpg --batch --armor --export "$KEY" > "$WORK/key.asc"

# ---------------------------------------------------------------- packages
ADD=()
for deb in "${DEBS[@]}"; do
  [ -f "$deb" ] || die "$deb: not found"
  dpkg-deb --fsys-tarfile "$deb" >/dev/null 2>&1 || die "$deb is not a complete .deb"
  [ "$(dpkg-deb -f "$deb" Package)" = "$PKG" ] || die "$deb is not a $PKG package"
  ver=$(dpkg-deb -f "$deb" Version); arch=$(dpkg-deb -f "$deb" Architecture)
  [[ $ver =~ ^[0-9][A-Za-z0-9.+~-]*$ ]] || die "$deb: invalid version $ver"
  [[ " $ARCHES " == *" $arch "* ]] || die "$deb: architecture $arch is not in --arches"
  if [ -f "$deb.sha256" ]; then
    [ "$(cut -d' ' -f1 "$deb.sha256")" = "$(sha256sum < "$deb" | cut -d' ' -f1)" ] || die "$deb does not match its .sha256"
  elif [ "$UNCHECKED" = 0 ]; then
    die "$deb has no .sha256 next to it (written by a build whose checks passed); --unchecked to publish anyway"
  fi
  name=${PKG}_${ver}_$arch.deb
  if [ -f "$REPO/pool/main/i/$PKG/$name" ]; then
    cmp -s "$deb" "$REPO/pool/main/i/$PKG/$name" && { echo "already published: $name"; continue; }
    die "$name is already in the pool with other content: build a new Debian revision"
  fi
  ADD+=("$deb")
done

# ---------------------------------------------------------------- pool view and pruning
mkdir -p "$WORK/view/pool/main/i/$PKG"
for f in "$REPO"/pool/main/i/$PKG/*.deb; do [ -e "$f" ] && ln -s "$f" "$WORK/view/pool/main/i/$PKG/"; done
for deb in "${ADD[@]}"; do
  ln -sf "$deb" "$WORK/view/pool/main/i/$PKG/${PKG}_$(dpkg-deb -f "$deb" Version)_$(dpkg-deb -f "$deb" Architecture).deb"
done
PRUNE=()
if [ "$KEEP" -gt 0 ]; then
  for arch in $ARCHES; do
    mapfile -t vers < <(for f in "$WORK"/view/pool/main/i/$PKG/*_"$arch".deb; do [ -e "$f" ] && dpkg-deb -f "$f" Version; done \
      | sort -u | python3 -c '
import functools, subprocess, sys
v = [l.strip() for l in sys.stdin if l.strip()]
c = lambda a, b: 0 if a == b else (-1 if subprocess.run(["dpkg", "--compare-versions", a, "lt", b]).returncode == 0 else 1)
print("\n".join(sorted(v, key=functools.cmp_to_key(c), reverse=True)))')
    for v in "${vers[@]:$KEEP}"; do
      PRUNE+=("${PKG}_${v}_$arch.deb"); rm -f "$WORK/view/pool/main/i/$PKG/${PKG}_${v}_$arch.deb"
    done
  done
fi

# ---------------------------------------------------------------- indexes (off-line, then swapped in)
for suite in $SUITES; do
  D=$WORK/dists/$suite
  for arch in $ARCHES; do
    mkdir -p "$D/main/binary-$arch"
    (cd "$WORK/view" && dpkg-scanpackages --multiversion --arch "$arch" pool/main /dev/null 2>/dev/null) > "$D/main/binary-$arch/Packages"
    gzip -9nc "$D/main/binary-$arch/Packages" > "$D/main/binary-$arch/Packages.gz"
    xz -9c "$D/main/binary-$arch/Packages" > "$D/main/binary-$arch/Packages.xz"
  done
  apt-ftparchive -o APT::FTPArchive::Release::Origin=immich-machine-learning \
    -o APT::FTPArchive::Release::Label=immich-machine-learning -o APT::FTPArchive::Release::Suite="$suite" \
    -o APT::FTPArchive::Release::Codename="$suite" -o APT::FTPArchive::Release::Architectures="$ARCHES" \
    -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Description="Immich machine-learning service for Debian" \
    release "$D" > "$WORK/Release"
  mv "$WORK/Release" "$D/Release"
  gpg --batch --yes --local-user "$KEY!" --digest-algo SHA512 --clearsign -o "$D/InRelease" "$D/Release"
  gpg --batch --yes --local-user "$KEY!" --digest-algo SHA512 --detach-sign --armor -o "$D/Release.gpg" "$D/Release"
  gpgv --keyring "$WORK/keyring.gpg" "$D/InRelease" 2>/dev/null || die "InRelease of $suite does not verify"
  gpgv --keyring "$WORK/keyring.gpg" "$D/Release.gpg" "$D/Release" 2>/dev/null || die "Release.gpg of $suite does not verify"
  awk -v s="$suite" '/^Version:/{v=$2} /^Architecture:/{print s ": " $2 " " v}' "$D"/main/binary-*/Packages | sort -u
done

# client .sources files, key embedded (deb822 Signed-By block)
[ -n "$URL" ] || URL=$(sed -n 's/^URIs: *//p' "$REPO"/immich-ml-*.sources 2>/dev/null | head -1)
[ -n "$URL" ] || URL="http://$(hostname -f 2>/dev/null || hostname)/$(basename "$REPO")"
for suite in $SUITES; do
  { printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: main\nSigned-By:\n' "$URL" "$suite"
    sed -e 's/^$/./' -e 's/^/ /' "$WORK/key.asc"; } > "$WORK/immich-ml-$suite.sources"
done

# ---------------------------------------------------------------- publish: pool first, then indexes
sudo install -d -m 0755 "$REPO/pool/main/i/$PKG" "$REPO/dists"
for deb in "${ADD[@]}"; do
  name=${PKG}_$(dpkg-deb -f "$deb" Version)_$(dpkg-deb -f "$deb" Architecture).deb
  sudo install -m 0644 "$deb" "$REPO/pool/main/i/$PKG/.$name.new"
  sudo mv -f "$REPO/pool/main/i/$PKG/.$name.new" "$REPO/pool/main/i/$PKG/$name"
  echo "added: $name"
done
for suite in $SUITES; do
  # dists/<suite> is a symbolic link to a complete, signed copy; replacing the link is one
  # rename, so a client always reads either the old or the new indexes, never a mixture
  new=.$suite-$(date +%s%N)
  sudo cp -r "$WORK/dists/$suite" "$REPO/dists/$new"
  sudo chown -R root:root "$REPO/dists/$new"; sudo chmod -R u=rwX,go=rX "$REPO/dists/$new"
  [ ! -e "$REPO/dists/$suite" ] || [ -L "$REPO/dists/$suite" ] || die "$REPO/dists/$suite is not a symbolic link"
  sudo ln -sfn "$new" "$REPO/dists/.$suite.link"
  sudo mv -T "$REPO/dists/.$suite.link" "$REPO/dists/$suite"
  for old in "$REPO/dists/.$suite-"*; do [ "$old" = "$REPO/dists/$new" ] || sudo rm -rf "$old"; done
done
for f in "$WORK"/immich-ml-*.sources; do sudo install -m 0644 "$f" "$REPO/$(basename "$f")"; done
sudo install -m 0644 "$WORK/keyring.gpg" "$REPO/immich-ml-archive-keyring.gpg"
for p in "${PRUNE[@]}"; do sudo rm -f "$REPO/pool/main/i/$PKG/$p"; echo "pruned: $p"; done
echo "published $REPO (suites: $SUITES; URL in the .sources files: $URL)"
