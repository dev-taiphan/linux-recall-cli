#!/usr/bin/env bash
# MySQL / MariaDB: mysqldump --single-transaction (consistent for InnoDB), exact row counts.
_MY_PRE='C=$(command -v mariadb || command -v mysql); D=$(command -v mariadb-dump || command -v mysqldump); export MYSQL_PWD="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}";'
_MY_Q1="SET SESSION group_concat_max_len=100000000; SELECT GROUP_CONCAT(CONCAT('SELECT ''',table_schema,'.',table_name,''', COUNT(*) FROM \`',table_schema,'\`.\`',table_name,'\`') SEPARATOR ' UNION ALL ') FROM information_schema.tables WHERE table_type='BASE TABLE' AND table_schema NOT IN ('mysql','information_schema','performance_schema','sys')"

plugin_matches() {
  local e="$1" k
  if [ "$(_scope "$e")" = host ]; then _host_has_proc "$e" mysqld || _host_has_proc "$e" mariadbd
  else
    [ "$(_scope "$e")" = docker ] || return 1
    k="$(db_kind "$(jq -r .image <<<"$e")")"
    [ "$k" = mysql ] || [ "$k" = mariadb ]
  fi
}

plugin_dump() {
  local e="$1" out="$2" c q rows='{}'
  if [ "$(_scope "$e")" = host ]; then
    mysqldump --single-transaction --routines --events --all-databases > "$out/dump.sql" || return 1
    write_meta "$out" mysql OK '{}' "host-native; row counts not collected"; return 0
  fi
  c="$(_cname "$e")"
  docker exec "$c" sh -c "$_MY_PRE"'$D -uroot --single-transaction --routines --events --all-databases' > "$out/dump.sql" || return 1
  q="$(docker exec -e Q="$_MY_Q1" "$c" sh -c "$_MY_PRE"'$C -uroot -N -B -e "$Q"' | tail -n1)" || return 1
  if [ -n "$q" ] && [ "$q" != NULL ]; then
    rows="$(docker exec -e Q="$q" "$c" sh -c "$_MY_PRE"'$C -uroot -N -B -e "$Q"' \
      | jq -Rn '[inputs|select(length>0)|split("\t")|{key:.[0],value:(.[1]|tonumber)}]|from_entries')" || rows='{}'
  fi
  write_meta "$out" mysql OK "$rows"
}

plugin_restore() {
  local e="$1" d="$2" c
  [ "$(_scope "$e")" = docker ] || return 0
  c="$(_cname "$e")"
  wait_ready "$c" "$_MY_PRE"'$C -uroot -e "select 1"' || return 1
  docker exec -i "$c" sh -c "$_MY_PRE"'$C -uroot' < "$d/dump.sql"
}
