#!/usr/bin/env bats
setup() {
  T="$BATS_TEST_TMPDIR"; ESC=$'\033'
  export VPS_BACKUP_CONF="$T/backup.env" STATE_DIR="$T/state" WORK_BASE="$T/work" LOCK_DIR="$T/lock"
  export SKIP_DOCKER=1 MIN_FREE_MB=1 BACKUP_PATHS="$T/data" PLUGINS_DIR=/engine/plugins.d
  export RESTIC_PASSWORD_FILE="$T/pass" RESTIC_REPOSITORY="$T/repo"
  mkdir -p "$T/data" "$T/work" "$T/lock" "$T/state"; echo hi > "$T/data/f"; echo pw > "$T/pass"; restic init -q
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\nALERT_WEBHOOK=http://127.0.0.1:9/h\n' "$T/repo" "$T/pass" > "$VPS_BACKUP_CONF"
  unset FORCE_COLOR NO_COLOR
}
backup_now() { /engine/backup.sh >/dev/null 2>&1; }

@test "status after a fresh backup: HEALTHY, exit 0, shows the key facts" {
  backup_now
  run /engine/vpsbk status
  [ "$status" -eq 0 ]
  [[ "$output" == *"HEALTHY"* ]]
  for k in "Last backup" "Snapshots" "Databases" "Coverage" "Repository"; do [[ "$output" == *"$k"* ]] || { echo "missing: $k"; return 1; }; done
}

@test "status is the default command" {
  backup_now
  run /engine/vpsbk
  [ "$status" -eq 0 ]
  [[ "$output" == *"HEALTHY"* ]]
}

@test "no snapshot yet -> FAIL, exit 2" {
  run /engine/vpsbk status
  [ "$status" -eq 2 ]
  [[ "$output" == *"FAIL"* ]]
  [[ "$output" == *"no backup"* ]]
}

@test "last success older than 7h -> STALE/FAIL, exit 2" {
  restic backup -q --tag 6h --host "$(hostname)" --time "$(date -d '9 hours ago' '+%Y-%m-%d %H:%M:%S')" "$T/data"
  run /engine/vpsbk status
  [ "$status" -eq 2 ]
  [[ "$output" == *"FAIL"* ]]
  [[ "$output" == *"9h"* ]]
}

@test "a FAILED database dump -> WARN, exit 1, and it is named" {
  mkdir -p "$T/plugins"
  printf 'plugin_matches() { [ "$(_scope "$1")" = host ]; }\nplugin_dump() { return 1; }\n' > "$T/plugins/bad.sh"
  PLUGINS_DIR="$T/plugins" /engine/backup.sh >/dev/null 2>&1 || true
  run /engine/vpsbk status
  [ "$status" -eq 1 ]
  [[ "$output" == *"WARN"* ]]
  [[ "$output" == *"bad/host"* ]]
}

@test "uncovered state -> WARN, exit 1, count shown" {
  mkdir -p "$T/svcdata"
  printf '[Service]\nWorkingDirectory=%s\nExecStart=/usr/bin/true\n' "$T/svcdata" > /etc/systemd/system/vpsbkst.service
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -sf /etc/systemd/system/vpsbkst.service /etc/systemd/system/multi-user.target.wants/vpsbkst.service
  PLUGINS_DIR="$T/plugins" /engine/backup.sh >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/vpsbkst.service /etc/systemd/system/multi-user.target.wants/vpsbkst.service
  run /engine/vpsbk status
  [ "$status" -eq 1 ]
  [[ "$output" == *"uncovered"* ]]
  [[ "$output" == *"$T/svcdata"* ]]
}

@test "no alert webhook configured -> WARN telling you to set one" {
  backup_now
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$T/repo" "$T/pass" > "$VPS_BACKUP_CONF"
  run /engine/vpsbk status
  [ "$status" -eq 1 ]
  [[ "$output" == *"ALERT_WEBHOOK"* ]]
}

@test "status --json is valid JSON with health, age, snapshots, databases, coverage" {
  backup_now
  run /engine/vpsbk status --json
  [ "$status" -eq 0 ]
  jq -e '.health=="HEALTHY" and (.last_backup.age_seconds|type=="number") and (.snapshots.count>=1) and (.databases.failed==0) and (.coverage.uncovered==0) and (.warnings|type=="array")' <<<"$output" >/dev/null
}

@test "plain when piped, colored with FORCE_COLOR, NO_COLOR wins" {
  backup_now
  run /engine/vpsbk status
  [[ "$output" != *"$ESC"* ]]
  FORCE_COLOR=1 run /engine/vpsbk status
  [[ "$output" == *"${ESC}[32m"*"HEALTHY"* ]]
  FORCE_COLOR=1 NO_COLOR=1 run /engine/vpsbk status
  [[ "$output" != *"$ESC"* ]]
}

@test "snapshots lists recent snapshots with id, age and tag" {
  backup_now
  run /engine/vpsbk snapshots 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"6h"* ]]
  id="$(restic snapshots --json | jq -r '.[0].short_id')"
  [[ "$output" == *"$id"* ]]
}

@test "coverage says everything is covered, or lists UNCOVERED items" {
  backup_now
  run /engine/vpsbk coverage
  [ "$status" -eq 0 ]
  [[ "$output" == *"covered"* ]]
}

@test "help lists every command" {
  run /engine/vpsbk help
  [ "$status" -eq 0 ]
  for c in status snapshots coverage log run update help; do [[ "$output" == *"$c"* ]] || { echo "missing $c"; return 1; }; done
}

@test "update --dry-run prints exactly what would be downloaded and run" {
  REF=v9.9.9 run /engine/vpsbk update --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"git.awatrust.vn/awa/os-replica/-/archive/v9.9.9"* || "$output" == *"bootstrap.sh"* ]]
  [[ "$output" == *"v9.9.9"* ]]
}

@test "unknown command exits 2 with usage" {
  run /engine/vpsbk nonsense
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage"* || "$output" == *"Usage"* ]]
}
