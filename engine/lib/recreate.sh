#!/usr/bin/env bash
# Recreate containers from a saved `docker inspect` array. Source after common.sh, discover_docker.sh, plugins.sh.
# Compose labels are dropped on purpose (containers are recreated directly, not through compose).

read -r -d '' _CREATE_JQ <<'JQ' || true
. as $c | ($c.Config) as $cfg | ($c.HostConfig) as $h
| ($c.Name | ltrimstr("/")) as $name
| (($h.NetworkMode // "default")) as $nm
| ($c.Id[0:12]) as $sid
| ( ($cfg.Entrypoint // []) ) as $ep
| ( if $has_ie and ($ep != ($ie // [])) then true else false end ) as $ep_diff
| (
  "--name", $name,
  (if ($cfg.Hostname // "") != "" and $cfg.Hostname != $sid then ("--hostname", $cfg.Hostname) else empty end),
  (if ($cfg.User // "") != "" then ("--user", $cfg.User) else empty end),
  (if ($cfg.WorkingDir // "") != "" then ("-w", $cfg.WorkingDir) else empty end),
  (if (($h.RestartPolicy.Name // "no") != "no") and (($h.RestartPolicy.Name // "") != "")
     then ("--restart", ($h.RestartPolicy.Name + (if $h.RestartPolicy.Name == "on-failure" and (($h.RestartPolicy.MaximumRetryCount // 0) > 0) then ":\($h.RestartPolicy.MaximumRetryCount)" else "" end)))
     else empty end),
  (if $h.Privileged then "--privileged" else empty end),
  (($h.CapAdd // [])[] | ("--cap-add", .)),
  (($h.CapDrop // [])[] | ("--cap-drop", .)),
  (($h.SecurityOpt // [])[] | ("--security-opt", .)),
  (($h.Devices // [])[] | ("--device", "\(.PathOnHost):\(.PathInContainer):\(.CgroupPermissions)")),
  (($h.ExtraHosts // [])[] | ("--add-host", .)),
  (($h.Dns // [])[] | ("--dns", .)),
  (if ($h.Memory // 0) > 0 then ("--memory", ($h.Memory | tostring)) else empty end),
  (if ($h.NanoCpus // 0) > 0 then ("--cpus", (($h.NanoCpus / 1000000000) | tostring)) else empty end),
  (if ($h.ShmSize // 67108864) != 67108864 then ("--shm-size", ($h.ShmSize | tostring)) else empty end),
  (($cfg.Env // [])[] | ("-e", .)),
  (($cfg.Labels // {}) | to_entries[] | select(.key | startswith("com.docker.compose.") | not) | ("-l", "\(.key)=\(.value)")),
  (($c.Mounts // [])[] | select(.Type == "volume" or .Type == "bind")
     | ("-v", "\(if .Type == "volume" then .Name else .Source end):\(.Destination)\(if .RW then "" else ":ro" end)")),
  (($h.PortBindings // {}) | to_entries[] | .key as $k | (.value // [])[]
     | ("-p", ((if ((.HostIp // "") == "" or .HostIp == "0.0.0.0" or .HostIp == "::") then "" else .HostIp + ":" end) + (.HostPort // "") + ":" + $k))),
  (if ($nm == "default" or $nm == "bridge" or ($nm | startswith("container:"))) then empty
   elif ($nm == "host" or $nm == "none") then ("--network", $nm)
   else ("--network", $nm),
        ((($c.NetworkSettings.Networks[$nm].Aliases // [])[]) | select(. != $sid) | ("--network-alias", .)) end),
  (if $ep_diff then ("--entrypoint", (if ($ep | length) > 0 then $ep[0] else "" end)) else empty end),
  $cfg.Image,
  (if $ep_diff and ($ep | length) > 1 then $ep[1:][] else empty end),
  (($cfg.Cmd // [])[])
) | tostring + "\u0000"
JQ

# docker_create_args <inspect_one_json> [image_entrypoint_json]  -> NUL-separated args for `docker create`
docker_create_args() {
  local has=false ie=null
  if [ $# -ge 2 ]; then has=true; ie="${2:-null}"; fi
  jq -j --argjson has_ie "$has" --argjson ie "$ie" "$_CREATE_JQ" <<<"$1"
}

# docker_extra_networks <inspect_one_json>: lines "<network> <alias>..." for non-primary, non-default networks.
docker_extra_networks() {
  jq -r '
    (.HostConfig.NetworkMode // "default") as $nm
    | (.Id[0:12]) as $sid
    | .NetworkSettings.Networks // {} | to_entries[]
    | select(.key != $nm and .key != "bridge" and .key != "host" and .key != "none")
    | ([.key] + [(.value.Aliases // [])[] | select(. != $sid)]) | join(" ")' <<<"$1"
}

RESTORE_CREATED=()   # container names created during this run

_safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# db_data_mount_sources <inventory entry json> <docker_root>: host paths of the DB engine's DATA dirs only
# (config/init/cert mounts are NOT included, so they are still restored from files).
db_data_mount_sources() {
  jq -r --arg root "$2" '.mounts[]?
    | select(.destination | test("^(/var/lib/postgresql(/data)?|/var/lib/mysql|/var/lib/redis|/data|/data/db|/bitnami/[^/]+(/data)?)$"))
    | if .type == "bind" then .source elif .type == "volume" then "\($root)/volumes/\(.source)" else empty end' <<<"$1"
}

# images that must not act on the real world from a rehearsal (CI runners, tunnels)
_isolated_skip_image() {
  local b="${1%%@*}"; b="${b##*/}"; b="${b%%:*}"
  case "$b" in gitlab-runner|cloudflared) return 0 ;; esac
  return 1
}

# _run_hooks <restore_pre|restore> <dumps_dir> <inventory.json> <names...>: plugin hooks for the given containers
_run_hooks() {
  local phase="$1" dumps="$2" inv="$3" name d plugin entry rc=0
  shift 3
  for name in "$@"; do
    for d in "$dumps"/*/"$(_safe "$name")"; do
      [ -d "$d" ] || continue
      [ "$(jq -r .status "$d/meta.json" 2>/dev/null)" = OK ] || continue
      plugin="$(basename "$(dirname "$d")")"
      entry="$(jq -c --arg n "$name" '.docker[]? | select(.name==$n) | . + {scope:"docker"}' "$inv")"
      [ -n "$entry" ] || continue
      ( source "$PLUGINS_DIR/$plugin.sh"
        if [ "$(type -t "plugin_$phase")" = function ]; then "plugin_$phase" "$entry" "$d"; fi ) || { log_error "plugin $plugin $phase failed for $name"; rc=1; }
    done
  done
  return $rc
}

# restore_containers <docker-inspect.json> <inventory.json> <dumps_dir>
# networks -> volumes -> images (digest, retagged) -> create -> pre-hooks -> start DATABASES -> import dumps ->
# start everything else -> remaining hooks. Existing containers are left alone (idempotent); dumps are only
# imported into containers created in THIS run. RESTORE_ISOLATED=1 (rehearsal): runners/tunnels are not started,
# every container gets restart=no, and originals are recorded in $ISOLATED_LIST for `restore.sh --activate`.
restore_containers() {
  local ins="$1" inv="$2" dumps="$3" rc=0 n v json name img ie digest line net pol
  RESTORE_CREATED=()
  while read -r n; do
    [ -n "$n" ] || continue
    docker network inspect "$n" >/dev/null 2>&1 || { log_info "creating network $n"; docker network create "$n" >/dev/null || rc=1; }
  done < <(jq -r '.[] | .NetworkSettings.Networks // {} | keys[]' "$ins" | sort -u | grep -vxE 'bridge|host|none' || true)
  while read -r v; do
    [ -n "$v" ] && docker volume create "$v" >/dev/null
  done < <(jq -r '.[] | .Mounts[]? | select(.Type=="volume") | .Name' "$ins" | sort -u)

  while IFS= read -r json; do
    name="$(jq -r '.Name | ltrimstr("/")' <<<"$json")"
    img="$(jq -r '.Config.Image' <<<"$json")"
    if docker inspect "$name" >/dev/null 2>&1; then log_info "container $name already exists; skipping"; continue; fi
    if ! docker image inspect "$img" >/dev/null 2>&1; then
      digest="$(jq -r --arg n "$name" '.docker[]? | select(.name==$n) | .image_digest // ""' "$inv")"
      if [ -n "$digest" ] && docker pull -q "$digest" >/dev/null 2>&1; then docker tag "$digest" "$img" >/dev/null 2>&1 || true
      else log_warn "digest pull unavailable for $name; pulling $img"; docker pull -q "$img" >/dev/null || { log_error "cannot pull $img"; rc=1; continue; }; fi
    fi
    ie="$(docker image inspect "$img" --format '{{json .Config.Entrypoint}}' 2>/dev/null || echo null)"
    local args=(); mapfile -d '' -t args < <(docker_create_args "$json" "$ie")
    if ! docker create "${args[@]}" >/dev/null; then log_error "docker create failed for $name"; rc=1; continue; fi
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      read -r net rest <<<"$line"
      local aliasargs=(); for a in $rest; do aliasargs+=(--alias "$a"); done
      docker network connect "${aliasargs[@]}" "$net" "$name" >/dev/null 2>&1 || log_warn "could not connect $name to $net"
    done < <(docker_extra_networks "$json")
    if [ "${RESTORE_ISOLATED:-0}" = 1 ]; then
      pol="$(jq -r '.HostConfig.RestartPolicy.Name // "no"' <<<"$json")"; [ -n "$pol" ] || pol=no
      docker update --restart no "$name" >/dev/null 2>&1 || true
      [ -z "${ISOLATED_LIST:-}" ] || { mkdir -p "$(dirname "$ISOLATED_LIST")"; echo "container $name $pol" >> "$ISOLATED_LIST"; }
    fi
    RESTORE_CREATED+=("$name")
  done < <(jq -c '.[]' "$ins")

  local dbs=() others=()
  for name in "${RESTORE_CREATED[@]}"; do
    img="$(jq -r --arg n "$name" '.[] | select((.Name|ltrimstr("/"))==$n) | .Config.Image' "$ins")"
    if [ "$(db_kind "$img")" != unknown ]; then dbs+=("$name"); else others+=("$name"); fi
  done

  _run_hooks restore_pre "$dumps" "$inv" "${RESTORE_CREATED[@]}" || rc=1
  for name in "${dbs[@]}"; do docker start "$name" >/dev/null || { log_error "cannot start $name"; rc=1; }; done
  _run_hooks restore "$dumps" "$inv" "${dbs[@]}" || rc=1            # import BEFORE any app can seed/migrate the DB
  for name in "${others[@]}"; do
    img="$(jq -r --arg n "$name" '.[] | select((.Name|ltrimstr("/"))==$n) | .Config.Image' "$ins")"
    if [ "${RESTORE_ISOLATED:-0}" = 1 ] && _isolated_skip_image "$img"; then log_info "isolated: not starting $name ($img)"; continue; fi
    docker start "$name" >/dev/null || { log_error "cannot start $name"; rc=1; }
  done
  _run_hooks restore "$dumps" "$inv" "${others[@]}" || rc=1
  return $rc
}

# filter_containers <inspect.json> <exclude csv> <only csv>: the inspect array minus excluded names, restricted to --only names
filter_containers() {
  jq -c --arg ex "$2" --arg on "$3" '
    ($ex | split(",") | map(select(length > 0))) as $e
    | ($on | split(",") | map(select(length > 0))) as $o
    | map(select((.Name | ltrimstr("/")) as $n | (($e | index($n)) | not) and (($o | length) == 0 or ($o | index($n)))))' "$1"
}
