#!/usr/bin/env bash
# Drift report: compare a backup snapshot's manifest with the state of THIS host (run on the restored VPS).
# Usage: verify.sh [--snapshot latest|<id>] [--source-manifest FILE --target-manifest FILE]
# Exit: 0 no DIFF/MISSING | 1 drift found | 2 could not run.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in common discover_docker discover_host plugins manifest compare; do source "$ENGINE_DIR/lib/$f.sh"; done

WORK_BASE="${WORK_BASE:-/var/backups}"
SNAP=latest SRC="" TGT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --snapshot) SNAP="$2"; shift 2 ;;
    --source-manifest) SRC="$2"; shift 2 ;;
    --target-manifest) TGT="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
snapfile() { restic dump "$SNAP" "$WORK_BASE/vps-backup-work/$1" 2>/dev/null; }

if [ -z "$SRC" ]; then
  load_config || exit 2
  snapfile manifest.json > "$tmp/src.json" || { log_error "cannot read manifest from snapshot $SNAP"; exit 2; }
  SRC="$tmp/src.json"
fi

if [ -z "$TGT" ]; then
  [ -n "${RESTIC_REPOSITORY:-}" ] || load_config || exit 2
  snapfile paths.txt | while IFS= read -r p; do [ -e "$p" ] && echo "$p"; done > "$tmp/paths.txt"
  docker_json='[]'; [ "${SKIP_DOCKER:-0}" = 1 ] || docker_json="$(discover_docker)"
  jq -n --argjson d "$docker_json" --argjson h "$(discover_host)" --argjson s "$(discover_sqlite)" \
    '{docker:$d, host:$h, sqlite_files:$s}' > "$tmp/inv.json"
  mkdir -p "$tmp/dumps"
  run_plugins "$tmp/inv.json" "$tmp/dumps" || log_warn "some live row-count dumps failed on this host"
  build_manifest "$tmp/inv.json" "$tmp/dumps" "$tmp/paths.txt" > "$tmp/tgt.json"
  TGT="$tmp/tgt.json"
fi

compare_manifests "$SRC" "$TGT" > "$tmp/report.txt"; rc=$?
{
  cat "$tmp/report.txt"
  echo "SUMMARY match=$(grep -c '^MATCH ' "$tmp/report.txt") expected-diff=$(grep -c '^EXPECTED-DIFF ' "$tmp/report.txt") diff=$(grep -c '^DIFF ' "$tmp/report.txt") missing=$(grep -c '^MISSING ' "$tmp/report.txt")"
  if [ "$rc" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
} | colorize_report
exit "$rc"
