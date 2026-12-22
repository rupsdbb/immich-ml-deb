#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Watch upstream Immich releases and tell what a new one means for this kit.

Run by watch-immich-ml-releases.sh (see its --help). Compares upstream's machine-learning/
directory between the newest reviewed release (upstream-reviewed.tsv) and each newer
release, and reports:

  - code changes (files, lines) and new settings in immich_ml/config.py
  - dependency changes in uv.lock for the runtime closure (the cpu extra, no dependency
    groups): added, removed and updated packages, whether each one has a wheel the
    bundled Python 3.13 can use on amd64 and arm64 with bookworm's glibc, and whether
    its licence still needs a review (packaging/licenses.tsv)
  - changes of the Python version (.python-version, requires-python, the Python of
    upstream's image) against python.pins, and of the ml-models commit (immich-model)
  - changes of upstream's Dockerfile (system libraries, environment, start command)

Each release gets a verdict:
  ROUTINE      nothing but code and version changes: add the review line, build, test
  REVIEW       dependency or Dockerfile changes the kit probably handles as it is, but a
               person should read them first
  KIT-CHANGE   the kit must be adapted first (new Python, a package without a usable
               wheel, a licence to review, ...): the build would refuse or break

Nothing is built. --accept VERSION writes the review line and a changelog entry for a
ROUTINE or REVIEW release, after you have read its report.
"""
import argparse
import datetime
import email.utils
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
import urllib.request

REPO = "https://github.com/immich-app/immich.git"
API = "https://api.github.com/repos/immich-app/immich"
ML = "machine-learning"
# platforms the package is built for, with bookworm's glibc as the floor
ARCHES = {"amd64": "x86_64", "arm64": "aarch64"}
GLIBC = (2, 36)
PY = (3, 13)


def die(msg, code=1):
    print(f"watch: {msg}", file=sys.stderr)
    sys.exit(code)


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def vtuple(v):
    return tuple(int(x) for x in re.findall(r"\d+", v))


# ------------------------------------------------------------------ git (partial clone)

class Upstream:
    def __init__(self, cache):
        self.git_dir = os.path.join(cache, "immich.git")
        if not os.path.isdir(self.git_dir):
            os.makedirs(cache, exist_ok=True)
            self.git("init", "-q", "--bare", self.git_dir, bare=False)
            self.git("remote", "add", "origin", REPO)
            self.git("config", "remote.origin.promisor", "true")
            self.git("config", "remote.origin.partialclonefilter", "blob:none")
            # lets git fetch file contents on demand (a partial clone set up by hand)
            self.git("config", "core.repositoryformatversion", "1")
            self.git("config", "extensions.partialClone", "origin")

    def git(self, *args, bare=True, text=True):
        cmd = ["git"] + (["--git-dir", self.git_dir] if bare else []) + list(args)
        r = subprocess.run(cmd, capture_output=True, text=text)
        if r.returncode != 0:
            die(f"git {' '.join(args[:3])}: {r.stderr.strip()[:300]}")
        return r.stdout

    def stable_tags(self, include_rc):
        out = subprocess.run(["git", "ls-remote", "--tags", "--refs", REPO, "v*"],
                             capture_output=True, text=True, timeout=120)
        if out.returncode != 0:
            die(f"git ls-remote: {out.stderr.strip()[:200]}")
        tags = {}
        for line in out.stdout.splitlines():
            sha, ref = line.split("\t")
            tag = ref.rsplit("/", 1)[1]
            m = re.fullmatch(r"v(\d+\.\d+\.\d+)(-rc\.\d+)?", tag)
            if m and (include_rc or not m.group(2)):
                tags[tag] = sha
        return tags

    def fetch(self, tag):
        self.git("fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", f"refs/tags/{tag}:refs/tags/{tag}")
        return self.git("rev-parse", f"{tag}^{{commit}}").strip()

    def show(self, commit, path, binary=False):
        r = subprocess.run(["git", "--git-dir", self.git_dir, "show", f"{commit}:{path}"], capture_output=True)
        if r.returncode != 0:
            return None
        return r.stdout if binary else r.stdout.decode()

    def diff(self, a, b, *opts, path=ML):
        return self.git("diff", *opts, a, b, "--", path)


# ------------------------------------------------------------------ uv.lock

def lock_packages(text):
    lock = tomllib.loads(text)
    pkgs = {}
    for p in lock.get("package", []):
        pkgs.setdefault(norm(p["name"]), []).append(p)
    return pkgs


def runtime_closure(pkgs, skip):
    """Packages reachable from immich-ml with the cpu extra; markers are not evaluated
    (a superset of what any platform installs)."""
    seen, todo = set(), [("immich-ml", ("cpu",))]
    while todo:
        name, extras = todo.pop()
        for p in pkgs.get(name, []):
            deps = list(p.get("dependencies", []))
            for e in extras:
                deps += p.get("optional-dependencies", {}).get(e, [])
            for d in deps:
                n = norm(d["name"])
                if n in skip or n == "immich-ml":
                    continue
                key = (n, tuple(d.get("extra", [])))
                if key not in seen:
                    seen.add(key)
                    todo.append((n, tuple(d.get("extra", []))))
    return {n for n, _ in seen}


def wheel_ok(fn, arch):
    """Can the bundled CPython 3.13 on this architecture, with glibc 2.36, use this wheel?"""
    m = re.fullmatch(r"(.+?)-([^-]+)(-\d[^-]*)?-([^-]+)-([^-]+)-([^-]+)\.whl", fn)
    if not m:
        return False
    pys, abis, plats = m.group(4).split("."), m.group(5).split("."), m.group(6).split(".")
    py_ok = False
    for py in pys:
        if py in ("py3", "py2.py3") or py.startswith("py3"):
            py_ok = True
        elif mm := re.fullmatch(r"cp3(\d+)", py):
            minor = int(mm.group(1))
            if minor == PY[1] or ("abi3" in abis and minor <= PY[1]):
                py_ok = True
    if not py_ok:
        return False
    for plat in plats:
        if plat == "any":
            return True
        if plat.startswith("musllinux") or not plat.endswith(arch):
            continue
        if plat.startswith("manylinux1") or plat.startswith("manylinux2010") or plat.startswith("manylinux2014"):
            return True
        if mm := re.fullmatch(r"manylinux_(\d+)_(\d+)_" + arch, plat):
            if (int(mm.group(1)), int(mm.group(2))) <= GLIBC:
                return True
        if plat == f"linux_{arch}":
            return False
    return False


def wheel_status(entry):
    wheels = [w["url"].rsplit("/", 1)[1] for w in entry.get("wheels", [])]
    return {deb: any(wheel_ok(w, arch) for w in wheels) for deb, arch in ARCHES.items()}


# ------------------------------------------------------------------ the kit

class Kit:
    def __init__(self, path):
        self.path = path
        self.reviewed = []
        for line in open(os.path.join(path, "upstream-reviewed.tsv")):
            if line.startswith("#") or not line.strip():
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) >= 7:
                self.reviewed.append(dict(version=f[0], tag=f[1], commit=f[2], models=f[3],
                                          lock=f[4], pyproject=f[5], date=f[6]))
        if not self.reviewed:
            die("upstream-reviewed.tsv lists no release")
        self.reviewed.sort(key=lambda r: vtuple(r["version"]))
        self.licenses = set()
        for line in open(os.path.join(path, "packaging", "licenses.tsv")):
            if not line.startswith("#") and line.strip():
                self.licenses.add(norm(line.split("\t")[0]))
        build = open(os.path.join(path, "build-immich-ml-deb.sh")).read()
        self.skip = {norm(s) for s in re.findall(r"--skip (\S+)", build)}
        self.sdist_ok = {norm(s) for s in re.findall(r"--sdist-ok (\S+)", build)}
        pins = open(os.path.join(path, "python.pins")).read()
        m = re.search(r"^PY_VERSION=(\d+)\.(\d+)", pins, re.M)
        self.py = (int(m.group(1)), int(m.group(2))) if m else PY

    def find(self, version):
        for r in self.reviewed:
            if r["version"] == version:
                return r
        die(f"{version} is not in upstream-reviewed.tsv")


# ------------------------------------------------------------------ analysis

def image_python(dockerfile):
    """Python minor version of upstream's CPU image (its prod-cpu stage)."""
    if not dockerfile:
        return None
    m = re.search(r"FROM python:(\d+)\.(\d+)\S*\s+AS prod-cpu", dockerfile)
    return (int(m.group(1)), int(m.group(2))) if m else None


def analyse(up, kit, old, new_tag, new_commit):
    a = dict(version=new_tag[1:], tag=new_tag, commit=new_commit, findings=[], level="ROUTINE")

    def note(level, text):
        a["findings"].append((level, text))
        order = ["ROUTINE", "REVIEW", "KIT-CHANGE"]
        if order.index(level) > order.index(a["level"]):
            a["level"] = level

    oc, nc = old["commit"], new_commit
    status = up.diff(oc, nc, "--name-status").splitlines()
    numstat = {l.split("\t")[2]: l.split("\t")[:2] for l in up.diff(oc, nc, "--numstat").splitlines()}
    a["files"] = [(s.split("\t")[0], s.split("\t")[-1], numstat.get(s.split("\t")[-1], ["?", "?"])) for s in status]

    lock_new = up.show(nc, f"{ML}/uv.lock", binary=True)
    pyproject_new = up.show(nc, f"{ML}/pyproject.toml", binary=True)
    if lock_new is None or pyproject_new is None:
        note("KIT-CHANGE", "machine-learning/uv.lock or pyproject.toml is missing: upstream changed its layout")
        return a
    a["lock_sha"] = hashlib.sha256(lock_new).hexdigest()
    a["pyproject_sha"] = hashlib.sha256(pyproject_new).hexdigest()
    lock_old_text = up.show(oc, f"{ML}/uv.lock")
    lock_new_text = lock_new.decode()

    # immich-model (ml-models) pin
    revs = set(re.findall(r"ml-models\.git\?rev=([0-9a-f]{40})", lock_new_text))
    a["models"] = revs.pop() if len(revs) == 1 else None
    if a["models"] is None:
        note("KIT-CHANGE", "uv.lock does not pin exactly one ml-models commit for immich-model")
    elif a["models"] != old["models"]:
        note("REVIEW", f"immich-model moves to ml-models commit {a['models'][:12]} (was {old['models'][:12]}): "
                       "check that it stays pure Python and torch-free; the build uses the new pin")

    # Python
    pyver = (up.show(nc, f"{ML}/.python-version") or "").strip()
    req_old = re.search(r'requires-python\s*=\s*"([^"]+)"', up.show(oc, f"{ML}/pyproject.toml") or "")
    req_new = re.search(r'requires-python\s*=\s*"([^"]+)"', pyproject_new.decode())
    if req_old and req_new and req_old.group(1) != req_new.group(1):
        note("REVIEW", f"requires-python changes: {req_old.group(1)} -> {req_new.group(1)}")
    img = image_python(up.show(nc, f"{ML}/Dockerfile"))
    for what, ver in ((".python-version", tuple(int(x) for x in pyver.split(".")[:2]) if re.fullmatch(r"\d+\.\d+(\.\d+)?", pyver) else None),
                      ("upstream's CPU image", img)):
        if ver and ver != kit.py:
            note("KIT-CHANGE", f"{what} uses Python {ver[0]}.{ver[1]}, the kit bundles {kit.py[0]}.{kit.py[1]} "
                               "(python.pins): move to a python-build-standalone build of that version")

    # dependencies
    po, pn = lock_packages(lock_old_text), lock_packages(lock_new_text)
    co, cn = runtime_closure(po, kit.skip), runtime_closure(pn, kit.skip)
    vers = lambda pk, n: sorted({p["version"] for p in pk.get(n, [])}, key=vtuple)
    changes = []
    for n in sorted(co | cn):
        before, after = vers(po, n) if n in co else [], vers(pn, n) if n in cn else []
        if before == after:
            continue
        changes.append((n, before, after))
        if not after:
            note("REVIEW", f"dependency removed: {n} {'/'.join(before)} (its licences.tsv line can go)")
            continue
        for p in pn[n]:
            if p.get("source", {}).get("git"):
                if n not in kit.skip:
                    note("KIT-CHANGE", f"{n} comes from git ({p['source']['git'][:60]}): the build installs only PyPI wheels")
                continue
            ws = wheel_status(p)
            missing = [d for d, ok in ws.items() if not ok]
            if missing and n in kit.sdist_ok:
                note("REVIEW", f"{n} {p['version']}: still no wheel for {', '.join(missing)} (built from its locked source archive, as before)")
            elif missing:
                note("KIT-CHANGE", f"{n} {p['version']}: no wheel for Python {PY[0]}.{PY[1]} on {', '.join(missing)} "
                                   f"with glibc <= {GLIBC[0]}.{GLIBC[1]}: the build would stop")
        if not before:
            note("REVIEW", f"new dependency {n} {'/'.join(after)}: read what it is and why upstream added it")
        if n not in kit.licenses:
            note("KIT-CHANGE", f"{n} has no reviewed licence in packaging/licenses.tsv: the build would stop")
    a["deps"] = changes
    updated = [c for c in changes if c[1] and c[2]]
    if updated:
        note("REVIEW", f"{len(updated)} dependency update(s), listed above: wheels for amd64 and arm64 and "
                       "licences checked (problems are listed separately)")

    # upstream's Dockerfile and other files outside the service code
    df = up.diff(oc, nc, "-U2", path=f"{ML}/Dockerfile") if any(f[1].endswith("Dockerfile") for f in a["files"]) else ""
    a["dockerfile_diff"] = ""
    if df:
        strip = lambda t: re.sub(r"@sha256:[0-9a-f]{64}", "", t or "")
        if strip(up.show(oc, f"{ML}/Dockerfile")) == strip(up.show(nc, f"{ML}/Dockerfile")):
            note("ROUTINE", "upstream's Dockerfile: only base image digests updated")
        else:
            a["dockerfile_diff"] = df
            note("REVIEW", "upstream's Dockerfile changed (image, system libraries, environment, start command): read the diff")
    for st, path, _ in a["files"]:
        rel = path[len(ML) + 1:]
        if rel.startswith("immich_ml/") or rel in ("uv.lock", "pyproject.toml", "test_main.py", "Dockerfile", "conftest.py"):
            continue
        if rel.startswith(("ann/", "scripts/", "mise.", ".")) or rel.endswith((".md", ".json", ".toml", ".py")):
            note("ROUTINE", f"also changed: {rel} (not used by this package)")
        else:
            note("REVIEW", f"also changed: {rel}")

    # settings (MACHINE_LEARNING_*) in immich_ml/config.py: new, removed, changed defaults
    so, sn = settings(up.show(oc, f"{ML}/immich_ml/config.py")), settings(up.show(nc, f"{ML}/immich_ml/config.py"))
    env = lambda k: f"MACHINE_LEARNING_{k.upper()}"
    if new_keys := sorted(set(sn) - set(so)):
        note("REVIEW", "new settings: " + ", ".join(f"{env(k)} (default {sn[k]})" for k in new_keys) +
                       ": document them in machine-learning.env if useful")
    if gone := sorted(set(so) - set(sn)):
        note("REVIEW", "settings removed: " + ", ".join(env(k) for k in gone) +
                       ": drop them from machine-learning.env and README.Debian")
    if changed := sorted(k for k in set(so) & set(sn) if so[k] != sn[k]):
        note("REVIEW", "changed defaults: " + ", ".join(f"{env(k)} {so[k]} -> {sn[k]}" for k in changed))
    if a["level"] == "ROUTINE" and not a["findings"]:
        note("ROUTINE", "only the service code and version numbers changed")
    return a


def settings(config_py):
    """name -> default of the fields of upstream's Settings class (env prefix MACHINE_LEARNING_)."""
    out = {}
    if not config_py or "class Settings(" not in config_py:
        return out
    body = config_py.split("class Settings(", 1)[1]
    for line in body.splitlines()[1:]:
        if line and not line.startswith((" ", "\t")):
            break  # end of the class
        if m := re.fullmatch(r"    (\w+):\s*[^=]+?=\s*(.+?)\s*(#.*)?", line):
            if m.group(1) != "model_config":
                out[m.group(1)] = m.group(2)
    return out


def ml_commits(old_tag, new_tag):
    """Subjects of the release's machine-learning commits (conventional-commit scope ml)."""
    try:
        with urllib.request.urlopen(f"{API}/compare/{old_tag}...{new_tag}", timeout=60) as r:
            d = json.load(r)
    except OSError:
        return None
    out = []
    for c in d.get("commits", []):
        subject = c["commit"]["message"].splitlines()[0]
        if re.search(r"\((ml|machine[- ]learning)\)", subject, re.I):
            out.append(subject)
    return out


# ------------------------------------------------------------------ output

def report(a, old, commits):
    print(f"\n=== Immich {a['version']} (tag {a['tag']}, commit {a['commit'][:12]}) "
          f"against reviewed {old['version']}: {a['level']}")
    code = [(s, p, n) for s, p, n in a["files"] if p.startswith(f"{ML}/immich_ml/")]
    if code:
        print("service code:")
        for s, p, (plus, minus) in code:
            print(f"  {s} {p[len(ML) + 1:]} (+{plus} -{minus})")
    if commits:
        print("machine-learning commits:")
        for c in commits:
            print(f"  {c}")
    if a.get("deps"):
        print("runtime dependencies:")
        for n, b, af in a["deps"]:
            print(f"  {n}: {'/'.join(b) or '-'} -> {'/'.join(af) or '-'}")
    else:
        print("runtime dependencies: unchanged")
    for level, text in a["findings"]:
        print(f"  [{level}] {text}")
    if a.get("dockerfile_diff"):
        print("upstream Dockerfile diff:")
        print("\n".join("    " + l for l in a["dockerfile_diff"].splitlines()[:80]))
    if a["level"] != "KIT-CHANGE" and a.get("lock_sha"):
        print("review line (written by --accept " + a["version"] + "):")
        print("  " + review_line(a).rstrip("\n").replace("\t", "  "))


def review_line(a):
    return "\t".join([a["version"], a["tag"], a["commit"], a["models"], a["lock_sha"], a["pyproject_sha"],
                      datetime.date.today().isoformat()]) + "\n"


def accept(kit, a, commits):
    tsv = os.path.join(kit.path, "upstream-reviewed.tsv")
    if any(r["version"] == a["version"] for r in kit.reviewed):
        die(f"{a['version']} is already in upstream-reviewed.tsv")
    if a["level"] == "KIT-CHANGE":
        die(f"{a['version']} needs kit changes first (see the report); not accepting it", 20)
    with open(tsv, "a") as f:
        f.write(review_line(a))
    cl = os.path.join(kit.path, "packaging", "changelog")
    old = open(cl).read()
    m = re.search(r"^ -- (.+?)  ", old, re.M)
    who = m.group(1) if m else "unknown <unknown@example.invalid>"
    lines = [f"  * New upstream release {a['version']} (tag {a['tag']}, commit",
             f"    {a['commit']})."]
    if commits:
        lines.append("  * Machine-learning changes:")
        lines += [f"    - {c}" for c in commits]
    if a.get("deps"):
        lines.append("  * Dependencies: " + ", ".join(f"{n} {'/'.join(af) or 'removed'}" for n, _, af in a["deps"]) + ".")
    else:
        lines.append("  * No dependency changes in uv.lock.")
    entry = (f"immich-machine-learning ({a['version']}-1) stable; urgency=medium\n\n" + "\n".join(lines) +
             f"\n\n -- {who}  {email.utils.formatdate(localtime=False, usegmt=False).replace('-0000', '+0000')}\n\n")
    with open(cl, "w") as f:
        f.write(entry + old)
    print(f"accepted {a['version']}: review line added to upstream-reviewed.tsv, changelog entry "
          f"{a['version']}-1 added (read and edit it); next: build and test")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--kit", required=True)
    ap.add_argument("--cache", default=os.path.join(os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/.cache")), "immich-ml-watch"))
    ap.add_argument("--from", dest="base", help="compare against this reviewed release (default: the newest)")
    ap.add_argument("--release", help="only this upstream release (e.g. 4.0.2)")
    ap.add_argument("--include-rc", action="store_true")
    ap.add_argument("--accept", metavar="VERSION")
    a = ap.parse_args()
    kit = Kit(a.kit)
    base = kit.find(a.base) if a.base else kit.reviewed[-1]
    up = Upstream(a.cache)
    tags = up.stable_tags(a.include_rc)
    target = a.accept or a.release
    if target:
        tag = f"v{target.lstrip('v')}"
        if tag not in tags:
            die(f"upstream has no release {tag}")
        new = [tag]
    else:
        new = sorted((t for t in tags if vtuple(t) > vtuple(base["tag"])), key=vtuple)
    if not new:
        print(f"no upstream release newer than the reviewed {base['version']} (newest upstream: "
              f"{max(tags, key=vtuple) if tags else '?'})")
        return 0
    got = up.fetch(base["tag"])
    if got != base["commit"]:
        die(f"upstream tag {base['tag']} is now {got}, not the reviewed {base['commit']}: the tag was moved", 20)
    worst = 10
    for tag in new:
        commit = up.fetch(tag)
        res = analyse(up, kit, base, tag, commit)
        commits = ml_commits(base["tag"], tag)
        report(res, base, commits)
        if res["level"] == "KIT-CHANGE":
            worst = 20
        if a.accept:
            accept(kit, res, commits)
    return worst


if __name__ == "__main__":
    sys.exit(main())
