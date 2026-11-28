#!/usr/bin/env bash
# Infisical (also the custom 'awa-identity' image): its DB is covered by the postgres plugin, but the
# secrets in it are unreadable without ENCRYPTION_KEY. Save the key material from the container env.
plugin_matches() {
  local e="$1"
  [ "$(_scope "$e")" = docker ] && jq -r .image <<<"$e" | grep -qiE 'infisical|awa-identity'
}

plugin_dump() {
  local e="$1" out="$2" c env_json
  c="$(_cname "$e")"
  env_json="$(docker inspect "$c" --format '{{json .Config.Env}}')" || return 1
  ( umask 077
    jq -r '.[] | select(test("^(ENCRYPTION_KEY|AUTH_SECRET|JWT_[A-Z_]*SECRET|DB_CONNECTION_URI|REDIS_URL|SITE_URL)="))' <<<"$env_json" > "$out/secrets.env" )
  chmod 600 "$out/secrets.env"
  if ! grep -q '^ENCRYPTION_KEY=' "$out/secrets.env"; then
    log_error "ENCRYPTION_KEY not found in container $c: stored secrets would be unrecoverable"
    return 1
  fi
  write_meta "$out" infisical OK '{}' "key material saved (mode 600)"
}
