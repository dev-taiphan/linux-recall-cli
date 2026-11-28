#!/usr/bin/env bash
# PostgreSQL: pg_dumpall (consistent). Docker: credentials stay inside the container env.
_PG_ROWS_Q="select table_schema||'.'||table_name||'|'||(xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text from information_schema.tables where table_type='BASE TABLE' and table_schema not in ('pg_catalog','information_schema')"

plugin_matches() {
  local e="$1"
  if [ "$(_scope "$e")" = host ]; then _host_has_proc "$e" postgres
  else [ "$(_scope "$e")" = docker ] && [ "$(db_kind "$(jq -r .image <<<"$e")")" = postgres ]; fi
}

plugin_dump() {
  local e="$1" out="$2" c db rows='{}' dbs line
  if [ "$(_scope "$e")" = host ]; then
    runuser -u postgres -- pg_dumpall > "$out/dump.sql" || return 1
    write_meta "$out" postgres OK '{}' "host-native; row counts not collected"; return 0
  fi
  c="$(_cname "$e")"
  docker exec "$c" sh -c 'PGUSER="${POSTGRES_USER:-postgres}" pg_dumpall' > "$out/dump.sql" || return 1
  dbs="$(docker exec "$c" sh -c 'psql -U "${POSTGRES_USER:-postgres}" -At -d postgres -c "select datname from pg_database where not datistemplate"')" || return 1
  while IFS= read -r db; do
    [ -n "$db" ] || continue
    line="$(docker exec -e DB="$db" -e Q="$_PG_ROWS_Q" "$c" sh -c 'psql -U "${POSTGRES_USER:-postgres}" -At -d "$DB" -c "$Q"' 2>/dev/null \
      | jq -Rn --arg db "$db" '[inputs|select(length>0)|split("|")|{key:($db+"."+.[0]),value:(.[1]|tonumber)}]|from_entries')" || line=''
    [ -n "$line" ] || line='{}'
    rows="$(jq -c -n --argjson a "$rows" --argjson b "$line" '$a+$b')"
  done <<<"$dbs"
  write_meta "$out" postgres OK "$rows"
}

# Import the dump into a FRESH container (hook runs only for containers created in this restore run).
plugin_restore() {
  local e="$1" d="$2" c rc err
  [ "$(_scope "$e")" = docker ] || return 0
  c="$(_cname "$e")"
  wait_ready "$c" 'pg_isready -U "${POSTGRES_USER:-postgres}"' || return 1
  err="$(mktemp)"
  docker exec -i "$c" sh -c 'psql -U "${POSTGRES_USER:-postgres}" -d postgres -q -v ON_ERROR_STOP=0' < "$d/dump.sql" >/dev/null 2>"$err"; rc=$?
  grep -v 'already exists' "$err" | head -n 5 >&2 || true
  rm -f "$err"
  [ "$rc" -ne 2 ]
}
