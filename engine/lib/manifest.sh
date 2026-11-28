#!/usr/bin/env bash
# Manifest: a verifiable "photo" of the server state. Never reads secret files (only meta.json of dumps).

DOCKER_ROOT="${DOCKER_ROOT:-/var/lib/docker}"

# sha256_tree <dir>: hash over (relative path, content hash) of every regular file; order-independent of mtime.
sha256_tree() {
  ( cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1 )
}

_dirs_json() { # _dirs_json <paths_file>
  local p line json='{}' files bytes h
  while IFS= read -r line; do
    p="${line%/}"; [ -n "$p" ] || continue
    case "$p" in \#*) continue ;; esac
    [ -d "$p" ] || continue
    files="$(find "$p" -type f 2>/dev/null | wc -l)"
    bytes="$(du -sb "$p" 2>/dev/null | cut -f1)"
    h="$(sha256_tree "$p")"
    json="$(jq -c --arg p "$p" --argjson f "${files:-0}" --argjson b "${bytes:-0}" --arg h "$h" '. + {($p):{files:$f,bytes:$b,sha256_tree:$h}}' <<<"$json")"
  done < "$1"
  echo "$json"
}

_databases_json() { # _databases_json <dump_dir>
  local m key
  while IFS= read -r m; do
    key="$(basename "$(dirname "$(dirname "$m")")")/$(basename "$(dirname "$m")")"
    jq -c --arg k "$key" '{key:$k,value:{kind,status,rows}}' "$m"
  done < <(find "$1" -mindepth 3 -maxdepth 3 -name meta.json 2>/dev/null | sort) | jq -cs 'from_entries'
}

# build_manifest <inventory.json> <dump_dir> <paths_file>  -> manifest JSON on stdout
build_manifest() {
  local inv="$1" dump="$2" paths="$3" ip np
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)"
  np="$(cat /etc/netplan/*.yaml 2>/dev/null | sha256sum | cut -d' ' -f1)"
  jq -n \
    --slurpfile inv "$inv" \
    --argjson dirs "$(_dirs_json "$paths")" \
    --argjson databases "$(_databases_json "$dump")" \
    --arg created "$(date -u +%FT%TZ)" --arg ip "${ip:-}" --arg host "$(hostname)" --arg np "$np" '
    ($inv[0]) as $i
    | {
      version: 1,
      created: $created,
      host: {
        os: ($i.host.os // ""), kernel: ($i.host.kernel // ""),
        packages: [($i.host.packages // [])[] | {name,version,manual}],
        apt_sources: ($i.host.apt_sources // []),
        systemd_enabled: ($i.host.systemd_enabled // []),
        listening: ($i.host.listening // []),
        crontabs: ($i.host.crontabs // [])
      },
      docker: {
        containers: [($i.docker // [])[] | {name,image,image_digest,state,compose_project,mounts,ports}],
        volumes: [($i.docker // [])[] | .mounts[]? | select(.type=="volume") | .source] | unique
      },
      dirs: $dirs,
      databases: $databases,
      identity: {ip:$ip, hostname:$host, netplan_sha:$np}
    }'
}
