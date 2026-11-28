#!/usr/bin/env bash
# MongoDB: mongodump --archive --gzip (creds from container env, never on host argv).
plugin_matches() {
  local e="$1"
  if [ "$(_scope "$e")" = host ]; then _host_has_proc "$e" mongod
  else [ "$(_scope "$e")" = docker ] && [ "$(db_kind "$(jq -r .image <<<"$e")")" = mongo ]; fi
}

plugin_dump() {
  local e="$1" out="$2" c rows
  if [ "$(_scope "$e")" = host ]; then
    mongodump --archive --gzip > "$out/dump.archive.gz" || return 1
    write_meta "$out" mongo OK '{}' "host-native; row counts not collected"; return 0
  fi
  c="$(_cname "$e")"
  docker exec "$c" sh -c 'mongodump --archive --gzip ${MONGO_INITDB_ROOT_USERNAME:+--username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin}' \
    > "$out/dump.archive.gz" || return 1
  rows="$(docker exec "$c" sh -c 'mongosh --quiet ${MONGO_INITDB_ROOT_USERNAME:+-u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin} --eval "const r={};db.adminCommand({listDatabases:1}).databases.forEach(d=>{const x=db.getSiblingDB(d.name);x.getCollectionNames().forEach(c=>r[d.name+\".\"+c]=x[c].countDocuments({}))});print(JSON.stringify(r))"' 2>/dev/null | tail -n1)" || rows=''
  write_meta "$out" mongo OK "${rows:-}"
}

plugin_restore() {
  local e="$1" d="$2" c
  [ "$(_scope "$e")" = docker ] || return 0
  c="$(_cname "$e")"
  wait_ready "$c" 'mongosh --quiet --eval "1" || mongo --quiet --eval "1"' || return 1
  docker exec -i "$c" sh -c 'mongorestore --archive --gzip --drop ${MONGO_INITDB_ROOT_USERNAME:+--username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin}' < "$d/dump.archive.gz"
}
