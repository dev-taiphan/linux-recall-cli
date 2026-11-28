#!/usr/bin/env bash
# Usage: engine/tests/run.sh [name ...]   (no args = all .bats files)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
# docker.exe on Windows needs native paths; harmless elsewhere
if pwd -W >/dev/null 2>&1; then here="$(cd "$here" && pwd -W)"; root="$(cd "$root" && pwd -W)"; fi
export MSYS_NO_PATHCONV=1
docker build -q -t vpsbk-test "$here" >/dev/null
files=()
if [ $# -eq 0 ]; then files=(/engine/tests); else for n in "$@"; do files+=("/engine/tests/$n.bats"); done; fi
docker run --rm -v "$root:/engine" -v /var/run/docker.sock:/var/run/docker.sock vpsbk-test bats "${files[@]}"
