#!/usr/bin/env bats
setup() {
  T="$BATS_TEST_TMPDIR"
  export RESTIC_PASSWORD_FILE="$T/pass" RESTIC_REPOSITORY="$T/repo" LOCK_DIR="$T"
  echo adminpw > "$T/pass"; restic init -q
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$T/repo" "$T/pass" > "$T/admin.env"
  export VPS_BACKUP_CONF="$T/admin.env"
  mkdir -p "$T/data"; echo x > "$T/data/f"
  export ALERT_WEBHOOK="http://127.0.0.1:18300/h"
}
snap_at() { restic backup --tag 6h --host vps1 --time "$1" "$T/data" >/dev/null; }

@test "prune refuses to run on the backup source host" {
  export BACKUP_SOURCE_HOST="$(hostname)"
  run /engine/admin/prune.sh
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing"* ]]
}

@test "prune passes the retention policy (default 28h/7d/4w/12m) and only the 6h tag to restic forget" {
  mkdir -p "$T/bin"; printf '#!/bin/bash\necho "$@" >> "%s/restic.args"\n' "$T" > "$T/bin/restic"; chmod +x "$T/bin/restic"
  export PATH="$T/bin:$PATH" BACKUP_SOURCE_HOST=some-other-host
  run /engine/admin/prune.sh
  [ "$status" -eq 0 ]
  grep -q 'forget' "$T/restic.args"
  grep -q -- '--keep-hourly 28 --keep-daily 7 --keep-weekly 4 --keep-monthly 12' "$T/restic.args"
  grep -q -- '--tag 6h' "$T/restic.args"
  grep -q -- '--prune' "$T/restic.args"
}

@test "prune really runs on a repo and keeps the newest snapshot" {
  snap_at "2026-01-01 00:00:00"; snap_at "2026-01-01 00:10:00"
  export BACKUP_SOURCE_HOST=some-other-host
  run /engine/admin/prune.sh
  [ "$status" -eq 0 ]
  [ "$(restic snapshots --json | jq length)" -ge 1 ]
}

@test "deadman alerts when newest 6h snapshot is 8h old" {
  snap_at "$(date -d '8 hours ago' '+%Y-%m-%d %H:%M:%S')"
  nc -l -p 18300 > "$T/req" 3>&- &
  run /engine/admin/deadman.sh
  [ "$status" -eq 1 ]
  sleep 0.5; grep -q 'no backup' "$T/req"
  kill %1 2>/dev/null || true
}

@test "deadman is silent and exits 0 when newest snapshot is 2h old" {
  snap_at "$(date -d '2 hours ago' '+%Y-%m-%d %H:%M:%S')"
  run /engine/admin/deadman.sh
  [ "$status" -eq 0 ]
}

@test "deadman alerts when the repository has no snapshots at all" {
  nc -l -p 18300 > "$T/req" 3>&- &
  run /engine/admin/deadman.sh
  [ "$status" -eq 1 ]
  sleep 0.5; grep -q 'no backup' "$T/req"
  kill %1 2>/dev/null || true
}

@test "check exits non-zero and alerts on a corrupted pack" {
  snap_at "$(date '+%Y-%m-%d %H:%M:%S')"
  pack="$(find "$T/repo/data" -type f | head -n1)"
  printf 'CORRUPTCORRUPTCORRUPT' | dd of="$pack" bs=1 seek=20 conv=notrunc 2>/dev/null
  export CHECK_SUBSET=100%
  nc -l -p 18300 > "$T/req" 3>&- &
  run /engine/admin/check.sh
  [ "$status" -ne 0 ]
  sleep 0.5; grep -qi 'integrity' "$T/req"
  kill %1 2>/dev/null || true
}

@test "check passes on a healthy repo" {
  snap_at "$(date '+%Y-%m-%d %H:%M:%S')"
  export CHECK_SUBSET=100%
  run /engine/admin/check.sh
  [ "$status" -eq 0 ]
}

@test "README documents bucket setup, append-only key, offline password, cutover and port closing" {
  for k in "Object Lock" "deleteFiles" "restic password" "cutover.sh" "5432" "DRILL_CONFIRM_THROWAWAY" "prune.sh" "deadman.sh"; do
    grep -q -- "$k" /engine/README.md || { echo "README missing: $k"; return 1; }
  done
}
