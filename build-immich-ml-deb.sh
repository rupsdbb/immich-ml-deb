#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build the immich-machine-learning .deb from a reviewed upstream Immich release.
#
#   build-immich-ml-deb.sh [VERSION] [options]
#
# VERSION is an upstream release listed in upstream-reviewed.tsv (default: the newest one).
# Run it as root in a disposable Debian container (build-in-container.sh does that): it
# assembles the service at its final path /usr/lib/immich-machine-learning, because a
# Python venv records its own location, and it installs build tools with apt-get.
#
# Options:
#   --workspace DIR   downloads, sources and output (default ./ws); out/ receives the .deb
#   --revision N      Debian revision (default: the one of the newest packaging/changelog
#                     entry for VERSION)
#   --no-lintian      skip the Lintian check
#
# What goes in, and how it is checked:
#   - Immich's machine-learning/ directory at the release tag; the tag must point at the
#     reviewed commit and uv.lock / pyproject.toml must match the reviewed sha256 values.
#   - The immich-model package from immich-app/ml-models at the commit uv.lock pins
#     (pure Python, used from the checkout).
#   - Python from python-build-standalone, release and sha256 pinned in python.pins.
#   - Every other package exactly as locked in uv.lock (version and sha256), for the CPU
#     extra and no dependency group; wheels only, except antlr4-python3-runtime (locked as
#     a source archive only; pure Python, built with the setuptools/wheel also in uv.lock).
#     watchfiles is left out: uvicorn needs it only for --reload, and the lock has no
#     wheel of it for Python 3.13.
#   - Every bundled distribution must have a reviewed licence in packaging/licenses.tsv.
#
# The finished .deb (plus .sha256, written only after all checks passed) goes to
# <workspace>/out. SOURCE_DATE_EPOCH is the release commit's date unless already set.
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
PKG=immich-machine-learning
PREFIX=/usr/lib/$PKG
WS=$PWD/ws; VERSION=""; REVISION=""; LINTIAN=1
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; shift 2 ;;
    --revision) REVISION=$2; shift 2 ;;
    --no-lintian) LINTIAN=0; shift ;;
    -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) VERSION=$1; shift ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n=== %s  %s\n' "$(date +%H:%M:%S)" "$*"; }
[ "$(id -u)" = 0 ] || die "run as root in a disposable build container (see build-in-container.sh)"
WS=$(realpath -m "$WS")

# ---------------------------------------------------------------- pins
row=$(grep -v '^#' "$KIT/upstream-reviewed.tsv" | awk -F'\t' -v v="$VERSION" 'NF >= 7 && (v == "" || $1 == v)' | tail -n 1)
[ -n "$row" ] || die "release ${VERSION:-?} is not in upstream-reviewed.tsv (review it first)"
IFS=$'\t' read -r VERSION TAG COMMIT MODELS_COMMIT LOCK_SHA PYPROJECT_SHA _ <<<"$row"
# shellcheck source=python.pins
. "$KIT/python.pins"
ARCH=$(dpkg --print-architecture)
case $ARCH in amd64) PY_TRIPLE=x86_64-unknown-linux-gnu ;; arm64) PY_TRIPLE=aarch64-unknown-linux-gnu ;;
  *) die "unsupported architecture $ARCH (amd64 and arm64 only)" ;; esac
PY_SHA_VAR=PY_SHA256_$ARCH; PY_SHA=${!PY_SHA_VAR}
PY_MINOR=${PY_VERSION%.*}

CHANGELOG=$KIT/packaging/changelog
top=$(sed -n '1s/^[a-z0-9.+-]* (\([^)]*\)).*/\1/p' "$CHANGELOG")
if [ -z "$REVISION" ]; then
  [ "${top%-*}" = "$VERSION" ] || die "packaging/changelog has no entry for $VERSION on top (newest is $top); add one"
  REVISION=${top##*-}
fi
DEBVER=$VERSION-$REVISION
[ "$top" = "$DEBVER" ] || die "packaging/changelog's newest entry is $top, not $DEBVER; add an entry first"
echo "building $PKG $DEBVER ($ARCH) from Immich $TAG ($COMMIT), Python $PY_VERSION"

# ---------------------------------------------------------------- tools
step "build tools"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
TOOLS=(ca-certificates curl git dpkg-dev binutils file xz-utils)
[ "$LINTIAN" = 0 ] || TOOLS+=(lintian)
apt-get install -y -qq --no-install-recommends "${TOOLS[@]}" >/dev/null

mkdir -p "$WS"/{dl,wheels,src,out}
SRC=$WS/src

# ---------------------------------------------------------------- upstream source
step "Immich $TAG (machine-learning/)"
if [ ! -d "$SRC/immich-$VERSION/.git" ]; then
  rm -rf "$SRC/immich-$VERSION"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$TAG" --filter=blob:none --sparse \
    https://github.com/immich-app/immich.git "$SRC/immich-$VERSION"
fi
cd "$SRC/immich-$VERSION"
git config --global --add safe.directory '*'
git sparse-checkout set machine-learning
got=$(git rev-parse HEAD)
[ "$got" = "$COMMIT" ] || die "tag $TAG is $got, not the reviewed commit $COMMIT"
git diff --quiet HEAD -- machine-learning || die "the machine-learning checkout has local changes"
ML=$SRC/immich-$VERSION/machine-learning
echo "$LOCK_SHA  $ML/uv.lock" | sha256sum -c --quiet || die "uv.lock differs from the reviewed one"
echo "$PYPROJECT_SHA  $ML/pyproject.toml" | sha256sum -c --quiet || die "pyproject.toml differs from the reviewed one"
grep -q "ml-models.git?rev=$MODELS_COMMIT#$MODELS_COMMIT" "$ML/uv.lock" \
  || die "uv.lock does not pin immich-model to the reviewed ml-models commit $MODELS_COMMIT"
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct "$COMMIT")}
echo "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH ($(date -u -d "@$SOURCE_DATE_EPOCH" +%F))"

step "immich-model (ml-models $MODELS_COMMIT)"
if [ ! -d "$SRC/ml-models/.git" ]; then
  git init -q "$SRC/ml-models"
  git -C "$SRC/ml-models" remote add origin https://github.com/immich-app/ml-models.git
fi
git -C "$SRC/ml-models" cat-file -e "$MODELS_COMMIT^{commit}" 2>/dev/null \
  || git -C "$SRC/ml-models" fetch -q --depth 1 origin "$MODELS_COMMIT"
git -C "$SRC/ml-models" -c advice.detachedHead=false checkout -q --force "$MODELS_COMMIT"
[ "$(git -C "$SRC/ml-models" rev-parse HEAD)" = "$MODELS_COMMIT" ] || die "ml-models checkout is not $MODELS_COMMIT"

# ---------------------------------------------------------------- Python
step "Python $PY_VERSION (python-build-standalone $PY_RELEASE)"
PY_TAR=cpython-$PY_VERSION+$PY_RELEASE-$PY_TRIPLE-install_only_stripped.tar.gz
if ! echo "$PY_SHA  $WS/dl/$PY_TAR" | sha256sum -c --quiet >/dev/null 2>&1; then
  curl -fsSL --retry 5 -o "$WS/dl/$PY_TAR.part" \
    "https://github.com/astral-sh/python-build-standalone/releases/download/$PY_RELEASE/$PY_TAR"
  echo "$PY_SHA  $WS/dl/$PY_TAR.part" | sha256sum -c --quiet || die "$PY_TAR does not match python.pins"
  mv "$WS/dl/$PY_TAR.part" "$WS/dl/$PY_TAR"
fi
# $PREFIX may be a mount point (build-in-container.sh --tree-dir); it must start out empty.
[ -z "$(ls -A "$PREFIX" 2>/dev/null)" ] || die "$PREFIX is not empty: build in a fresh container"
mkdir -p "$PREFIX"
tar -xzf "$WS/dl/$PY_TAR" -C "$PREFIX" --no-same-owner
PY=$PREFIX/python/bin/python$PY_MINOR
[ "$("$PY" -c 'import platform; print(platform.python_version())')" = "$PY_VERSION" ] || die "unexpected Python version"

# ---------------------------------------------------------------- wheels
step "wheels from uv.lock"
"$PY" -I "$KIT/lib/lockwheels.py" resolve "$ML/uv.lock" --root immich-ml --extra cpu \
  --skip immich-model --skip watchfiles --sdist-ok antlr4-python3-runtime > "$WS/wheels-$ARCH.tsv"
"$PY" -I "$KIT/lib/lockwheels.py" resolve "$ML/uv.lock" --only setuptools --only wheel > "$WS/buildtools-$ARCH.tsv"
"$PY" -I "$KIT/lib/lockwheels.py" fetch "$WS/wheels-$ARCH.tsv" --dir "$WS/wheels"
"$PY" -I "$KIT/lib/lockwheels.py" fetch "$WS/buildtools-$ARCH.tsv" --dir "$WS/wheels"
echo "$(wc -l < "$WS/wheels-$ARCH.tsv") packages, all sha256-verified against uv.lock"

# antlr4-python3-runtime has no wheel in the lock: build one from its verified source
# archive with the locked setuptools and wheel, offline, in a throw-away venv.
BUILD_VENV=$(mktemp -d); WHEELS=()
"$PY" -I -m venv --without-pip "$BUILD_VENV/venv"
while IFS=$'\t' read -r _ _ fn _ _; do
  "$PY" -I -m pip --python "$BUILD_VENV/venv/bin/python" install -q --no-index --no-deps --no-compile "$WS/wheels/$fn"
done < "$WS/buildtools-$ARCH.tsv"
while IFS=$'\t' read -r name _ fn _ _; do
  case $fn in
    *.whl) WHEELS+=("$WS/wheels/$fn") ;;
    *.tar.gz)
      echo "building a wheel of $name from $fn (offline, locked build tools)"
      "$PY" -I -m pip --python "$BUILD_VENV/venv/bin/python" wheel -q --no-index --no-deps \
        --no-build-isolation -w "$BUILD_VENV/out" "$WS/wheels/$fn"
      WHEELS+=("$BUILD_VENV"/out/*.whl) ;;
    *) die "unexpected file $fn" ;;
  esac
done < "$WS/wheels-$ARCH.tsv"

# ---------------------------------------------------------------- venv
step "venv $PREFIX/venv"
"$PY" -I -m venv --without-pip "$PREFIX/venv"
"$PY" -I -m pip --python "$PREFIX/venv/bin/python" install -q --no-index --no-deps --no-compile \
  --only-binary :all: --no-warn-script-location "${WHEELS[@]}"
rm -rf "$BUILD_VENV"
# The service code: immich_ml (this release) and immich-model (the pinned ml-models commit,
# which reads models.yaml from the directory above its package, as installed upstream).
mkdir -p "$PREFIX/app"
cp -a "$ML/immich_ml" "$PREFIX/app/"
cp -a "$SRC/ml-models/immich_model" "$SRC/ml-models/models.yaml" "$PREFIX/app/"
# immich-model reads its own version through importlib.metadata: give the checkout the
# distribution metadata an installed wheel would have (name and version from its pyproject)
"$PY" -I - "$SRC/ml-models/pyproject.toml" "$PREFIX/app" "$MODELS_COMMIT" <<'PYEOF'
import os, sys, tomllib
proj = tomllib.load(open(sys.argv[1], "rb"))["project"]
d = os.path.join(sys.argv[2], f"{proj['name']}-{proj['version']}.dist-info")
os.makedirs(d)
with open(os.path.join(d, "METADATA"), "w") as f:
    f.write(f"Metadata-Version: 2.1\nName: {proj['name']}\nVersion: {proj['version']}\n"
            f"Summary: {proj.get('description', '')}\nLicense: AGPL-3.0-only\n"
            f"Project-URL: Source, https://github.com/immich-app/ml-models/tree/{sys.argv[3]}\n")
with open(os.path.join(d, "top_level.txt"), "w") as f:
    f.write("immich_model\n")
PYEOF
find "$PREFIX/app" -name __pycache__ -prune -exec rm -rf {} +
"$PREFIX/venv/bin/python" -I -m pip check 2>/dev/null | grep -v '^No broken requirements' \
  | grep -vE '^(immich-ml|uvicorn) [^ ]+ requires (watchfiles|immich-model)' || true

# Not needed at run time: pip (used above), Tk, IDLE, the test suite, headers, man pages.
rm -rf "$PREFIX"/python/lib/python"$PY_MINOR"/{site-packages/pip*,ensurepip,idlelib,tkinter,turtledemo,test,turtle.py} \
  "$PREFIX"/python/lib/python"$PY_MINOR"/lib-dynload/{_tkinter,_dbm,_gdbm}.* \
  "$PREFIX"/python/lib/{libtcl,libtk,tcl,tk,itcl,thread,Tix}* "$PREFIX"/python/lib/pkgconfig \
  "$PREFIX"/python/include "$PREFIX"/python/share \
  "$PREFIX"/python/bin/{idle3*,pip*,pydoc3*,2to3*,python*-config}
# Build-time files of the interpreter (Makefile, python-config, static library).
rm -rf "$PREFIX"/python/lib/python"$PY_MINOR"/config-"$PY_MINOR"-*
# console scripts are not used (the service runs "python -m"); the python links stay,
# made relative so the tree does not name its own location twice
find "$PREFIX/venv/bin" -type f -delete
for l in "$PREFIX"/venv/bin/python*; do
  [ -L "$l" ] || continue
  t=$(readlink "$l"); [[ $t == /* ]] && ln -sfn "$(realpath --relative-to="$PREFIX/venv/bin" "$t")" "$l"
done
rm -rf "$PREFIX/venv/include" "$PREFIX/venv/.gitignore"
# (direct_url.json would record the build's wheel paths)
find "$PREFIX/venv/lib" -name '*.dist-info' -prune -exec rm -f {}/INSTALLER {}/direct_url.json {}/REQUESTED \;
find "$PREFIX/venv/lib" -path '*.dist-info/RECORD' -exec sed -i -E '/\.dist-info\/(INSTALLER|direct_url\.json|REQUESTED),/d' {} +

# Bytecode: compiled now (the installed tree is read-only to the service), hash-checked so
# the files do not depend on build times.
find "$PREFIX" -name __pycache__ -prune -exec rm -rf {} +
"$PREFIX/venv/bin/python" -I -m compileall -q -j 0 --invalidation-mode checked-hash \
  "$PREFIX/python/lib/python$PY_MINOR" "$PREFIX/venv/lib" "$PREFIX/app" >/dev/null \
  || die "compileall failed"

step "import check"
(
  cd /
  # the service's environment, as the unit sets it (HOME included: a dynamic user has none)
  env -i PATH="$PREFIX/venv/bin:/usr/bin:/bin" PYTHONPATH="$PREFIX/app" HOME=/tmp/ml-cache \
    MACHINE_LEARNING_CACHE_FOLDER=/tmp/ml-cache "$PREFIX/venv/bin/python" -c '
import immich_ml.main, immich_ml.config, onnxruntime, cv2, numpy, PIL, tokenizers, rapidocr, gunicorn, uvloop
import immich_ml.sessions.prepare, importlib.metadata
print("immich-model", importlib.metadata.version("immich_model"))
print("onnxruntime", onnxruntime.__version__, onnxruntime.get_available_providers())
print("numpy", numpy.__version__, "opencv", cv2.__version__, "pillow", PIL.__version__)'
)

# ---------------------------------------------------------------- licences
step "bundled licences"
"$PREFIX/venv/bin/python" -I "$KIT/lib/bundled.py" --site "$PREFIX/venv/lib/python$PY_MINOR/site-packages" \
  --licenses "$KIT/packaging/licenses.tsv" --wheels "$WS/wheels-$ARCH.tsv" \
  --python "$PY_VERSION" --python-release "$PY_RELEASE" --immich "$VERSION" --immich-commit "$COMMIT" \
  --models-commit "$MODELS_COMMIT" --copyright-in "$KIT/packaging/copyright.in" \
  --out-copyright "$WS/copyright" --out-list "$WS/bundled-components.txt" \
  || die "licence review missing (see above): add the packages to packaging/licenses.tsv"

# ---------------------------------------------------------------- staging
step "package $PKG $DEBVER"
ST=$WS/stage-$ARCH
rm -rf "$ST"; mkdir -p "$ST/usr/lib" "$ST/DEBIAN"
# hard links where possible (the build tree is large and is not used after this)
cp -al "$PREFIX" "$ST/usr/lib/" 2>/dev/null || { rm -rf "$ST/usr/lib/$PKG"; cp -a "$PREFIX" "$ST/usr/lib/"; }
install -D -m 0644 "$KIT/packaging/$PKG.service" "$ST/usr/lib/systemd/system/$PKG.service"
install -D -m 0644 "$KIT/packaging/machine-learning.env" "$ST/etc/$PKG/machine-learning.env"
DOC=$ST/usr/share/doc/$PKG
install -D -m 0644 "$KIT/packaging/README.Debian" "$DOC/README.Debian"
install -m 0644 "$WS/copyright" "$DOC/copyright"
install -m 0644 "$WS/bundled-components.txt" "$DOC/bundled-components.txt"
gzip -9nc "$CHANGELOG" > "$DOC/changelog.Debian.gz"
install -D -m 0644 "$KIT/packaging/lintian-overrides" "$ST/usr/share/lintian/overrides/$PKG"
install -m 0755 "$KIT"/packaging/DEBIAN/{postinst,prerm,postrm} "$ST/DEBIAN/"
install -m 0644 "$KIT/packaging/DEBIAN/conffiles" "$ST/DEBIAN/"
# A record of what this build is, for the service log and for bug reports.
printf 'IMMICH_VERSION=%s\nIMMICH_SOURCE_REF=%s\nIMMICH_SOURCE_COMMIT=%s\nPACKAGE_VERSION=%s\nPYTHON_VERSION=%s\n' \
  "$VERSION" "$TAG" "$COMMIT" "$DEBVER" "$PY_VERSION" > "$ST$PREFIX/build-info"

# Run-time libraries from Debian: what the ELF files need and the tree itself does not have.
mapfile -t elves < <(find "$ST$PREFIX" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) -print0 \
  | xargs -0 file -N -F $'\t' | awk -F'\t' '$2 ~ /ELF/ {print $1}' \
  | grep -v '/python/lib/libpython3\.so$')   # the stable-ABI stub: names its library by a literal $ORIGIN path
mapfile -t libdirs < <(printf '%s\n' "${elves[@]}" | xargs -n1 dirname | sort -u)
# (dpkg-shlibdeps reads a debian/control; a minimal one in a scratch directory will do)
SHL=$(mktemp -d); mkdir "$SHL/debian"
printf 'Source: %s\n\nPackage: %s\nArchitecture: any\n' "$PKG" "$PKG" > "$SHL/debian/control"
shl=$(cd "$SHL" && dpkg-shlibdeps -O --ignore-missing-info --warnings=0 "${libdirs[@]/#/-l}" \
  "${elves[@]/#/-e}" 2>"$WS/shlibdeps.log" ) || { cat "$WS/shlibdeps.log"; die "dpkg-shlibdeps failed"; }
rm -rf "$SHL"
DEPENDS=$(sed -n 's/^shlibs:Depends=//p' <<<"$shl")
[ -n "$DEPENDS" ] || die "dpkg-shlibdeps found no dependencies"
echo "Depends from the ELF files: $DEPENDS"

# Permissions: directories 0755, files 0644; executable only the ELF programs (shared
# libraries and scripts inside packages are not run directly).
find "$ST" -path "$ST/DEBIAN" -prune -o -type d -exec chmod 0755 {} +
find "$ST" -path "$ST/DEBIAN" -prune -o -type f -exec chmod 0644 {} +
find "$ST$PREFIX" -type f -print0 | xargs -0 file -N -F $'\t' \
  | awk -F'\t' '$2 ~ /ELF .*(executable|pie executable)/ && $2 !~ /shared object/ {print $1}' \
  | while IFS= read -r f; do chmod 0755 "$f"; done
chmod 0755 "$ST$PREFIX/python/bin/python$PY_MINOR"
find "$ST" -type d -empty -delete
find "$ST" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
# Installed-Size as dpkg-gencontrol counts it (KiB per file, rounded up, plus one per
# directory or link): independent of the build file system, unlike du on directories
SIZE=$(find "$ST" -mindepth 1 -path "$ST/DEBIAN" -prune -o -printf '%y %s\n' \
  | awk '$1 == "f" { n += int(($2 + 1023) / 1024) } $1 != "f" { n += 1 } END { print n }')
sed -e "s/@VERSION@/$DEBVER/; s/@ARCH@/$ARCH/; s/@SIZE@/$SIZE/; s/@DEPENDS@/$DEPENDS/; s/@UPSTREAM@/$VERSION/g" \
  "$KIT/packaging/control.in" > "$ST/DEBIAN/control"
(cd "$ST" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 md5sum) > "$ST/DEBIAN/md5sums"
chmod 0644 "$ST/DEBIAN/md5sums" "$ST/DEBIAN/control"

INC=$WS/out/.incoming; mkdir -p "$INC"
DEB=${PKG}_${DEBVER}_$ARCH.deb
rm -f "$INC/$DEB"
dpkg-deb --root-owner-group -Zxz --build "$ST" "$INC/$DEB" >/dev/null
dpkg-deb --fsys-tarfile "$INC/$DEB" >/dev/null || die "the package just built does not read back completely"
ls -l "$INC/$DEB"

# ---------------------------------------------------------------- Lintian
if [ "$LINTIAN" = 1 ]; then
  step "Lintian ($(lintian --version))"
  rc=0; lintian -I --pedantic --tag-display-limit 0 "$INC/$DEB" > "$INC/$DEB.lintian" 2>&1 || rc=$?
  if [ "$rc" -gt 1 ] && ! grep -qE '^[EWIPXCO]: ' "$INC/$DEB.lintian"; then
    tail -5 "$INC/$DEB.lintian"; die "Lintian did not run (exit $rc)"
  fi
  if grep -qE '^[EW]: ' "$INC/$DEB.lintian"; then
    grep -E '^[EWIP]: ' "$INC/$DEB.lintian" | awk '{print $1, $3}' | sort | uniq -c
    die "Lintian reported errors/warnings (see $INC/$DEB.lintian)"
  fi
  if grep -qE '^[IP]: ' "$INC/$DEB.lintian"; then
    echo "Lintian info/pedantic tags:"; grep -E '^[IP]: ' "$INC/$DEB.lintian" | awk '{print $1, $3}' | sort | uniq -c
  else
    echo "Lintian: clean"
  fi
fi

mv -f "$INC/$DEB" "$WS/out/$DEB"
[ ! -f "$INC/$DEB.lintian" ] || mv -f "$INC/$DEB.lintian" "$WS/out/$DEB.lintian"
(cd "$WS/out" && sha256sum "$DEB" > "$DEB.sha256")
step "done: $WS/out/$DEB"
cat "$WS/out/$DEB.sha256"
