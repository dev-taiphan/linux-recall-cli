#!/usr/bin/env bats
setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/discover_host.sh; source /engine/lib/plugins.sh
  T="$BATS_TEST_TMPDIR"
  ESC=$'\033'
}

# ---------- the two warnings seen on the real VPS ----------
@test "discover_sqlite prints no 'null byte' warning for binary .db files that are not SQLite" {
  mkdir -p "$T/d"
  printf '\0\0\0\0boltdb-like\0\0\0\0\0\0\0\0' > "$T/d/portainer.db"
  sqlite3 "$T/d/real.sqlite" "create table a(x); insert into a values (1);"
  out="$(SQLITE_SCAN_DIRS="$T/d" discover_sqlite 2>"$T/err")"
  [ ! -s "$T/err" ]
  jq -e --arg p "$T/d/real.sqlite" 'index($p)' <<<"$out" >/dev/null
  ! jq -e --arg p "$T/d/portainer.db" 'index($p)' <<<"$out" >/dev/null
}

@test "run_plugins prints no stray 'Terminated' after a successful dump" {
  mkdir -p "$T/plugins" "$T/out"
  cat > "$T/plugins/quick.sh" <<'P'
plugin_matches() { [ "$(_scope "$1")" = host ]; }
plugin_dump() { write_meta "$2" quick OK; }
P
  echo '{"docker":[],"host":{"listening":[]},"sqlite_files":[]}' > "$T/inv.json"
  PLUGINS_DIR="$T/plugins" run_plugins "$T/inv.json" "$T/out" 2>"$T/err"
  [ "$(jq -r .status "$T/out/quick/host/meta.json")" = OK ]
  ! grep -q 'Terminated' "$T/err"
}

# ---------- colors ----------
@test "log lines are plain when not a terminal (journald, pipes)" {
  unset FORCE_COLOR NO_COLOR
  run log_info "hello"
  [[ "$output" != *"$ESC"* ]]
  [[ "$output" == *"[INFO] hello"* ]]
}

@test "FORCE_COLOR=1 colors levels: info green, warn yellow, error red" {
  export FORCE_COLOR=1; unset NO_COLOR
  run log_info "a";  [[ "$output" == *"${ESC}[32m"* ]]
  run log_warn "b";  [[ "$output" == *"${ESC}[33m"* ]]
  run log_error "c"; [[ "$output" == *"${ESC}[31m"* ]]
}

@test "NO_COLOR wins over FORCE_COLOR" {
  export FORCE_COLOR=1 NO_COLOR=1
  run log_error "c"
  [[ "$output" != *"$ESC"* ]]
}

@test "secrets are still redacted when colored" {
  export FORCE_COLOR=1 RESTIC_PASSWORD="s3cr3t-value"
  run log_warn "token s3cr3t-value here"
  [[ "$output" != *"s3cr3t-value"* ]]
  [[ "$output" == *"[REDACTED]"* ]]
}

@test "verify report: MATCH green, EXPECTED-DIFF yellow, DIFF/MISSING red, PASS/FAIL bold; text unchanged once stripped" {
  cat > "$T/s.json" <<'J'
{"host":{"os":"Ubuntu 24.04","kernel":"1","packages":[],"systemd_enabled":[],"listening":[],"crontabs":[]},
 "docker":{"containers":[{"name":"zoraxy","image":"z","image_digest":"","state":"running","mounts":[]}]},
 "dirs":{},"databases":{},"identity":{"ip":"1","hostname":"a","netplan_sha":"n"}}
J
  jq '.docker.containers=[] | .identity.ip="2"' "$T/s.json" > "$T/t.json"
  FORCE_COLOR=1 run /engine/verify.sh --source-manifest "$T/s.json" --target-manifest "$T/t.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"${ESC}[31m"*"MISSING"* ]]
  [[ "$output" == *"${ESC}[33m"*"EXPECTED-DIFF"* ]]
  [[ "$output" == *"${ESC}[32m"*"MATCH"* ]]
  plain="$(sed -E "s/${ESC}\[[0-9;]*m//g" <<<"$output")"
  [[ "$plain" == *"MISSING containers zoraxy"* ]]
  [[ "$plain" == *"RESULT: FAIL"* ]]
  unset FORCE_COLOR
  run /engine/verify.sh --source-manifest "$T/s.json" --target-manifest "$T/t.json"
  [[ "$output" != *"$ESC"* ]]
}

@test "restore STEP banners and bootstrap messages are colored with FORCE_COLOR" {
  export RESTIC_REPOSITORY="$T/repo" RESTIC_PASSWORD_FILE="$T/pass"; echo pw > "$T/pass"; restic init -q
  mkdir -p "$T/data"; echo x > "$T/data/f"; restic backup -q "$T/data"
  FORCE_COLOR=1 run /engine/restore.sh --dry-run --accept-latest --target "$T/root" --skip-packages
  [[ "$output" == *"${ESC}[1;36mSTEP 1/8:"* ]]
  mkdir -p "$T/os-replica-main"; cp -r /engine "$T/os-replica-main/engine"; tar -czf "$T/src.tgz" -C "$T" os-replica-main
  ARCHIVE_URL="file://$T/src.tgz" CONF_DIR="$T/conf" INSTALL_DIR="$T/inst" FORCE_COLOR=1 run /engine/bootstrap.sh --dry-run
  [[ "$output" == *"${ESC}["* ]]
  ARCHIVE_URL="file://$T/src.tgz" CONF_DIR="$T/conf" INSTALL_DIR="$T/inst" run /engine/bootstrap.sh --dry-run
  [[ "$output" != *"$ESC"* ]]
}
