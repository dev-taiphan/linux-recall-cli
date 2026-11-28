#!/usr/bin/env bats
setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/recreate.sh
  T="$BATS_TEST_TMPDIR"
  cat > "$T/inspect.json" <<'J'
{"Id":"abcdef1234567890abcdef","Name":"/zoraxy",
 "Config":{"Hostname":"myhost","User":"1000","WorkingDir":"/app","Image":"zoraxydocker/zoraxy:latest",
   "Env":["FOO=bar","PATH=/usr/bin"],"Cmd":["serve","--x"],"Entrypoint":["/entry.sh"],
   "Labels":{"com.docker.compose.project":"p","app":"web"}},
 "HostConfig":{"RestartPolicy":{"Name":"unless-stopped","MaximumRetryCount":0},"Privileged":false,
   "CapAdd":["NET_ADMIN"],"CapDrop":null,"SecurityOpt":null,"Devices":[{"PathOnHost":"/dev/net/tun","PathInContainer":"/dev/net/tun","CgroupPermissions":"rwm"}],
   "ExtraHosts":["h:1.2.3.4"],"Dns":null,"Memory":536870912,"NanoCpus":0,"ShmSize":67108864,"NetworkMode":"mynet",
   "PortBindings":{"80/tcp":[{"HostIp":"","HostPort":"80"}],"8000/tcp":[{"HostIp":"127.0.0.1","HostPort":"18000"}]}},
 "Mounts":[{"Type":"volume","Name":"vol1","Destination":"/data","RW":true},{"Type":"bind","Source":"/opt/zoraxy/cfg","Destination":"/cfg","RW":false},{"Type":"tmpfs","Destination":"/t","RW":true}],
 "NetworkSettings":{"Networks":{"mynet":{"Aliases":["web","abcdef123456"]},"other":{"Aliases":["o1"]},"bridge":{"Aliases":null}}}}
J
  mapfile -d '' -t A < <(docker_create_args "$(cat "$T/inspect.json")" '["/other-entry"]')
}
has_pair() { local i; for i in "${!A[@]}"; do [ "${A[$i]}" = "$1" ] && [ "${A[$((i+1))]}" = "$2" ] && return 0; done; return 1; }
has_arg() { local a; for a in "${A[@]}"; do [ "$a" = "$1" ] && return 0; done; return 1; }

@test "create args: name, hostname, user, workdir, restart" {
  has_pair --name zoraxy; has_pair --hostname myhost; has_pair --user 1000; has_pair -w /app; has_pair --restart unless-stopped
}
@test "create args: env, caps, device, add-host, memory" {
  has_pair -e FOO=bar; has_pair --cap-add NET_ADMIN; has_pair --device /dev/net/tun:/dev/net/tun:rwm
  has_pair --add-host h:1.2.3.4; has_pair --memory 536870912
}
@test "create args: volume and bind mounts (ro), tmpfs ignored" {
  has_pair -v vol1:/data; has_pair -v /opt/zoraxy/cfg:/cfg:ro
  ! has_arg /t
}
@test "create args: ports with and without host ip" {
  has_pair -p 80:80/tcp; has_pair -p 127.0.0.1:18000:8000/tcp
}
@test "create args: custom network with aliases (id-alias dropped); compose labels dropped, others kept" {
  has_pair --network mynet; has_pair --network-alias web
  ! has_arg abcdef123456
  has_pair -l app=web
  ! has_arg com.docker.compose.project=p
}
@test "create args: differing entrypoint is passed and rest goes before cmd; image then cmd last" {
  has_pair --entrypoint /entry.sh
  n=${#A[@]}
  [ "${A[$((n-3))]}" = "zoraxydocker/zoraxy:latest" ]
  [ "${A[$((n-2))]}" = serve ]
  [ "${A[$((n-1))]}" = "--x" ]
}
@test "create args: same entrypoint as image -> no --entrypoint" {
  mapfile -d '' -t A < <(docker_create_args "$(cat "$T/inspect.json")" '["/entry.sh"]')
  ! has_arg --entrypoint
}
@test "extra networks listed (not default bridge, not the primary one)" {
  run docker_extra_networks "$(cat "$T/inspect.json")"
  [ "$output" = "other o1" ]
}
@test "host network mode -> --network host" {
  j="$(jq -c '.HostConfig.NetworkMode="host"' "$T/inspect.json")"
  mapfile -d '' -t A < <(docker_create_args "$j" 'null')
  has_pair --network host
}

@test "filter_containers: --exclude removes named containers, --only keeps just those, empty lists keep all" {
  echo '[{"Name":"/a"},{"Name":"/b"},{"Name":"/c"}]' > "$T/f.json"
  [ "$(filter_containers "$T/f.json" "" "" | jq -c 'map(.Name)')" = '["/a","/b","/c"]' ]
  [ "$(filter_containers "$T/f.json" "b,c" "" | jq -c 'map(.Name)')" = '["/a"]' ]
  [ "$(filter_containers "$T/f.json" "" "b" | jq -c 'map(.Name)')" = '["/b"]' ]
  [ "$(filter_containers "$T/f.json" "b" "b,c" | jq -c 'map(.Name)')" = '["/c"]' ]
}
