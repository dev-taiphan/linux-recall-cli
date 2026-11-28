#!/usr/bin/env bats
# Uses real DB containers. Names prefixed vpsbk-test-.
PGPW='S3cretPgPw123'

wait_for() { for _ in $(seq 1 60); do eval "$1" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

setup_file() {
  docker rm -f vpsbk-test-pg vpsbk-test-maria vpsbk-test-redis vpsbk-test-pgdown >/dev/null 2>&1 || true
  docker run -d --name vpsbk-test-pg -e POSTGRES_PASSWORD="$PGPW" postgres:16-alpine >/dev/null
  docker run -d --name vpsbk-test-maria -e MARIADB_ROOT_PASSWORD=MariaPw456 mariadb:11 >/dev/null
  docker run -d --name vpsbk-test-redis redis:7-alpine >/dev/null
  docker run -d --name vpsbk-test-pgdown -e POSTGRES_PASSWORD=x postgres:16-alpine >/dev/null
  wait_for "docker exec vpsbk-test-pg pg_isready -U postgres"
  sleep 3
  docker exec vpsbk-test-pg psql -U postgres -c "create table t(id int); insert into t values (1),(2),(3);" >/dev/null
  wait_for "docker exec vpsbk-test-maria sh -c 'mariadb -uroot -pMariaPw456 -e \"select 1\"'"
  docker exec vpsbk-test-maria mariadb -uroot -pMariaPw456 -e "create database d1; create table d1.u(id int); insert into d1.u values (1),(2);"
  wait_for "docker exec vpsbk-test-redis redis-cli ping"
  docker exec vpsbk-test-redis redis-cli set k1 v1 >/dev/null
  docker exec vpsbk-test-redis redis-cli set k2 v2 >/dev/null
  docker stop vpsbk-test-pgdown >/dev/null
}
teardown_file() { docker rm -f vpsbk-test-pg vpsbk-test-maria vpsbk-test-redis vpsbk-test-pgdown >/dev/null 2>&1 || true; }

setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh
  OUT="$BATS_TEST_TMPDIR/out"; mkdir -p "$OUT"
  inv() { # inv <container> -> full inventory with just that container
    jq -cn --argjson d "$(discover_docker | jq -c --arg n "$1" '[.[]|select(.name==$n)|.+{scope:"docker"}]')" '{docker:$d,host:{listening:[]},sqlite_files:[]}'
  }
}

@test "postgres dump contains inserted row and meta rows count" {
  echo "$(inv vpsbk-test-pg)" > "$BATS_TEST_TMPDIR/inv.json"
  run run_plugins "$BATS_TEST_TMPDIR/inv.json" "$OUT"
  [ "$status" -eq 0 ]
  d="$OUT/postgres/vpsbk-test-pg"
  grep -q 'CREATE TABLE public.t' "$d/dump.sql"
  [ "$(jq -r '.status' "$d/meta.json")" = OK ]
  [ "$(jq -r '.kind' "$d/meta.json")" = postgres ]
  [ "$(jq -r '.rows["postgres.public.t"]' "$d/meta.json")" = 3 ]
}

@test "mariadb dump has data and exact row count" {
  inv vpsbk-test-maria > "$BATS_TEST_TMPDIR/inv.json"
  run run_plugins "$BATS_TEST_TMPDIR/inv.json" "$OUT"
  [ "$status" -eq 0 ]
  d="$OUT/mysql/vpsbk-test-maria"
  grep -q 'INSERT INTO `u`' "$d/dump.sql"
  [ "$(jq -r '.rows["d1.u"]' "$d/meta.json")" = 2 ]
}

@test "redis dump captures keys saved before BGSAVE" {
  inv vpsbk-test-redis > "$BATS_TEST_TMPDIR/inv.json"
  run run_plugins "$BATS_TEST_TMPDIR/inv.json" "$OUT"
  [ "$status" -eq 0 ]
  d="$OUT/redis/vpsbk-test-redis"
  [ -s "$d/dump.rdb" ]
  [ "$(jq -r '.rows.keys' "$d/meta.json")" = 2 ]
  grep -aq 'k1' "$d/dump.rdb"
}

@test "stopped postgres -> FAILED meta, run_plugins returns 1 but still dumps the next DB" {
  jq -cn --argjson a "$(inv vpsbk-test-pgdown | jq -c .docker)" --argjson b "$(inv vpsbk-test-redis | jq -c .docker)" \
    '{docker:($a+$b),host:{listening:[]},sqlite_files:[]}' > "$BATS_TEST_TMPDIR/inv.json"
  run run_plugins "$BATS_TEST_TMPDIR/inv.json" "$OUT"
  [ "$status" -eq 1 ]
  [ "$(jq -r .status "$OUT/postgres/vpsbk-test-pgdown/meta.json")" = FAILED ]
  [ "$(jq -r .status "$OUT/redis/vpsbk-test-redis/meta.json")" = OK ]
}

@test "password not present in meta.json or run_plugins output" {
  inv vpsbk-test-pg > "$BATS_TEST_TMPDIR/inv.json"
  run run_plugins "$BATS_TEST_TMPDIR/inv.json" "$OUT"
  [[ "$output" != *"$PGPW"* ]]
  ! grep -rq "$PGPW" "$OUT/postgres/vpsbk-test-pg/meta.json"
}

@test "mongo plugin matches mongo image and builds mongodump with archive+gzip (stubbed docker)" {
  docker() { echo "DOCKER $*" >> "$BATS_TEST_TMPDIR/calls"; echo FAKEARCHIVE; }
  export -f docker
  e='{"scope":"docker","name":"m1","image":"mongo:7","state":"running"}'
  ( source /engine/plugins.d/mongo.sh; plugin_matches "$e" )
  mkdir -p "$OUT/m"; ( source /engine/plugins.d/mongo.sh; plugin_dump "$e" "$OUT/m" )
  grep -q 'mongodump --archive --gzip' "$BATS_TEST_TMPDIR/calls"
  [ -s "$OUT/m/dump.archive.gz" ]
}

@test "host postgres: matches listening postgres process and dumps via runuser (stubbed)" {
  runuser() { echo "-- fake dump"; }
  export -f runuser
  e='{"scope":"host","listening":[{"process":"postgres","port":5432}]}'
  ( source /engine/plugins.d/postgres.sh; plugin_matches "$e" )
  mkdir -p "$OUT/h"; ( source /engine/plugins.d/postgres.sh; plugin_dump "$e" "$OUT/h" )
  grep -q 'fake dump' "$OUT/h/dump.sql"
  [ "$(jq -r .status "$OUT/h/meta.json")" = OK ]
}

@test "sqlite plugin backs up a file consistently" {
  f="$BATS_TEST_TMPDIR/app.db"; sqlite3 "$f" "create table z(a); insert into z values (1),(2);"
  e="$(jq -cn --arg p "$f" '{scope:"sqlite",path:$p,name:"app.db"}')"
  mkdir -p "$OUT/s"; ( source /engine/plugins.d/sqlite.sh; plugin_matches "$e"; plugin_dump "$e" "$OUT/s" )
  [ "$(sqlite3 "$OUT/s/app.db" 'select count(*) from z')" = 2 ]
  [ "$(jq -r '.rows["z"]' "$OUT/s/meta.json")" = 2 ]
}
