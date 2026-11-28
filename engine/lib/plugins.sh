#!/usr/bin/env bash
# Plugin framework. Source after common.sh and discover_docker.sh.
# Contract per plugins.d/<name>.sh:
#   plugin_matches <entry_json>            exit 0 if this plugin handles the entry
#   plugin_dump    <entry_json> <out_dir>  write dump files + meta.json (via write_meta); non-zero = FAILED
#   plugin_restore <entry_json> <dump_dir> (Task 9)
# Entry JSON carries .scope = docker|host|sqlite.

PLUGINS_DIR="${PLUGINS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../plugins.d" && pwd)}"

# write_meta <dir> <kind> <status OK|FAILED> [rows_json] [note]
write_meta() {
  local dir="$1" kind="$2" status="$3" rows="${4:-}" note="${5:-}" bytes
  [ -n "$rows" ] || rows='{}'
  jq -e . >/dev/null 2>&1 <<<"$rows" || rows='{}'
  bytes="$(du -sb "$dir" 2>/dev/null | cut -f1)"
  jq -n --arg k "$kind" --arg s "$status" --argjson r "$rows" --arg n "$note" --argjson b "${bytes:-0}" \
    '{kind:$k,status:$s,rows:$r,bytes:$b,note:$n}' > "$dir/meta.json"
}

_safe_name() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# _dump_with_timeout <plugin_file> <entry> <dir>: run plugin_dump; kill it (and its children) after PLUGIN_TIMEOUT seconds.
_dump_with_timeout() {
  local plugin="$1" entry="$2" dir="$3" t="${PLUGIN_TIMEOUT:-3600}" pid wd rc
  ( source "$plugin"; plugin_dump "$entry" "$dir" ) &
  pid=$!
  # watchdog polls a flag instead of one long sleep, so it exits by itself (no signals, no stray "Terminated" noise)
  ( n=$((t * 5)); while [ "$n" -gt 0 ]; do [ -e "$dir/.done" ] && exit 0; sleep 0.2; n=$((n - 1)); done
    touch "$dir/.timeout"; pkill -TERM -P "$pid" 2>/dev/null; kill -TERM "$pid" 2>/dev/null ) 3>&- &
  wd=$!
  wait "$pid"; rc=$?
  touch "$dir/.done"; wait "$wd" 2>/dev/null; rm -f "$dir/.done"
  return "$rc"
}

# run_plugins <inventory.json> <out_dir>: returns number of FAILED dumps (capped at 100); never aborts early.
run_plugins() {
  local inv="$1" out="$2" failed=0 entry plugin pname name dir
  mkdir -p "$out"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    for plugin in "$PLUGINS_DIR"/*.sh; do
      [ -e "$plugin" ] || continue
      pname="$(basename "$plugin" .sh)"
      ( source "$plugin"; plugin_matches "$entry" ) 2>/dev/null || continue
      name="$(_safe_name "$(jq -r '.name // .scope' <<<"$entry")")"
      dir="$out/$pname/$name"; mkdir -p "$dir"
      log_info "plugin $pname: dumping $name"
      if ! _dump_with_timeout "$plugin" "$entry" "$dir"; then
        failed=$((failed+1)); log_error "plugin $pname failed for $name"
        if [ -e "$dir/.timeout" ]; then rm -f "$dir/.timeout"; write_meta "$dir" "$pname" FAILED '{}' "timeout after ${PLUGIN_TIMEOUT:-3600}s"
        else write_meta "$dir" "$pname" FAILED '{}' "dump command failed"; fi
      elif [ ! -s "$dir/meta.json" ]; then
        failed=$((failed+1)); write_meta "$dir" "$pname" FAILED '{}' "plugin wrote no meta"
      elif [ "$(jq -r .status "$dir/meta.json")" != OK ]; then
        failed=$((failed+1))
      fi
    done
  done < <(jq -c '
      (.docker[]? | . + {scope:"docker"}),
      ((.host // {}) | {scope:"host", name:"host", listening:(.listening // []), systemd_enabled:(.systemd_enabled // [])}),
      (.sqlite_files[]? | {scope:"sqlite", path:., name:.})' "$inv")
  [ "$failed" -le 100 ] || failed=100
  return "$failed"
}

# helpers for plugins
_scope() { jq -r '.scope // "docker"' <<<"$1"; }
_cname() { jq -r '.name' <<<"$1"; }
_host_has_proc() { jq -e --arg p "$2" '.listening[]? | select(.process==$p)' <<<"$1" >/dev/null; }

# wait_ready <container> <shell-command> [timeout_s=180]: poll until the command succeeds inside the container.
wait_ready() {
  local c="$1" cmd="$2" t="${3:-180}" i
  for i in $(seq 1 "$t"); do
    docker exec "$c" sh -c "$cmd" >/dev/null 2>&1 && return 0
    sleep 1
  done
  log_error "container $c not ready after ${t}s"
  return 1
}
