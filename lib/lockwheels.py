#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Pick, from upstream's uv.lock, the exact wheels the CPU service needs on this machine.

    lockwheels.py resolve LOCK --root NAME --extra cpu [--skip NAME ...] > wheels.tsv
    lockwheels.py fetch wheels.tsv --dir CACHE

`resolve` walks the dependency graph recorded in the lock, starting at the project NAME
with the given extras and without any dependency group (no dev/test/lint tools). Markers
are evaluated for the interpreter running this script, so run it with the bundled Python
on the target architecture. For every package it chooses the most specific wheel this
interpreter supports (packaging.tags order, the same order pip uses) and prints one line:
    name  version  wheel-filename  url  sha256
Nothing is resolved anew: a package whose locked version has no compatible wheel is an
error (no source builds), as is a package whose source is not the PyPI registry (except
those named with --skip, which the build installs from a pinned git commit instead).

`fetch` downloads each wheel from its locked URL into CACHE (kept between builds) and
checks it against the locked sha256; a cached file is re-checked, never trusted.
"""
import argparse
import hashlib
import os
import sys
import tempfile
import tomllib
import urllib.request

try:
    from packaging.markers import Marker
    from packaging.tags import sys_tags
    from packaging.utils import canonicalize_name, parse_wheel_filename
except ImportError:  # pip vendors packaging; the bundled Python ships pip
    from pip._vendor.packaging.markers import Marker
    from pip._vendor.packaging.tags import sys_tags
    from pip._vendor.packaging.utils import canonicalize_name, parse_wheel_filename

PYPI = "https://pypi.org/simple"


def die(msg):
    print(f"lockwheels: {msg}", file=sys.stderr)
    sys.exit(1)


def marker_ok(marker, extras=()):
    if not marker:
        return True
    m = Marker(marker)
    if not extras:
        return m.evaluate({"extra": ""})
    return any(m.evaluate({"extra": e}) for e in extras)


def resolve(args):
    with open(args.lock, "rb") as f:
        lock = tomllib.load(f)
    if lock.get("version") != 1:
        die(f"unsupported uv.lock version {lock.get('version')!r}")
    pkgs = {}
    for p in lock["package"]:
        pkgs.setdefault(canonicalize_name(p["name"]), []).append(p)
    skip = {canonicalize_name(s) for s in args.skip}
    sdist_ok = {canonicalize_name(s) for s in args.sdist_ok}
    tags = {t: i for i, t in enumerate(sys_tags())}

    def lookup(name, version=None):
        cands = pkgs.get(name, [])
        if version:
            cands = [p for p in cands if p["version"] == version]
        if len(cands) != 1:
            # several versions of one package: uv records the marker-split ones with
            # "resolution-markers"; take the one whose markers hold here
            cands = [p for p in cands if any(marker_ok(m) for m in p.get("resolution-markers", [""]))]
        if len(cands) != 1:
            die(f"cannot pick one locked entry for {name} {version or ''} ({len(cands)} candidates)")
        return cands[0]

    root = canonicalize_name(args.root) if args.root else None
    seen = {}   # name -> set of extras activated
    order = []
    todo = [(root, None, tuple(args.extra))] if root else []
    for name in args.only:  # single packages, without their dependencies
        order.append(lookup(canonicalize_name(name)))
    while todo:
        name, version, extras = todo.pop()
        p = lookup(name, version)
        key = canonicalize_name(p["name"])
        done = seen.get(key)
        new_extras = set(extras) - (done or set())
        if done is not None and not new_extras:
            continue
        first = done is None
        seen[key] = (done or set()) | set(extras)
        if first:
            order.append(p)
        deps = list(p.get("dependencies", [])) if first else []
        for e in new_extras:
            deps += p.get("optional-dependencies", {}).get(e, [])
        for d in deps:
            if marker_ok(d.get("marker")):
                todo.append((canonicalize_name(d["name"]), d.get("version"), tuple(d.get("extra", []))))

    out = []
    for p in sorted(order, key=lambda p: canonicalize_name(p["name"])):
        name = canonicalize_name(p["name"])
        if name == root:
            continue
        if name in skip:
            print(f"lockwheels: {name} {p['version']}: skipped (installed separately)", file=sys.stderr)
            continue
        if p.get("source", {}).get("registry") != PYPI:
            die(f"{name} {p['version']}: source {p.get('source')} is not {PYPI}")
        best = None
        for w in p.get("wheels", []):
            fn = w["url"].rsplit("/", 1)[1]
            _, _, _, wtags = parse_wheel_filename(fn)
            rank = min((tags[t] for t in wtags if t in tags), default=None)
            if rank is not None and (best is None or rank < best[0]):
                best = (rank, fn, w)
        if best is None and name in sdist_ok and "sdist" in p:
            w = p["sdist"]
            best = (None, w["url"].rsplit("/", 1)[1], w)
        if best is None:
            die(f"{name} {p['version']}: no locked wheel fits this interpreter/platform (no source builds)")
        _, fn, w = best
        algo, _, digest = w["hash"].partition(":")
        if algo != "sha256" or len(digest) != 64:
            die(f"{fn}: unexpected hash {w['hash']}")
        if not w["url"].startswith("https://files.pythonhosted.org/"):
            die(f"{fn}: unexpected URL {w['url']}")
        out.append((name, p["version"], fn, w["url"], digest))
    for row in out:
        print("\t".join(row))


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch(args):
    os.makedirs(args.dir, exist_ok=True)
    for line in open(args.list):
        name, version, fn, url, digest = line.rstrip("\n").split("\t")
        dest = os.path.join(args.dir, fn)
        if os.path.exists(dest):
            if sha256(dest) == digest:
                continue
            print(f"lockwheels: cached {fn} does not match the lock; downloading again", file=sys.stderr)
            os.unlink(dest)
        print(f"lockwheels: downloading {fn}", file=sys.stderr)
        fd, tmp = tempfile.mkstemp(dir=args.dir, prefix=".part-")
        try:
            for attempt in range(5):
                try:
                    with urllib.request.urlopen(url, timeout=60) as r, os.fdopen(os.dup(fd), "wb") as f:
                        f.seek(0)
                        f.truncate()
                        while chunk := r.read(1 << 20):
                            f.write(chunk)
                    break
                except OSError as e:
                    if attempt == 4:
                        raise
                    print(f"lockwheels: {fn}: {e}; retrying", file=sys.stderr)
            got = sha256(tmp)
            if got != digest:
                die(f"{fn}: sha256 {got} does not match the lock ({digest})")
            os.chmod(tmp, 0o644)
            os.replace(tmp, dest)
        finally:
            os.close(fd)
            if os.path.exists(tmp):
                os.unlink(tmp)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("resolve")
    r.add_argument("lock")
    r.add_argument("--root")
    r.add_argument("--only", action="append", default=[])
    r.add_argument("--sdist-ok", action="append", default=[])
    r.add_argument("--extra", action="append", default=[])
    r.add_argument("--skip", action="append", default=[])
    f = sub.add_parser("fetch")
    f.add_argument("list")
    f.add_argument("--dir", required=True)
    args = ap.parse_args()
    resolve(args) if args.cmd == "resolve" else fetch(args)


if __name__ == "__main__":
    main()
