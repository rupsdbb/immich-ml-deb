#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Look for new upstream Immich releases and report what each means for this kit.
#
#   watch-immich-ml-releases.sh [--from VERSION] [--release VERSION] [--include-rc]
#   watch-immich-ml-releases.sh --accept VERSION
#
# For each stable release newer than the newest one in upstream-reviewed.tsv (or than
# --from), it compares upstream's machine-learning/ directory and reports:
#   - the service code changes and the release's machine-learning commits
#   - runtime dependency changes in uv.lock, each checked for a wheel the bundled
#     Python can use on amd64 and arm64 (glibc of bookworm) and for a reviewed licence
#   - Python version changes (.python-version, requires-python, upstream's image)
#     against python.pins, and a new ml-models commit for immich-model
#   - upstream Dockerfile changes, and new settings in immich_ml/config.py
# and gives a verdict:
#   ROUTINE     code and version changes only: accept, build, test
#   REVIEW      changes the kit most likely handles; read them before accepting
#   KIT-CHANGE  the kit must be adapted first; --accept refuses these
#
# --accept VERSION   after reading the report: add the release's line to
#                    upstream-reviewed.tsv and a changelog entry (VERSION-1). Nothing is
#                    built; build and test as usual afterwards.
#
# Needs git, python3 (3.11 or later) and network access to github.com. Upstream's
# repository is kept as a small partial clone in ~/.cache/immich-ml-watch.
# Exit status: 0 nothing new, 10 new release(s) to accept, 20 kit changes needed,
# 1 error.
set -euo pipefail
KIT=$(cd "$(dirname "$0")" && pwd)
for arg in "$@"; do
  case $arg in -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;; esac
done
exec python3 -I "$KIT/lib/watch.py" --kit "$KIT" "$@"
