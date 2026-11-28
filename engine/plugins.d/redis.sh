#!/usr/bin/env bash
# Redis: BGSAVE, wait for completion, copy the RDB. Password (if any) is read inside the container.
_RD_PRE='P="${REDIS_PASSWORD:-$(printf %s "$REDIS_ARGS" | sed -n "s/.*--requirepass \([^ ]*\).*/\1/p")}"; [ -n "$P" ] && export REDISCLI_AUTH="$P"; '

plugin_matches() {
  local e="$1"
  if [ "$(_scope "$e")" = host ]; then _host_has_proc "$e" redis-server
  else [ "$(_scope "$e")" = docker ] && [ "$(db_kind "$(jq -r .image <<<"$e")")" = redis ]; fi
}

_rd() { docker exec "$1" sh -c "$_RD_PRE"'redis-cli '"$2"; }

plugin_dump() {
  local e="$1" out="$2" c dir fn keys i
  if [ "$(_scope "$e")" = host ]; then
    redis-cli BGSAVE >/dev/null || return 1
    sleep 2
    cp /var/lib/redis/dump.rdb "$out/dump.rdb" || return 1
    write_meta "$out" redis OK '{}' "host-native"; return 0
  fi
  c="$(_cname "$e")"
  _rd "$c" BGSAVE >/dev/null || return 1
  sleep 0.3
  for i in $(seq 1 240); do
    _rd "$c" 'INFO persistence' | tr -d '\r' | grep -q '^rdb_bgsave_in_progress:0' && break
    sleep 0.5
  done
  _rd "$c" 'INFO persistence' | tr -d '\r' | grep -q '^rdb_last_bgsave_status:ok' || return 1
  dir="$(_rd "$c" 'CONFIG GET dir' | tr -d '\r' | sed -n 2p)"
  fn="$(_rd "$c" 'CONFIG GET dbfilename' | tr -d '\r' | sed -n 2p)"
  docker cp "$c:$dir/$fn" "$out/dump.rdb" >/dev/null || return 1
  keys="$(_rd "$c" DBSIZE | tr -d '\r')"
  write_meta "$out" redis OK "$(jq -cn --argjson k "${keys:-0}" '{keys:$k}')"
}

# Before the (created, not yet started) container starts: place dump.rdb into its /data mount.
plugin_restore_pre() {
  local e="$1" d="$2" type src
  [ "$(_scope "$e")" = docker ] || return 0
  type="$(jq -r '[.mounts[]? | select(.destination=="/data")][0].type // empty' <<<"$e")"
  src="$(jq -r '[.mounts[]? | select(.destination=="/data")][0].source // empty' <<<"$e")"
  case "$type" in
    volume) docker run --rm -i -v "$src:/data" busybox sh -c 'cat > /data/dump.rdb' < "$d/dump.rdb" ;;
    bind)   mkdir -p "$src" && cp "$d/dump.rdb" "$src/dump.rdb" ;;
    *)      log_error "redis: no /data mount; cannot preload dump.rdb"; return 1 ;;
  esac
}
