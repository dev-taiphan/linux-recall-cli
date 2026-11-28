#!/usr/bin/env bash
# SQLite files: online-consistent copy with .backup.
plugin_matches() { [ "$(_scope "$1")" = sqlite ] && [ -f "$(jq -r .path <<<"$1")" ]; }

plugin_dump() {
  local e="$1" out="$2" f name rows='{}' t n
  f="$(jq -r .path <<<"$e")"; name="$(basename "$f")"
  sqlite3 "$f" ".backup '$out/$name'" || return 1
  for t in $(sqlite3 "$out/$name" "select name from sqlite_master where type='table' and name not like 'sqlite_%'"); do
    n="$(sqlite3 "$out/$name" "select count(*) from \"$t\"")"
    rows="$(jq -c --arg t "$t" --argjson n "$n" '. + {($t):$n}' <<<"$rows")"
  done
  jq -cn --arg p "$f" --argjson r "$rows" '{path:$p,rows:$r}' > "$out/origin.json"
  write_meta "$out" sqlite OK "$rows"
}

# plugin_restore_host <dump_dir>: put the consistent copy back at its original path (under RESTORE_TARGET).
plugin_restore_host() {
  local d="$1" p
  p="$(jq -r .path "$d/origin.json")"
  mkdir -p "$(dirname "${RESTORE_TARGET:-}$p")"
  rm -f "${RESTORE_TARGET:-}$p-wal" "${RESTORE_TARGET:-}$p-shm" "${RESTORE_TARGET:-}$p-journal"   # a stale WAL would be replayed over the clean copy
  cp "$d/$(basename "$p")" "${RESTORE_TARGET:-}$p"
}
