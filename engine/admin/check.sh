#!/usr/bin/env bash
# Repository integrity check (admin host). CHECK_SUBSET controls how much data is re-read (default 5%).
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ENGINE_DIR/lib/common.sh"
load_config || exit 2
restic check --read-data-subset="${CHECK_SUBSET:-5%}"; rc=$?
[ "$rc" -eq 0 ] || alert error "repository integrity check FAILED (restic check exit $rc)"
exit "$rc"
