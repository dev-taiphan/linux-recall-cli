#!/usr/bin/env bash
# Dead-man switch (admin host): alert if the newest 6h snapshot is older than MAX_AGE_H (default 7) hours.
# Catches the case where VPS 1 is deleted/stopped and can no longer report its own failure.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ENGINE_DIR/lib/common.sh"
load_config || exit 2
MAX="${MAX_AGE_H:-7}"
json="$(restic snapshots --tag 6h --json 2>/dev/null)" || { alert error "cannot read the backup repository"; exit 2; }
ts="$(jq -r 'map(.time) | max // empty' <<<"$json")"
if [ -z "$ts" ]; then alert error "no backup snapshots found in the repository"; exit 1; fi
age_h=$(( ( $(date +%s) - $(date -d "$ts" +%s) ) / 3600 ))
if [ "$age_h" -ge "$MAX" ]; then
  alert error "no backup for ${age_h}h (limit ${MAX}h); newest snapshot: $ts"
  exit 1
fi
log_info "newest backup is ${age_h}h old: OK"
