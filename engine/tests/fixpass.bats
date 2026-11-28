#!/usr/bin/env bats
# Regression tests for the final-review fix pass (C1, C2, I4, I6, I10, I11, I15).
setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/lib/recreate.sh
  T="$BATS_TEST_TMPDIR"; export CALLS="$T/calls"; : > "$CALLS"
}

# docker stub for restore_containers ordering tests
stub_docker() {
  docker() {
    echo "docker $*" >> "$CALLS"
    case "$1" in
      inspect) return 1 ;;                       # container does not exist yet
      image)   [ "$2" = inspect ] && echo null ;;
      network) [ "$2" = inspect ] && return 0 ;;
    esac
    return 0
  }
  export -f docker
}
mk_ordering_fixture() {
  cat > "$T/inspect.json" <<'J'
[{"Id":"aaaaaaaaaaaa1","Name":"/db","Config":{"Image":"postgres:16","Env":[],"Cmd":null,"Labels":{}},"HostConfig":{"NetworkMode":"default"},"Mounts":[],"NetworkSettings":{"Networks":{"bridge":{}}}},
 {"Id":"bbbbbbbbbbbb2","Name":"/app","Config":{"Image":"myorg/app:1","Env":[],"Cmd":null,"Labels":{}},"HostConfig":{"NetworkMode":"default"},"Mounts":[],"NetworkSettings":{"Networks":{"bridge":{}}}},
 {"Id":"cccccccccccc3","Name":"/runner","Config":{"Image":"gitlab/gitlab-runner:latest","Env":[],"Cmd":null,"Labels":{}},"HostConfig":{"NetworkMode":"default","RestartPolicy":{"Name":"always"}},"Mounts":[],"NetworkSettings":{"Networks":{"bridge":{}}}}]
J
  echo '{"docker":[{"name":"db","image":"postgres:16","image_digest":""},{"name":"app","image":"myorg/app:1","image_digest":""},{"name":"runner","image":"gitlab/gitlab-runner:latest","image_digest":""}]}' > "$T/inv.json"
  mkdir -p "$T/dumps/postgres/db" "$T/plugins"
  echo '{"kind":"postgres","status":"OK","rows":{}}' > "$T/dumps/postgres/db/meta.json"
  printf 'plugin_restore() { echo "IMPORT $(jq -r .name <<<"$1")" >> "$CALLS"; }\n' > "$T/plugins/postgres.sh"
  export PLUGINS_DIR="$T/plugins"
}

@test "C2: database dump is imported BEFORE any non-database container starts" {
  stub_docker; mk_ordering_fixture
  restore_containers "$T/inspect.json" "$T/inv.json" "$T/dumps"
  l_db=$(grep -n '^docker start db' "$CALLS" | cut -d: -f1)
  l_imp=$(grep -n '^IMPORT db' "$CALLS" | cut -d: -f1)
  l_app=$(grep -n '^docker start app' "$CALLS" | cut -d: -f1)
  [ -n "$l_db" ]
  [ -n "$l_imp" ]
  [ -n "$l_app" ]
  [ "$l_db" -lt "$l_imp" ]
  [ "$l_imp" -lt "$l_app" ]
}

@test "C1: isolated restore does not start runner/tunnel containers, sets restart=no, records the skipped ones" {
  stub_docker; mk_ordering_fixture
  export RESTORE_ISOLATED=1 ISOLATED_LIST="$T/isolated.txt"
  restore_containers "$T/inspect.json" "$T/inv.json" "$T/dumps"
  ! grep -q '^docker start runner' "$CALLS"
  grep -q '^docker start app' "$CALLS"
  grep -q '^docker update --restart no' "$CALLS"
  grep -q "^container runner " "$T/isolated.txt"
}

@test "C1: non-isolated restore starts the runner too" {
  stub_docker; mk_ordering_fixture
  unset RESTORE_ISOLATED
  restore_containers "$T/inspect.json" "$T/inv.json" "$T/dumps"
  grep -q '^docker start runner' "$CALLS"
}

@test "I4: only the engine data dir mounts of a DB container are fresh-restored, config binds are kept" {
  c='{"name":"pg","image":"postgres:16","mounts":[{"type":"volume","source":"pgdata","destination":"/var/lib/postgresql/data"},{"type":"bind","source":"/opt/pg/postgresql.conf","destination":"/etc/postgresql/postgresql.conf"},{"type":"bind","source":"/opt/pg/init","destination":"/docker-entrypoint-initdb.d"}]}'
  run db_data_mount_sources "$c" /var/lib/docker
  [ "$status" -eq 0 ]
  [ "$output" = "/var/lib/docker/volumes/pgdata" ]
}

@test "I6: two sqlite files with the same basename get separate dump dirs and both restore" {
  mkdir -p "$T/a" "$T/b" "$T/out"
  sqlite3 "$T/a/app.db" "create table x(v); insert into x values (1);"
  sqlite3 "$T/b/app.db" "create table y(v); insert into y values (1),(2);"
  jq -cn --arg a "$T/a/app.db" --arg b "$T/b/app.db" '{docker:[],host:{listening:[]},sqlite_files:[$a,$b]}' > "$T/inv.json"
  PLUGINS_DIR=/engine/plugins.d run_plugins "$T/inv.json" "$T/out"
  [ "$(find "$T/out/sqlite" -mindepth 1 -maxdepth 1 -type d | wc -l)" = 2 ]
  rm -rf "$T/a" "$T/b"
  export RESTORE_TARGET="$T/root"
  for d in "$T"/out/sqlite/*; do ( source /engine/plugins.d/sqlite.sh; plugin_restore_host "$d" ); done
  [ "$(sqlite3 "$T/root$T/a/app.db" 'select count(*) from x')" = 1 ]
  [ "$(sqlite3 "$T/root$T/b/app.db" 'select count(*) from y')" = 2 ]
}

@test "I6: restoring a sqlite copy removes stale -wal/-shm/-journal next to the target" {
  mkdir -p "$T/d" "$T/root$T/live"
  sqlite3 "$T/d/app.db" "create table z(v);"
  echo "{\"path\":\"$T/live/app.db\",\"rows\":{}}" > "$T/d/origin.json"
  echo stale > "$T/root$T/live/app.db-wal"; echo stale > "$T/root$T/live/app.db-shm"; echo stale > "$T/root$T/live/app.db-journal"
  export RESTORE_TARGET="$T/root"
  ( source /engine/plugins.d/sqlite.sh; plugin_restore_host "$T/d" )
  [ ! -e "$T/root$T/live/app.db-wal" ]
  [ ! -e "$T/root$T/live/app.db-shm" ]
  [ ! -e "$T/root$T/live/app.db-journal" ]
  [ -s "$T/root$T/live/app.db" ]
}

@test "I11: a hung dump is killed after PLUGIN_TIMEOUT and reported FAILED" {
  mkdir -p "$T/plugins" "$T/out"
  cat > "$T/plugins/hang.sh" <<'P'
plugin_matches() { [ "$(_scope "$1")" = host ]; }
plugin_dump() { sleep 30; write_meta "$2" hang OK; }
P
  echo '{"docker":[],"host":{"listening":[]},"sqlite_files":[]}' > "$T/inv.json"
  export PLUGINS_DIR="$T/plugins" PLUGIN_TIMEOUT=2
  start=$(date +%s)
  run run_plugins "$T/inv.json" "$T/out"
  [ "$status" -eq 1 ]
  [ $(( $(date +%s) - start )) -lt 15 ]
  [ "$(jq -r .status "$T/out/hang/host/meta.json")" = FAILED ]
  [[ "$(jq -r .note "$T/out/hang/host/meta.json")" == *timeout* ]]
}

@test "I10: backup aborts (exit 2, alert) when docker is installed but the daemon is unusable" {
  mkdir -p "$T/bin" "$T/data" "$T/work" "$T/lock" "$T/state"
  printf '#!/bin/bash\nexit 1\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
  export PATH="$T/bin:$PATH" VPS_BACKUP_CONF="$T/b.env" STATE_DIR="$T/state" WORK_BASE="$T/work" LOCK_DIR="$T/lock" MIN_FREE_MB=1 BACKUP_PATHS="$T/data"
  export RESTIC_PASSWORD_FILE="$T/pass" RESTIC_REPOSITORY="$T/repo"; echo pw > "$T/pass"; restic init -q
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$T/repo" "$T/pass" > "$T/b.env"
  unset SKIP_DOCKER
  run /engine/backup.sh
  [ "$status" -eq 2 ]
  [[ "$output" == *"docker"* ]]
  [ ! -e "$T/state/last_success" ]
}

@test "I15: restore refuses an implicit 'latest' snapshot unless --accept-latest or an explicit id" {
  run /engine/restore.sh --repo "$T/none" --password-file "$T/none" --target "$T/root" --skip-packages
  [ "$status" -eq 2 ]
  [[ "$output" == *"--accept-latest"* ]]
}
