#!/usr/bin/env bash
# Portainer: stream its /data volume to a tarball (no host path mounting, works from any context).
plugin_matches() {
  local e="$1"
  [ "$(_scope "$e")" = docker ] && jq -r .image <<<"$e" | grep -qi 'portainer/portainer'
}

plugin_dump() {
  local e="$1" out="$2" vol
  vol="$(jq -r '[.mounts[]? | select(.type=="volume" and .destination=="/data")][0].source // empty' <<<"$e")"
  [ -n "$vol" ] || { log_error "portainer: no /data volume found"; return 1; }
  docker run --rm -v "$vol:/v:ro" busybox tar czf - -C /v . > "$out/volume.tgz" || return 1
  [ -s "$out/volume.tgz" ] || return 1
  write_meta "$out" portainer OK '{}' "volume $vol"
}

plugin_restore_pre() {
  local e="$1" d="$2" vol
  vol="$(jq -r '[.mounts[]? | select(.type=="volume" and .destination=="/data")][0].source // empty' <<<"$e")"
  [ -n "$vol" ] || return 1
  docker run --rm -i -v "$vol:/v" busybox tar xzf - -C /v < "$d/volume.tgz"
}
