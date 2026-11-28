#!/usr/bin/env bats
setup() {
  source /engine/lib/common.sh
  export VPS_BACKUP_CONF="$BATS_TEST_TMPDIR/backup.env"
  export LOCK_DIR="$BATS_TEST_TMPDIR"
}

@test "log redacts RESTIC_PASSWORD value" {
  export RESTIC_PASSWORD="s3cr3t-value"
  run log_info "connecting with s3cr3t-value now"
  [[ "$output" != *"s3cr3t-value"* ]]
  [[ "$output" == *"[REDACTED]"* ]]
}

@test "load_config fails when RESTIC_REPOSITORY missing" {
  echo 'RESTIC_PASSWORD_FILE=/x' > "$VPS_BACKUP_CONF"
  run load_config
  [ "$status" -ne 0 ]
  [[ "$output" == *"RESTIC_REPOSITORY"* ]]
}

@test "load_config succeeds with both required vars" {
  printf 'RESTIC_REPOSITORY=/r\nRESTIC_PASSWORD_FILE=/p\n' > "$VPS_BACKUP_CONF"
  run load_config
  [ "$status" -eq 0 ]
}

@test "acquire_lock second call returns 1" {
  acquire_lock t1
  run bash -c 'source /engine/lib/common.sh; LOCK_DIR="'"$LOCK_DIR"'" acquire_lock t1'
  [ "$status" -eq 1 ]
}

@test "alert posts JSON to webhook" {
  out="$BATS_TEST_TMPDIR/req"
  nc -l -p 18099 > "$out" &
  nl=$!
  sleep 0.5
  ALERT_WEBHOOK="http://127.0.0.1:18099/hook" alert error "backup failed"
  wait $nl || true
  grep -q '"level":"error"' "$out"
  grep -q 'backup failed' "$out"
}

@test "alert without webhook only logs and succeeds" {
  unset ALERT_WEBHOOK
  run alert warn "x"
  [ "$status" -eq 0 ]
}

@test "require_free_space fails when min exceeds free" {
  run require_free_space /tmp 999999999
  [ "$status" -ne 0 ]
}

@test "require_free_space passes for tiny minimum" {
  run require_free_space /tmp 1
  [ "$status" -eq 0 ]
}
