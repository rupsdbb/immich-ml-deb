#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Write debian/copyright and the list of bundled components from the installed venv.

Every distribution in site-packages must have a reviewed licence in packaging/licenses.tsv
(name, SPDX expression, note). The licence in the wheel's own metadata is shown next to it
so that a change between releases stands out; a distribution missing from the table stops
the build.
"""
import argparse
import email.parser
import os
import re
import sys
from pathlib import Path

PREFIX = "usr/lib/immich-machine-learning"
COMMON = {  # licence -> its full text in Debian's /usr/share/common-licenses
    "Apache-2.0": "Apache-2.0", "CC0-1.0": "CC0-1.0", "GPL-2.0": "GPL-2", "GPL-3.0": "GPL-3",
    "LGPL-2.1": "LGPL-2.1", "LGPL-3.0": "LGPL-3", "MPL-1.1": "MPL-1.1", "MPL-2.0": "MPL-2.0",
}


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def dep5(expr):
    """SPDX expression -> DEP-5 License field (lower-case and/or)."""
    return re.sub(r"\bAND\b", "and", re.sub(r"\bOR\b", "or", expr)).replace("(", "").replace(")", "")


def atoms(expr):
    """Licence names in an SPDX expression or a DEP-5 License field (exceptions dropped)."""
    expr = re.sub(r"\bwith\s+\S+\s+exception\b|\bWITH\s+\S+", " ", expr)
    return [a for a in re.split(r"\s+|\(|\)|,", expr) if a and a.lower() not in ("and", "or")]


def main():
    ap = argparse.ArgumentParser()
    for opt in ("site", "licenses", "wheels", "python", "python-release", "immich", "immich-commit",
                "models-commit", "copyright-in", "out-copyright", "out-list"):
        ap.add_argument("--" + opt, required=True)
    a = ap.parse_args()

    reviewed = {}
    for line in open(a.licenses, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        name, spdx, note = (line.rstrip("\n").split("\t") + [""])[:3]
        reviewed[norm(name)] = (spdx, note)
    wheels = {}
    for line in open(a.wheels):
        name, version, fn, url, sha = line.rstrip("\n").split("\t")
        wheels[norm(name)] = (fn, sha)

    site = Path(a.site)
    rel_site = os.path.relpath(site, "/")
    dists, missing = [], []
    for di in sorted(site.glob("*.dist-info")):
        meta = email.parser.Parser().parsestr((di / "METADATA").read_text(encoding="utf-8", errors="replace"),
                                              headersonly=True)
        name, version = meta["Name"], meta["Version"]
        upstream_lic = meta.get("License-Expression") or ""
        if not upstream_lic:
            classifiers = [c.split(" :: ")[-1] for c in meta.get_all("Classifier", []) if c.startswith("License ::")]
            lic = (meta.get("License") or "").strip().splitlines()
            upstream_lic = "; ".join(classifiers) or (lic[0][:60] if lic else "?")
        top = set()
        record = di / "RECORD"
        if record.exists():
            for row in record.read_text().splitlines():
                path = row.split(",")[0]
                first = path.split("/")[0]
                if first and not first.endswith(".dist-info") and first != "..":
                    top.add(first if "/" in path else path)
        top.add(di.name)
        lic_files = sorted(str(p.relative_to(site)) for p in di.rglob("*")
                           if p.is_file() and re.search(r"(LICEN[CS]E|COPYING|NOTICE|AUTHORS)", p.name, re.I))
        authors = meta.get("Author") or meta.get("Author-email") or meta.get("Maintainer") \
            or meta.get("Maintainer-email") or f"the {name} authors"
        authors = re.sub(r"\s*<[^>]*>", "", authors).replace("\n", " ").strip() or f"the {name} authors"
        entry = reviewed.get(norm(name))
        if entry is None:
            missing.append((name, version, upstream_lic))
            continue
        dists.append(dict(name=name, version=version, spdx=entry[0], note=entry[1], upstream=upstream_lic,
                          top=sorted(top), lic_files=lic_files, authors=authors,
                          wheel=wheels.get(norm(name), ("(built from the locked source archive)", ""))))
    if missing:
        for name, version, lic in missing:
            print(f"NOT REVIEWED: {name} {version} (wheel metadata says: {lic})", file=sys.stderr)
        sys.exit(1)
    unused = set(reviewed) - {norm(d["name"]) for d in dists} - {"immich-model", "immich-ml", "python"}
    for u in sorted(unused):
        print(f"note: licenses.tsv lists {u}, which is not bundled (any more)", file=sys.stderr)

    # bundled-components.txt
    with open(a.out_list, "w", encoding="utf-8") as f:
        f.write(f"Components bundled in immich-machine-learning (Immich {a.immich})\n\n")
        f.write(f"Immich machine-learning service  {a.immich}  AGPL-3.0-only  "
                f"github.com/immich-app/immich commit {a.immich_commit}\n")
        f.write(f"immich-model                     (ml-models)  AGPL-3.0-only  "
                f"github.com/immich-app/ml-models commit {a.models_commit}\n")
        f.write(f"CPython                          {a.python}  PSF-2.0  "
                f"python-build-standalone release {a.python_release}\n\n")
        f.write("Python packages, exactly as pinned in upstream's uv.lock (wheel file and its sha256):\n\n")
        for d in dists:
            f.write(f"{d['name']} {d['version']}\n  licence: {d['spdx']}"
                    f"{'  (' + d['note'] + ')' if d['note'] else ''}\n  wheel:   {d['wheel'][0]}\n")
            if d["wheel"][1]:
                f.write(f"  sha256:  {d['wheel'][1]}\n")
        f.write("\nThe licence texts are in each package's .dist-info directory under\n"
                f"/{rel_site}/\n")

    # copyright
    tmpl = open(a.copyright_in, encoding="utf-8").read()
    stanzas, used = [], set()
    for d in dists:
        files = " ".join(f"{rel_site}/{t}" + ("/*" if not t.endswith((".py", ".pth", ".so")) else "")
                         for t in d["top"])
        files = "\n       ".join(files.split(" "))
        comment = f"{d['name']} {d['version']}, from the wheel {d['wheel'][0]}."
        if d["lic_files"]:
            comment += " Licence text: " + ", ".join(d["lic_files"]) + " (relative to site-packages)."
        if d["note"]:
            comment += " " + d["note"]
        stanzas.append(f"Files: {files}\nCopyright: {d['authors']}\nLicense: {dep5(d['spdx'])}\n"
                       f"Comment: {comment}\n")
        used.update(atoms(d["spdx"]))
    have = set(re.findall(r"^License: (\S+)\n ", tmpl, re.M))
    # licences named in the template's own Files paragraphs need a paragraph too
    for para in tmpl.split("\n\n"):
        if para.startswith("Files:"):
            m = re.search(r"^License: (.*)$", para, re.M)
            if m:
                used.update(atoms(m.group(1)))
    paragraphs = []
    for lic in sorted(used - have):
        base = lic.replace("-only", "").replace("-or-later", "")
        where = (f"On Debian systems, the full text is in /usr/share/common-licenses/{COMMON[base]}."
                 if base in COMMON
                 else "The full text is shipped with each component under this licence, in its "
                      ".dist-info directory (see the Comment of its Files paragraph).")
        paragraphs.append(f"License: {lic}\n {where}\n")
    out = tmpl.replace("@IMMICH_VERSION@", a.immich).replace("@PYTHON_VERSION@", a.python) \
        .replace("@BUNDLED@\n", "\n".join(stanzas)).replace("@LICENSES@\n", "\n".join(paragraphs))
    with open(a.out_copyright, "w", encoding="utf-8") as f:
        f.write(out)
    print(f"{len(dists)} bundled distributions, licences: {', '.join(sorted(used))}")


if __name__ == "__main__":
    main()
