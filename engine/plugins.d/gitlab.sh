#!/usr/bin/env bash
# GitLab CE/EE (Docker): application backup + config secrets (useless to restore without gitlab-secrets.json).
plugin_matches() {
  local e="$1" base
  [ "$(_scope "$e")" = docker ] || return 1
  base="$(jq -r .image <<<"$e")"; base="${base%%@*}"; base="${base##*/}"; base="${base%%:*}"
  [ "$base" = gitlab-ce ] || [ "$base" = gitlab-ee ]
}

plugin_dump() {
  local e="$1" out="$2" c tar
  c="$(_cname "$e")"
  docker exec "$c" gitlab-backup create STRATEGY=copy SKIP=artifacts,registry >/dev/null || { log_error "gitlab-backup create failed"; return 1; }
  tar="$(docker exec "$c" sh -c 'ls -t /var/opt/gitlab/backups/*_gitlab_backup.tar | head -n1')"
  [ -n "$tar" ] || { log_error "no gitlab backup tar produced"; return 1; }
  docker cp "$c:$tar" "$out/gitlab_backup.tar" >/dev/null || { log_error "copy of gitlab backup tar failed"; return 1; }
  docker cp "$c:/etc/gitlab/gitlab-secrets.json" "$out/gitlab-secrets.json" >/dev/null 2>&1 \
    || { log_error "gitlab-secrets.json missing: backup would be unrestorable"; return 1; }
  docker cp "$c:/etc/gitlab/gitlab.rb" "$out/gitlab.rb" >/dev/null 2>&1 || log_warn "gitlab.rb not copied"
  chmod 600 "$out/gitlab-secrets.json"
  # keep only the newest app backup inside the container so it does not grow forever
  docker exec "$c" sh -c 'ls -t /var/opt/gitlab/backups/*_gitlab_backup.tar | tail -n +2 | xargs -r rm -f' >/dev/null 2>&1 || true
  write_meta "$out" gitlab OK '{}' "app backup + secrets"
}

# Restore GitLab app data from the saved backup tar (needs the container running; takes minutes).
plugin_restore() {
  local e="$1" d="$2" c
  c="$(_cname "$e")"
  docker cp "$d/gitlab-secrets.json" "$c:/etc/gitlab/gitlab-secrets.json" >/dev/null || return 1
  [ ! -f "$d/gitlab.rb" ] || docker cp "$d/gitlab.rb" "$c:/etc/gitlab/gitlab.rb" >/dev/null || true
  wait_ready "$c" 'gitlab-ctl status' 900 || return 1
  docker cp "$d/gitlab_backup.tar" "$c:/var/opt/gitlab/backups/restored_gitlab_backup.tar" >/dev/null || return 1
  docker exec "$c" chown git:git /var/opt/gitlab/backups/restored_gitlab_backup.tar || return 1
  docker exec "$c" gitlab-ctl stop puma >/dev/null || true
  docker exec "$c" gitlab-ctl stop sidekiq >/dev/null || true
  docker exec "$c" gitlab-backup restore BACKUP=restored force=yes || return 1
  docker exec "$c" gitlab-ctl reconfigure >/dev/null || return 1
  docker exec "$c" gitlab-ctl restart >/dev/null
}
