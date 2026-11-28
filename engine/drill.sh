#!/usr/bin/env bash
# Restore drill: restore the latest snapshot onto THIS machine and verify it, then alert PASS/FAIL.
# DANGER: restore.sh overwrites packages, files and containers here. Run only on a throwaway VPS/VM
# (e.g. a small Provider-B instance destroyed after). Guard: DRILL_CONFIRM_THROWAWAY=yes (set in /etc/vps-backup/drill.env).
# Usage: drill.sh [restore.sh options...]   Exit: restore.sh's exit code (0 pass, 3 drift, other failure), 2 if refused.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ENGINE_DIR/lib/common.sh"

if [ "${DRILL_CONFIRM_THROWAWAY:-}" != yes ]; then
  log_error "refusing to run: the drill restores onto this machine. Set DRILL_CONFIRM_THROWAWAY=yes only on a throwaway VPS."
  exit 2
fi
[ -z "${VPS_BACKUP_CONF:-}" ] && [ ! -r /etc/vps-backup/backup.env ] || load_config || exit 2

RESTORE_SH="${RESTORE_SH:-$ENGINE_DIR/restore.sh}"
out="$(mktemp)"; trap 'rm -f "$out"' EXIT
"$RESTORE_SH" --isolated --accept-latest "$@" > "$out" 2>&1; rc=$?
summary="$(grep -E '^(SUMMARY|RESULT)' "$out" | tr '\n' ' ')"
if [ "$rc" -eq 0 ]; then
  alert info "restore drill PASS ${summary}"
else
  alert error "restore drill FAIL (exit $rc) ${summary}"
  tail -n 20 "$out" >&2
fi
exit "$rc"
