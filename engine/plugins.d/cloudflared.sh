#!/usr/bin/env bash
# cloudflared (host service): tunnel identity. CF_ROOT is a test hook for the filesystem root.
plugin_matches() {
  local e="$1"
  [ "$(_scope "$e")" = host ] || return 1
  _host_has_proc "$e" cloudflared || jq -e '.systemd_enabled[]? | select(.=="cloudflared.service")' <<<"$e" >/dev/null
}

plugin_dump() {
  local e="$1" out="$2" r="${CF_ROOT:-}" unit="" token="" d have_creds=0
  for d in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
    [ -f "$r$d/cloudflared.service" ] && { unit="$r$d/cloudflared.service"; break; }
  done
  if [ -n "$unit" ]; then
    cp "$unit" "$out/cloudflared.service"
    token="$(sed -n 's/^ExecStart=.*\(--token\|service install\)[ =]\([^ ]*\).*/\2/p' "$unit" | head -n1)"
  fi
  for d in /etc/cloudflared /root/.cloudflared; do
    if [ -d "$r$d" ]; then mkdir -p "$out$d"; cp -a "$r$d/." "$out$d/"; have_creds=1; fi
  done
  if [ -n "$token" ]; then
    ( umask 077; printf '%s' "$token" > "$out/token.txt" ); chmod 600 "$out/token.txt"
  fi
  if [ -z "$token" ] && [ "$have_creds" = 0 ]; then
    log_error "cloudflared: no tunnel token or credentials found; tunnel could not be re-created"
    return 1
  fi
  write_meta "$out" cloudflared OK '{}' "token and config saved (mode 600 token)"
}

# plugin_restore_host <dump_dir>: put tunnel config/unit back; enable the service when restoring onto the real root.
plugin_restore_host() {
  local d="$1" r="${RESTORE_TARGET:-}" x
  for x in etc/cloudflared root/.cloudflared; do
    [ -d "$d/$x" ] || continue
    mkdir -p "$r/$x"; cp -a "$d/$x/." "$r/$x/"
  done
  if [ -f "$d/cloudflared.service" ]; then
    mkdir -p "$r/etc/systemd/system"; cp "$d/cloudflared.service" "$r/etc/systemd/system/cloudflared.service"
    if [ "${RESTORE_ISOLATED:-0}" = 1 ]; then
      [ -z "${ISOLATED_LIST:-}" ] || { mkdir -p "$(dirname "$ISOLATED_LIST")"; echo "unit cloudflared.service" >> "$ISOLATED_LIST"; }
      log_info "isolated: cloudflared NOT enabled (it would join the live tunnel)"
    elif [ -z "$r" ] || [ "$r" = / ]; then
      systemctl daemon-reload && systemctl enable --now cloudflared.service || log_warn "cloudflared service did not start"
    fi
  fi
}
