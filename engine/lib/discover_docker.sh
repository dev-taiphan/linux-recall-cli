#!/usr/bin/env bash
# Docker discovery. Source after common.sh.

# db_kind <image>: classify an image by its repository basename (exact, so redisinsight/pgadmin stay unknown).
db_kind() {
  local img="${1,,}" base
  img="${img%%@*}"; base="${img##*/}"; base="${base%%:*}"
  case "$base" in
    postgres|postgresql|pgvector|postgis|timescaledb) echo postgres ;;
    mysql) echo mysql ;;
    mariadb) echo mariadb ;;
    mongo|mongodb) echo mongo ;;
    redis|redis-stack|redis-stack-server|valkey) echo redis ;;
    influxdb) echo influx ;;
    clickhouse|clickhouse-server) echo clickhouse ;;
    *) echo unknown ;;
  esac
}

# _docker_ids: all container ids, optionally restricted by DOCKER_NAME_FILTER (used by tests and multi-tenant hosts).
_docker_ids() {
  local f=()
  [ -z "${DOCKER_NAME_FILTER:-}" ] || f=(--filter "name=$DOCKER_NAME_FILTER")
  docker ps -aq "${f[@]}" 2>/dev/null || true
}

# docker_inspect_all: full `docker inspect` array (needed to recreate containers on restore).
docker_inspect_all() {
  local ids; ids="$(_docker_ids)"
  [ -n "$ids" ] || { echo '[]'; return 0; }
  # shellcheck disable=SC2086
  docker inspect $ids | jq -c .
}

# discover_docker: JSON array describing every container (running or not).
discover_docker() {
  local ids
  ids="$(_docker_ids)"
  [ -n "$ids" ] || { echo '[]'; return 0; }
  local digests="{}" img d
  # image id -> repo digest (empty for locally built images)
  while read -r img; do
    d="$(docker image inspect "$img" --format '{{json .RepoDigests}}' 2>/dev/null || echo '[]')"
    digests="$(jq -c --arg k "$img" --argjson v "${d:-[]}" '. + {($k): ($v[0] // "")}' <<<"$digests")"
  done < <(docker inspect $ids --format '{{.Image}}' | sort -u)
  # shellcheck disable=SC2086
  docker inspect $ids | jq -c --argjson dg "$digests" '
    map({
      name: (.Name | ltrimstr("/")),
      id: .Id,
      image: .Config.Image,
      image_digest: ($dg[.Image] // ""),
      state: .State.Status,
      health: (.State.Health.Status // "none"),
      labels: (.Config.Labels // {}),
      mounts: [.Mounts[] | {type: .Type, source: (.Name // .Source), destination: .Destination, rw: .RW}],
      ports: [ (.NetworkSettings.Ports // {}) | to_entries[] | select(.value != null) | .key as $k
               | .value[] | {host: (.HostPort|tonumber), container: ($k|split("/")[0]|tonumber), proto: ($k|split("/")[1])} ]
               | unique,
      compose_project: (.Config.Labels["com.docker.compose.project"] // ""),
      compose_files: (.Config.Labels["com.docker.compose.project.config_files"] // "")
    })'
}
