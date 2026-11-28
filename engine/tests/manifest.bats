#!/usr/bin/env bats
setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/discover_host.sh
  source /engine/lib/manifest.sh; source /engine/lib/coverage.sh
  T="$BATS_TEST_TMPDIR"
  export DOCKER_ROOT="$T/docker"
}

# ---------- sha256_tree / manifest ----------
@test "sha256_tree identical for identical dirs and differs after one byte change" {
  mkdir -p "$T/a/sub" "$T/b/sub"
  echo one > "$T/a/f1"; echo two > "$T/a/sub/f2"
  echo one > "$T/b/f1"; echo two > "$T/b/sub/f2"
  [ "$(sha256_tree "$T/a")" = "$(sha256_tree "$T/b")" ]
  echo twoX > "$T/b/sub/f2"
  [ "$(sha256_tree "$T/a")" != "$(sha256_tree "$T/b")" ]
}

@test "sha256_tree changes when a file is renamed" {
  mkdir -p "$T/a"; echo x > "$T/a/f1"; h1="$(sha256_tree "$T/a")"
  mv "$T/a/f1" "$T/a/f2"
  [ "$h1" != "$(sha256_tree "$T/a")" ]
}

mk_inv() {
  cat > "$T/inv.json" <<'J'
{"docker":[{"name":"pg","image":"postgres:16","image_digest":"postgres@sha256:aa","state":"running","labels":{"secret":"LABEL-SECRET-VALUE"},
   "mounts":[{"type":"volume","source":"pgdata","destination":"/var/lib/postgresql/data","rw":true}],"ports":[],"compose_project":"","compose_files":""}],
 "host":{"os":"Ubuntu 24.04","kernel":"6.8","packages":[{"name":"jq","version":"1.7","manual":true}],"apt_sources":["/etc/apt/sources.list"],
   "systemd_enabled":["ssh.service"],"listening":[{"proto":"tcp","addr":"0.0.0.0","port":22,"process":"sshd","pid":1,"binary":"/usr/sbin/sshd"}],"crontabs":[]}}
J
  mkdir -p "$T/dump/postgres/pg"
  echo '{"kind":"postgres","status":"OK","rows":{"postgres.public.t":3},"bytes":1,"note":""}' > "$T/dump/postgres/pg/meta.json"
  echo 'ENCRYPTION_KEY=SUPER-SECRET-KEY' > "$T/dump/postgres/pg/secrets.env"
  mkdir -p "$T/data"; echo hello > "$T/data/f"; echo "$T/data" > "$T/paths"
}

@test "manifest has required sections and values" {
  mk_inv
  m="$(build_manifest "$T/inv.json" "$T/dump" "$T/paths")"
  jq -e '.version==1 and (.created|length>0)' <<<"$m" >/dev/null
  jq -e '.host.packages[0].name=="jq" and .host.listening[0].port==22 and (.host.systemd_enabled|index("ssh.service"))' <<<"$m" >/dev/null
  jq -e '.docker.containers[0] | .name=="pg" and .image_digest=="postgres@sha256:aa"' <<<"$m" >/dev/null
  jq -e '.databases["postgres/pg"] | .kind=="postgres" and .status=="OK" and .rows["postgres.public.t"]==3' <<<"$m" >/dev/null
  jq -e --arg p "$T/data" '.dirs[$p] | .files==1 and .bytes>0 and (.sha256_tree|length==64)' <<<"$m" >/dev/null
  jq -e '.identity | has("ip") and has("hostname") and has("netplan_sha")' <<<"$m" >/dev/null
}

@test "manifest contains no secret values (labels, dump secrets)" {
  mk_inv
  m="$(build_manifest "$T/inv.json" "$T/dump" "$T/paths")"
  [[ "$m" != *"LABEL-SECRET-VALUE"* ]]
  [[ "$m" != *"SUPER-SECRET-KEY"* ]]
}

# ---------- coverage ----------
cov() { coverage_report "$T/inv.json" "$T/paths" "$T/dump"; }
mk_cov_inv() { # mk_cov_inv <docker_json_array> [host_json]
  jq -cn --argjson d "$1" --argjson h "${2:-{\"listening\":[],\"systemd_enabled\":[]\}}" '{docker:$d,host:$h}' > "$T/inv.json"
  mkdir -p "$T/dump"
}
VOLC='[{"name":"app","image":"nginx","mounts":[{"type":"volume","source":"myvol","destination":"/d","rw":true}]}]'

@test "coverage UNCOVERED for volume not in paths, exit 2" {
  mk_cov_inv "$VOLC"; echo /etc > "$T/paths"
  run cov
  [ "$status" -eq 2 ]
  [[ "$output" == *"UNCOVERED volume myvol"* ]]
}

@test "coverage COVERED for volume under a backup path" {
  mk_cov_inv "$VOLC"; echo "$DOCKER_ROOT/volumes" > "$T/paths"
  run cov
  [ "$status" -eq 0 ]
  [[ "$output" == *"COVERED volume myvol"* ]]
}

@test "coverage COVERED for volume owned by an OK plugin even if path not listed" {
  mk_cov_inv '[{"name":"pg","image":"postgres:16","mounts":[{"type":"volume","source":"pgdata","destination":"/x","rw":true}]}]'
  echo /etc > "$T/paths"
  mkdir -p "$T/dump/postgres/pg"; echo '{"kind":"postgres","status":"OK","rows":{}}' > "$T/dump/postgres/pg/meta.json"
  run cov
  [ "$status" -eq 0 ]
  [[ "$output" == *"COVERED volume pgdata"* ]]
}

@test "coverage UNCOVERED when the owning plugin FAILED" {
  mk_cov_inv '[{"name":"pg","image":"postgres:16","mounts":[{"type":"volume","source":"pgdata","destination":"/x","rw":true}]}]'
  echo /etc > "$T/paths"
  mkdir -p "$T/dump/postgres/pg"; echo '{"kind":"postgres","status":"FAILED","rows":{}}' > "$T/dump/postgres/pg/meta.json"
  run cov
  [ "$status" -eq 2 ]
}

@test "coverage bind mount: docker.sock EXCLUDED, outside path UNCOVERED, inside path COVERED" {
  mk_cov_inv '[{"name":"a","image":"x","mounts":[
    {"type":"bind","source":"/var/run/docker.sock","destination":"/s","rw":true},
    {"type":"bind","source":"/data/app one","destination":"/d","rw":true},
    {"type":"bind","source":"/opt/conf/x.yml","destination":"/c","rw":false}]}]'
  echo /opt > "$T/paths"
  run cov
  [ "$status" -eq 2 ]
  [[ "$output" == *"EXCLUDED bind /var/run/docker.sock"* ]]
  [[ "$output" == *"UNCOVERED bind /data/app one"* ]]
  [[ "$output" == *"COVERED bind /opt/conf/x.yml"* ]]
}

@test "coverage host: package-managed binary EXCLUDED, custom binary under /opt UNCOVERED unless in paths" {
  H='{"listening":[{"process":"sshd","binary":"/usr/sbin/sshd"},{"process":"myapp","binary":"/opt/myapp/bin/myapp"}],"systemd_enabled":[]}'
  mk_cov_inv '[]' "$H"; echo /etc > "$T/paths"
  run cov
  [ "$status" -eq 2 ]
  [[ "$output" == *"EXCLUDED process sshd"* ]]
  [[ "$output" == *"UNCOVERED process myapp"* ]]
  echo /opt > "$T/paths"
  run cov
  [ "$status" -eq 0 ]
  [[ "$output" == *"COVERED process myapp"* ]]
}

@test "coverage exits 0 on an empty VPS" {
  mk_cov_inv '[]'; echo /etc > "$T/paths"
  run cov
  [ "$status" -eq 0 ]
}

@test "coverage host: custom systemd unit data dir not in paths is UNCOVERED, covered when listed" {
  mkdir -p "$T/svcdata"
  printf '[Service]\nWorkingDirectory=%s\nExecStart=/usr/bin/true\n' "$T/svcdata" > /etc/systemd/system/vpsbkcov.service
  mk_cov_inv '[]' '{"listening":[],"systemd_enabled":["vpsbkcov.service"]}'; echo /etc > "$T/paths"
  run cov
  [ "$status" -eq 2 ]
  [[ "$output" == *"UNCOVERED path $T/svcdata"* ]]
  echo "$T" > "$T/paths"
  run cov
  [ "$status" -eq 0 ]
  rm -f /etc/systemd/system/vpsbkcov.service
}
