#!/usr/bin/env bash
# Retention. Runs ONLY on the admin host (never on the backup source) with the admin key.
# Env: BACKUP_SOURCE_HOST (required: hostname of the VPS being backed up), KEEP_HOURLY/DAILY/WEEKLY/MONTHLY.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ENGINE_DIR/lib/common.sh"
load_config || exit 2
if [ -z "${BACKUP_SOURCE_HOST:-}" ] || [ "$(hostname)" = "$BACKUP_SOURCE_HOST" ]; then
  log_error "refusing to prune: set BACKUP_SOURCE_HOST to the source VPS hostname and run this on a DIFFERENT (admin) host"
  exit 2
fi
restic unlock >/dev/null 2>&1 || true   # clear stale locks left by the append-only key
restic forget --tag 6h --group-by host,tags \
  --keep-hourly "${KEEP_HOURLY:-28}" --keep-daily "${KEEP_DAILY:-7}" --keep-weekly "${KEEP_WEEKLY:-4}" --keep-monthly "${KEEP_MONTHLY:-12}" \
  --prune || { alert error "retention (forget/prune) FAILED"; exit 1; }
