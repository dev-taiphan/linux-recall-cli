#!/usr/bin/env bats
setup_file() {
  docker rm -f vpsbk-test-a >/dev/null 2>&1 || true
  docker volume rm -f vpsbk-test-vol >/dev/null 2>&1 || true
  mkdir -p "/tmp/vpsbk dir é"
  docker volume create vpsbk-test-vol >/dev/null
  docker run -d --name vpsbk-test-a --label com.docker.compose.project=demo \
    -v vpsbk-test-vol:/data -v "/tmp/vpsbk dir é:/bind:ro" -p 18555:80 busybox sleep 600 >/dev/null
}
teardown_file() {
  docker rm -f vpsbk-test-a >/dev/null 2>&1 || true
  docker volume rm -f vpsbk-test-vol >/dev/null 2>&1 || true
}
setup() { source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; }

@test "db_kind maps postgres:16 and ghcr.io/x/postgres:latest to postgres" {
  [ "$(db_kind postgres:16)" = postgres ]
  [ "$(db_kind ghcr.io/x/postgres:latest)" = postgres ]
}
@test "db_kind maps redis/redis-stack-server to redis" {
  [ "$(db_kind redis/redis-stack-server:latest)" = redis ]
}
@test "db_kind redisinsight and pgadmin are unknown" {
  [ "$(db_kind redis/redisinsight:latest)" = unknown ]
  [ "$(db_kind dpage/pgadmin4:latest)" = unknown ]
}
@test "db_kind unknown image -> unknown" {
  [ "$(db_kind nginx:1.27)" = unknown ]
}
@test "discover_docker lists test container with named volume and spaced unicode bind" {
  out="$(discover_docker)"
  c="$(jq -c '.[] | select(.name=="vpsbk-test-a")' <<<"$out")"
  [ -n "$c" ]
  [ "$(jq -r '.image' <<<"$c")" = busybox ]
  [ "$(jq -r '.compose_project' <<<"$c")" = demo ]
  jq -e '.mounts[] | select(.type=="volume" and .source=="vpsbk-test-vol" and .destination=="/data" and .rw==true)' <<<"$c" >/dev/null
  jq -e '.mounts[] | select(.type=="bind" and .source=="/tmp/vpsbk dir é" and .rw==false)' <<<"$c" >/dev/null
  jq -e '.ports[] | select(.host==18555 and .container==80 and .proto=="tcp")' <<<"$c" >/dev/null
}
@test "discover_docker has image_digest field and state running" {
  c="$(discover_docker | jq -c '.[] | select(.name=="vpsbk-test-a")')"
  [ "$(jq -r '.state' <<<"$c")" = running ]
  jq -e 'has("image_digest")' <<<"$c" >/dev/null
}
@test "discover_docker returns [] when docker has no containers" {
  docker() { if [ "$1" = ps ]; then return 0; fi; command docker "$@"; }
  export -f docker
  [ "$(discover_docker | jq -c .)" = "[]" ]
}

@test "docker_inspect_all returns full inspect incl. Config.Env for the test container" {
  out="$(docker_inspect_all)"
  jq -e '.[] | select(.Name=="/vpsbk-test-a") | .Config | has("Env")' <<<"$out" >/dev/null
}
@test "DOCKER_NAME_FILTER restricts discovery" {
  [ "$(DOCKER_NAME_FILTER=vpsbk-test-a discover_docker | jq 'length')" = 1 ]
  [ "$(DOCKER_NAME_FILTER=no-such-container-xyz discover_docker | jq 'length')" = 0 ]
}
