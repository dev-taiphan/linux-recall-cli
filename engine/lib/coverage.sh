#!/usr/bin/env bash
# Coverage report: is every piece of state either under a backup path or owned by a successful dump plugin?
# Output: "<COVERED|UNCOVERED|EXCLUDED> <kind> <ref> [(owner)]"; exit 2 if anything UNCOVERED.
# Needs: common.sh, discover_host.sh (host_service_paths), manifest.sh (DOCKER_ROOT).

_path_covered() { # _path_covered <path> <paths_file>
  local p="${1%/}" line
  while IFS= read -r line; do
    line="${line%/}"; [ -n "$line" ] || continue
    case "$line" in \#*) continue ;; esac
    if [ "$p" = "$line" ] || [[ "$p" == "$line"/* ]]; then return 0; fi
  done < "$2"
  return 1
}

_plugin_ok_for() { # _plugin_ok_for <dump_dir> <container name>
  local n; n="$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' '_')"
  local m
  for m in "$1"/*/"$n"/meta.json; do
    [ -f "$m" ] && [ "$(jq -r .status "$m")" = OK ] && return 0
  done
  return 1
}

_plugin_kind_ok() { # any OK plugin dir of this plugin name (host-native DBs)
  local m
  for m in "$1"/"$2"/*/meta.json; do
    [ -f "$m" ] && [ "$(jq -r .status "$m")" = OK ] && return 0
  done
  return 1
}

_bind_excluded() {
  case "$1" in
    /var/run|/var/run/*|/run|/run/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/etc/localtime|/etc/timezone) return 0 ;;
  esac
  return 1
}

_pkg_managed_bin() {
  case "$1" in
    /usr/local/*) return 1 ;;
    /usr/*|/bin/*|/sbin/*|/lib/*|/lib64/*|/snap/*) return 0 ;;
  esac
  return 1
}

# coverage_report <inventory.json> <backup_paths_file> <dump_dir>
coverage_report() {
  local inv="$1" paths="$2" dump="$3" uncovered=0
  local c mount kind src dst name hostpath unit p bin proc owner seen=""

  while IFS= read -r c; do
    [ -n "$c" ] || continue
    name="$(jq -r .name <<<"$c")"
    while IFS= read -r mount; do
      [ -n "$mount" ] || continue
      kind="$(jq -r .type <<<"$mount")"; src="$(jq -r .source <<<"$mount")"
      case "$kind" in
        volume) hostpath="$DOCKER_ROOT/volumes/$src/_data" ;;
        bind)   hostpath="$src"
                if _bind_excluded "$src"; then echo "EXCLUDED bind $src ($name)"; continue; fi ;;
        *) continue ;;
      esac
      if _path_covered "$hostpath" "$paths" || _plugin_ok_for "$dump" "$name"; then
        echo "COVERED $kind $src ($name)"
      else
        echo "UNCOVERED $kind $src ($name)"; uncovered=1
      fi
    done < <(jq -c '.mounts[]?' <<<"$c")
  done < <(jq -c '.docker[]?' "$inv")

  # host processes
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    proc="$(jq -r .process <<<"$c")"; bin="$(jq -r '.binary // ""' <<<"$c")"
    [ -n "$bin" ] || continue
    case " $seen " in *" $proc:$bin "*) continue ;; esac
    seen="$seen $proc:$bin"
    if _pkg_managed_bin "$bin"; then echo "EXCLUDED process $proc (package-managed $bin)"
    elif _path_covered "$bin" "$paths"; then echo "COVERED process $proc ($bin)"
    else echo "UNCOVERED process $proc ($bin)"; uncovered=1; fi
  done < <(jq -c '.host.listening[]?' "$inv")

  # custom systemd units: their config/data dirs
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    [ -f "/etc/systemd/system/$unit" ] && [ ! -L "/etc/systemd/system/$unit" ] || continue
    while IFS= read -r p; do
      [ -d "$p" ] || continue
      _pkg_managed_bin "$p/" && continue   # /usr/bin etc. are owned by apt, rebuilt on restore
      owner=""
      case "$p" in
        /var/lib/postgresql*) owner=postgres ;; /var/lib/mysql*) owner=mysql ;;
        /var/lib/mongodb*) owner=mongo ;; /var/lib/redis*) owner=redis ;;
      esac
      if _path_covered "$p" "$paths" || { [ -n "$owner" ] && _plugin_kind_ok "$dump" "$owner"; }; then
        echo "COVERED path $p ($unit)"
      else
        echo "UNCOVERED path $p ($unit)"; uncovered=1
      fi
    done < <(host_service_paths "$unit")
  done < <(jq -r '.host.systemd_enabled[]?' "$inv")

  [ "$uncovered" -eq 0 ] || return 2
}
