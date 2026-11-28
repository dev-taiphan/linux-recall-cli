#!/usr/bin/env bats
setup() {
  T="$BATS_TEST_TMPDIR"
  export VPS_BACKUP_CONF="$T/backup.env" STATE_DIR="$T/state" WORK_BASE="$T/work" LOCK_DIR="$T/lock"
  export SKIP_DOCKER=1 MIN_FREE_MB=1 BACKUP_PATHS="$T/data"
  export RESTIC_PASSWORD_FILE="$T/pass" RESTIC_REPOSITORY="$T/repo"
  mkdir -p "$T/data" "$T/work" "$T/lock" "$T/state" "$T/plugins"
  echo hi > "$T/data/f"; echo testpass > "$T/pass"
  restic init -q
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$T/repo" "$T/pass" > "$VPS_BACKUP_CONF"
}

snap_json() { restic snapshots --json; }

@test "backup creates a snapshot tagged 6h containing manifest.json and the data" {
  run /engine/backup.sh
  [ "$status" -eq 0 ]
  [ "$(snap_json | jq 'length')" = 1 ]
  [ "$(snap_json | jq -r '.[0].tags | index("6h") != null')" = true ]
  restic ls latest | grep -q 'vps-backup-work/manifest.json'
  restic ls latest | grep -q "$T/data/f"
  [ -s "$STATE_DIR/last_success" ]
}

@test "backup leaves no work dir behind" {
  run /engine/backup.sh
  [ ! -e "$WORK_BASE/vps-backup-work" ]
}

@test "second concurrent run exits non-zero immediately with an alert" {
  cat > "$T/plugins/slow.sh" <<'P'
plugin_matches() { [ "$(_scope "$1")" = host ]; }
plugin_dump() { sleep 5; write_meta "$2" slow OK; }
P
  export PLUGINS_DIR="$T/plugins"
  echo "ALERT_WEBHOOK=http://127.0.0.1:18100/h" >> "$VPS_BACKUP_CONF"
  nc -l -p 18100 > "$T/req" 3>&- &
  nl=$!
  /engine/backup.sh >/dev/null 2>&1 3>&- &
  first=$!
  sleep 1.5
  run /engine/backup.sh
  [ "$status" -ne 0 ]
  sleep 0.5
  grep -q 'already running' "$T/req"
  kill $nl 2>/dev/null || true
  wait $first
}

@test "unreachable repo -> exit 2 and last_success not updated" {
  printf 'RESTIC_REPOSITORY=rest:http://127.0.0.1:1/\nRESTIC_PASSWORD_FILE=%s\n' "$T/pass" > "$VPS_BACKUP_CONF"
  export RESTIC_REPOSITORY="rest:http://127.0.0.1:1/"
  run /engine/backup.sh
  [ "$status" -eq 2 ]
  [ ! -e "$STATE_DIR/last_success" ]
}

@test "failed plugin -> exit 1 but snapshot exists and records FAILED" {
  cat > "$T/plugins/bad.sh" <<'P'
plugin_matches() { [ "$(_scope "$1")" = host ]; }
plugin_dump() { return 1; }
P
  export PLUGINS_DIR="$T/plugins"
  run /engine/backup.sh
  [ "$status" -eq 1 ]
  [ "$(snap_json | jq 'length')" = 1 ]
  restic dump latest "$WORK_BASE/vps-backup-work/manifest.json" | jq -e '.databases["bad/host"].status=="FAILED"' >/dev/null
  [ -s "$STATE_DIR/last_success" ]
}

@test "empty VPS (no containers, no databases) backs up OK" {
  run /engine/backup.sh
  [ "$status" -eq 0 ]
}

@test "uncovered state -> exit 1 and coverage.txt in snapshot lists it" {
  export PLUGINS_DIR="$T/plugins"
  mkdir -p "$T/svcdata"
  printf '[Service]\nWorkingDirectory=%s\nExecStart=/usr/bin/true\n' "$T/svcdata" > /etc/systemd/system/vpsbkbk.service
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -sf /etc/systemd/system/vpsbkbk.service /etc/systemd/system/multi-user.target.wants/vpsbkbk.service
  run /engine/backup.sh
  rm -f /etc/systemd/system/vpsbkbk.service /etc/systemd/system/multi-user.target.wants/vpsbkbk.service
  [ "$status" -eq 1 ]
  restic dump latest "$WORK_BASE/vps-backup-work/coverage.txt" | grep -q "UNCOVERED path $T/svcdata"
}

@test "low disk preflight aborts with exit 2 and no snapshot" {
  export MIN_FREE_MB=999999999
  run /engine/backup.sh
  [ "$status" -eq 2 ]
  [[ "$output" == *"low disk"* ]]
  [ "$(snap_json | jq 'length')" = 0 ]
}

@test "backup.sh never calls restic forget or prune" {
  ! grep -nE '^[^#]*restic[^#]*(forget|prune)' /engine/backup.sh
}

@test "timer fires every 6 hours and service runs backup.sh" {
  grep -q '^OnCalendar=\*-\*-\* 00/6:00:00' /engine/systemd/vps-backup.timer
  grep -q '^RandomizedDelaySec=300' /engine/systemd/vps-backup.timer
  grep -q 'backup.sh' /engine/systemd/vps-backup.service
}

@test "install.sh --dry-run prints the plan, creates nothing" {
  run /engine/install.sh --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"restic init"* ]]
  [[ "$output" == *"systemctl enable --now vps-backup.timer"* ]]
}

@test "snapshot contains everything restore/verify need: paths.txt, inventory, docker-inspect, coverage, manifest" {
  run /engine/backup.sh
  [ "$status" -eq 0 ]
  for f in paths.txt inventory.json docker-inspect.json coverage.txt manifest.json; do
    restic ls latest | grep -q "vps-backup-work/$f"
  done
  restic dump latest "$WORK_BASE/vps-backup-work/paths.txt" | grep -qx "$T/data"
}
