# immich-ml-deb

Builds Immich's machine-learning service (face detection and recognition, CLIP smart
search, OCR) as a native Debian package, `immich-machine-learning`, without Docker, and
publishes it to a signed APT repository. CPU only. The packages run on Debian 12
bookworm and Debian 13 trixie, amd64 and arm64.

Typical use: an Immich server on a small machine with machine learning switched off
locally, pointed at this service on a bigger PC that is started only while Immich's
jobs run.

| | |
|---|---|
| Upstream | [immich-app/immich](https://github.com/immich-app/immich), directory `machine-learning/` |
| Reviewed releases | [`upstream-reviewed.tsv`](upstream-reviewed.tsv) (currently 4.0.1, tag `v4.0.1`, commit `276e3c4d`; 4.0.0 before it) |
| Package version | the upstream version plus a Debian revision: `4.0.1-1` |
| Installed to | `/usr/lib/immich-machine-learning` (app, bundled Python, venv) |
| Service | `immich-machine-learning.service`, port 3003, **not enabled at boot** |
| Settings | `/etc/immich-machine-learning/machine-learning.env` |
| Models | `/var/cache/immich-machine-learning` (downloaded from Hugging Face on first use) |
| Licence of this kit | GPL-3.0-or-later ([`LICENSE`](LICENSE)); Immich itself is AGPL-3.0 |

## Using the package

On the machine that runs the service (as root, or with sudo):

```bash
curl -fsSLo /etc/apt/sources.list.d/immich-ml.sources http://<repo-host>/immich-ml/immich-ml-bookworm.sources
apt update
apt install immich-machine-learning
```

The service listens only on `127.0.0.1` by default. To serve an Immich server on another
machine, set this machine's LAN address in `/etc/immich-machine-learning/machine-learning.env`,
and allow port 3003 only from the Immich server (see **No authentication** below):

```bash
sed -i 's/^IMMICH_HOST=.*/IMMICH_HOST=192.0.2.10/' /etc/immich-machine-learning/machine-learning.env
systemctl start immich-machine-learning
```

Use `immich-ml-trixie.sources` on Debian 13. The `.sources` file carries the
repository's public key in its `Signed-By:` field, so nothing else is needed. To compare
that key's fingerprint with the one the repository owner gave you:

```bash
sed -n 's/^ //; s/^\.$//; /BEGIN PGP/,/END PGP/p' /etc/apt/sources.list.d/immich-ml.sources | gpg --show-keys
```

Then, in Immich: **Administration → Settings → Machine Learning Settings → URL** =
`http://<this machine>:3003`, and run the jobs (Smart Search, Face Detection, OCR) with
**Missing** after new uploads (**All** for the first run over the library).

- **Start/stop on demand:** `systemctl start immich-machine-learning` before the jobs,
  `systemctl stop immich-machine-learning` after. `systemctl enable --now
  immich-machine-learning` runs it at every boot instead. Upgrades keep it enabled or
  disabled, and restart it only if it was running.
- **Same version as the server:** install the immich-machine-learning version equal
  to the Immich server's (4.0.x with 4.0.x). Request formats and models change between
  releases. `apt-mark hold immich-machine-learning` keeps apt from upgrading it ahead
  of the server.
- **No authentication:** anyone who can reach port 3003 can use the service and its
  CPU. That is why it listens only on `127.0.0.1` until `IMMICH_HOST` is set. When you
  open it to the LAN, allow the port only from the Immich server (firewall), prefer the
  LAN address over `0.0.0.0`, and never expose it to the internet. README.Debian has an
  nftables example.
- **Settings:** `/etc/immich-machine-learning/machine-learning.env`: listen address
  (default `127.0.0.1`) and port, `MACHINE_LEARNING_MODEL_REVISION`, `MACHINE_LEARNING_MODEL_TTL` (idle
  unloading, seconds), threads, preloading. Restart the service after changes.

The installed package documents all this in
`/usr/share/doc/immich-machine-learning/README.Debian`.

## How the package is built

### Python: bundled, not Debian's

Upstream requires Python ≥ 3.12 and ships its container image with Python 3.13.
Debian 12's `python3` is 3.11, too old; Debian 13's is 3.13. Building one venv per suite
on Debian's Python would therefore work only on trixie. Instead the package bundles
**CPython 3.13** from [python-build-standalone](https://github.com/astral-sh/python-build-standalone)
(the same minor version as upstream's image), pinned in [`python.pins`](python.pins) by
release and sha256 (checked against the release's `SHA256SUMS`). Because of that:

- one binary package per architecture runs on both bookworm and trixie (it needs only
  glibc ≥ 2.36 and libstdc++ from Debian, computed by `dpkg-shlibdeps`);
- it is built in a **bookworm** container by default, so the wheels chosen (manylinux
  tags) and the computed dependencies fit the older release. `--suite trixie` also
  works;
- the repository puts the same file into its `bookworm` and `trixie` suites;
- the bundled Python and libraries get updates from new builds of this package, not
  from Debian security updates. The service is LAN-only and its only outgoing
  connections are model downloads from Hugging Face (through the bundled Python's
  OpenSSL 3.5). The opencv-python-headless wheel also vendors OpenSSL 1.1.1k for
  FFmpeg's network protocols; the service only decodes images from memory and never
  opens network streams with OpenCV.

Tk/Tcl, IDLE, the test suite, the dbm modules, pip, headers and man pages are removed
from the bundled interpreter.

### Python packages: exactly upstream's lock

[`lib/lockwheels.py`](lib/lockwheels.py) reads upstream's `uv.lock`, the same lock file
upstream's image installs from. It walks the dependencies of `immich-ml` with the `cpu`
extra and no dependency group (no test, lint or dev tools), evaluating the markers for
the bundled interpreter, and picks for each package the wheel that interpreter
supports. Each wheel is downloaded from its locked URL and must match the lock's
sha256. Nothing is resolved anew and nothing is built from source, with these
exceptions, each fixed in the build script:

- **immich-model** comes from git (`immich-app/ml-models`) at the commit `uv.lock` pins.
  It is pure Python and is used from that checkout (`app/immich_model`, `app/models.yaml`),
  with a minimal `.dist-info` (name and version from its `pyproject.toml`), because it
  reads its own version through `importlib.metadata`.
- **antlr4-python3-runtime 4.9.3** (needed by `rapidocr` → `omegaconf`) exists in the
  lock only as a source archive. It is pure Python; its sha256-verified archive is
  built into a wheel offline, with the `setuptools` and `wheel` versions also locked
  in `uv.lock`.
- **watchfiles** is left out. `uvicorn[standard]` pulls it in, but uvicorn uses it only
  for `--reload` (development), and the locked version (0.21.0) has no wheel for
  Python 3.13: it would need a Rust source build.

The `upstream-reviewed.tsv` line for a release pins the tag's commit, the ml-models
commit and the sha256 of `uv.lock` and `pyproject.toml`. The build refuses a release
that is not listed, or whose files differ.

Bytecode is compiled at build time (hash-checked `.pyc`, independent of build time)
because the service's view of `/usr` is read-only. File times are set to
`SOURCE_DATE_EPOCH` (the release commit's date). Builds in a bookworm and a trixie
container give the same files, except now and then a `.pyc` whose marshalled form
depends on reference counts (a known CPython effect, harmless).

### Licences

Every bundled distribution needs a reviewed entry in
[`packaging/licenses.tsv`](packaging/licenses.tsv), or the build stops.
[`lib/bundled.py`](lib/bundled.py) writes `debian/copyright` (one `Files:` paragraph per
distribution, pointing to the licence texts in its `.dist-info`) and
`bundled-components.txt` (name, version, licence, wheel file and sha256).

## Building

Requirements: Docker or Podman, and network access to GitHub and PyPI.

```bash
./build-in-container.sh                      # newest reviewed release, bookworm container, ./ws
./build-in-container.sh 4.0.1 --suite trixie --workspace /big/disk/ws --tree-dir /big/disk/tree
```

It runs [`build-immich-ml-deb.sh`](build-immich-ml-deb.sh) as root in a throw-away
`debian:<suite>` container, for the machine's architecture. The result is
`<workspace>/out/immich-machine-learning_<version>_<arch>.deb` with a `.sha256` file and
the Lintian report. The `.sha256` file is written only once every check has passed
(import test of the service, licence review, Lintian with no errors or warnings).
Downloads (Python, wheels, git sources) stay in the workspace and are re-verified on
every build.

`--tree-dir` puts the build tree (about 1 GB) on another disk; `APT_SOURCES` /
`APT_CONF` mount an apt mirror / apt options into the container; `ENGINE` /
`ENGINE_OPTS` choose Docker or Podman and its options (for example `--root`).

For arm64, build on an arm64 machine (or let the CI do it).

## Publishing

```bash
./publish-immich-ml-deb.sh --init --url http://<repo-host>/immich-ml ws/out/immich-machine-learning_4.0.1-1_amd64.deb
```

Creates `/srv/apt/immich-ml` (root-owned) with the suites `bookworm` and `trixie`. On
first use it makes a passphrase-less ed25519 signing key (5 years), whose fingerprint
goes to `config.env` (not in git). Back up `~/.gnupg`. Later runs add packages and
re-sign: `./publish-immich-ml-deb.sh <file.deb>...`; `--keep N` prunes old versions.
Serve the directory with any web server, e.g. `python3 -m http.server 8080 --directory /srv/apt`.

Safety: a package is accepted only with the `.sha256` file of a passing build. The
indexes are built and signed off-line and verified with `gpgv`. Each suite is swapped
in with one rename, so clients never see a half-written repository. Only one publish
runs at a time.

## Tests

```bash
tests/run-tests.sh ws/out/immich-machine-learning_4.0.1-1_amd64.deb
```

For bookworm and trixie, each in a fresh systemd container:

1. Lintian of that release (no errors or warnings);
2. publish to a signed `file://` repository and `apt install` from it;
3. installed but disabled and stopped; configuration installed as a conffile;
4. start: runs as a dynamic (non-root) user with a read-only `/usr`; downloads the
   models; answers real requests in the Immich 4.0 server's format: face detection and
   recognition (buffalo_l) on a portrait photo, CLIP image and text embeddings
   (ViT-B-32__openai: the photo must be closer to a matching text than to an unrelated
   one), and OCR (PP-OCRv5_mobile) of rendered text ([`tests/predict-test.py`](tests/predict-test.py));
5. stop/start: the port closes and reopens, and the cached models are used without a
   new download;
6. upgrade in place to a re-versioned copy, from the repository: local configuration,
   enabled state and model cache are kept, and the running service is restarted;
7. purge: no files, configuration, cache or unit links are left.

With `--upgrade-from <previous release>.deb` the run also tests the real upgrade with apt
([`tests/upgrade-test.sh`](tests/upgrade-test.sh)): the earlier release installed, configured,
enabled and running with its models, then the new one from the same signed repository.
The settings, the enabled state and the model cache must be kept, the service restarted,
and predictions must work without downloading the models again.

The test photo is a public-domain portrait from Wikimedia Commons, downloaded at test
time and pinned by sha256.

## CI

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) builds and tests on amd64 and
arm64 GitHub runners (bookworm build container, tests on bookworm and trixie) for pushes,
pull requests and weekly, and keeps the built packages as workflow artifacts for 7 days.
A daily job runs the release watch (see below).

## A new upstream release

```bash
./watch-immich-ml-releases.sh
```

It looks up Immich's stable releases (from the tags of upstream's git repository; a small
partial clone is kept in `~/.cache/immich-ml-watch`) and compares `machine-learning/` of
each release newer than the last reviewed one with that reviewed release. Its report:

- the service code changes and the release's machine-learning commits;
- runtime dependency changes in `uv.lock` (the `cpu` extra, no dependency groups):
  added, removed and updated packages, each checked for a wheel the bundled Python can
  use on amd64 and arm64 with bookworm's glibc, and for a reviewed licence;
- a different Python version (`.python-version`, `requires-python`, the Python of
  upstream's image) than `python.pins`, and a new ml-models commit for immich-model;
- upstream `Dockerfile` changes other than base-image digests, and new, removed or
  changed settings (`MACHINE_LEARNING_*`) in `immich_ml/config.py`.

The verdict per release:

| Verdict | Meaning |
|---|---|
| `ROUTINE` | code and version numbers only |
| `REVIEW` | dependency or Dockerfile changes the kit most likely handles; read them first |
| `KIT-CHANGE` | the kit must be adapted first (another Python, a package without a usable wheel, a licence to review, …); the build would refuse or break |

After reading the report, `--accept <version>` adds the release's line to
`upstream-reviewed.tsv` (tag commit, ml-models commit, `uv.lock` and `pyproject.toml`
sha256) and a changelog entry `<version>-1` (read and edit it); it refuses a
`KIT-CHANGE` release. Then build, test (with `--upgrade-from` the previous package),
publish, and upgrade the service together with the Immich server.

Exit status: 0 nothing new, 10 a release to accept, 20 kit changes needed. The CI
workflow runs the watch daily and fails on purpose when there is a new release, so GitHub
sends its notification of a failed scheduled run.

## Layout

```
build-in-container.sh      build in a throw-away Debian container
build-immich-ml-deb.sh     the build (runs as root in that container)
publish-immich-ml-deb.sh   signed APT repository
upstream-reviewed.tsv      reviewed upstream releases and their pins
python.pins                bundled Python: release and sha256 per architecture
watch-immich-ml-releases.sh  new upstream releases: what changed, verdict, review line
lib/watch.py               the analysis behind it
lib/lockwheels.py          wheels from uv.lock, hash-verified
lib/bundled.py             debian/copyright and the list of bundled components
packaging/                 unit, settings, maintainer scripts, control, changelog,
                           copyright template, licence review, Lintian overrides
tests/                     container tests (run-tests.sh, publish-test.sh, package-test.sh,
                           upgrade-test.sh, predict-test.py)
```
