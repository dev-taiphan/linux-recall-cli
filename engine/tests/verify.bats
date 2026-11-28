#!/usr/bin/env bats
setup() {
  source /engine/lib/common.sh; source /engine/lib/compare.sh
  T="$BATS_TEST_TMPDIR"
  cat > "$T/src.json" <<'J'
{"version":1,"created":"2026-11-25T00:00:00Z",
 "host":{"os":"Ubuntu 24.04","kernel":"6.8.0-147",
   "packages":[{"name":"jq","version":"1.7","manual":true},{"name":"libjq1","version":"1.7","manual":false},{"name":"linux-image-6.8.0-147-generic","version":"6.8.0-147","manual":true}],
   "apt_sources":[],"systemd_enabled":["ssh.service","cloudflared.service","cloud-init.service"],
   "listening":[{"proto":"tcp","addr":"0.0.0.0","port":22,"process":"sshd"},{"proto":"tcp","addr":"0.0.0.0","port":5432,"process":"docker-proxy"},{"proto":"udp","addr":"*","port":51051,"process":"cloudflared"}],
   "crontabs":["/etc/crontab"]},
 "docker":{"containers":[
   {"name":"postgres","image":"postgres:latest","image_digest":"postgres@sha256:aa","state":"running","mounts":[{"type":"bind","source":"/opt/postgres/data","destination":"/var/lib/postgresql/data","rw":true}]},
   {"name":"zoraxy","image":"zoraxy:latest","image_digest":"zoraxy@sha256:bb","state":"running","mounts":[]},
   {"name":"job","image":"busybox","image_digest":"","state":"exited","mounts":[]}],"volumes":[]},
 "dirs":{"/etc":{"files":3,"bytes":30,"sha256_tree":"aaa"},"/opt/postgres":{"files":9,"bytes":90,"sha256_tree":"ppp"},"/srv/gitlab":{"files":9,"bytes":90,"sha256_tree":"ggg"},"/opt/conf":{"files":2,"bytes":20,"sha256_tree":"ccc"},"/root":{"files":2,"bytes":20,"sha256_tree":"rrr"}},
 "databases":{"postgres/postgres":{"kind":"postgres","status":"OK","rows":{"postgres.public.orders":12480,"postgres.public.users":50}}},
 "identity":{"ip":"1.1.1.1","hostname":"vps1","netplan_sha":"n1"}}
J
  cp "$T/src.json" "$T/tgt.json"
}
mod() { jq "$1" "$T/tgt.json" > "$T/tgt2.json" && mv "$T/tgt2.json" "$T/tgt.json"; }
run_cmp() { run compare_manifests "$T/src.json" "$T/tgt.json"; }

@test "identical manifests -> exit 0 and MATCH lines" {
  run_cmp
  [ "$status" -eq 0 ]
  [[ "$output" == *"MATCH databases postgres/postgres postgres.public.orders 12480"* ]]
  [[ "$output" == *"MATCH containers postgres"* ]]
  ! grep -qE '^(DIFF|MISSING) ' <<<"$output"
}

@test "row count 12480 vs 12479 -> DIFF databases, exit 1" {
  mod '.databases["postgres/postgres"].rows["postgres.public.orders"]=12479'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFF databases postgres/postgres postgres.public.orders 12480 != 12479"* ]]
}

@test "missing container -> MISSING, exit 1" {
  mod '.docker.containers |= map(select(.name!="zoraxy"))'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING containers zoraxy"* ]]
}

@test "image digest differs -> DIFF" {
  mod '(.docker.containers[]|select(.name=="zoraxy")|.image_digest)="zoraxy@sha256:zz"'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFF containers zoraxy image"* ]]
}

@test "different IP/hostname/kernel/bind address -> EXPECTED-DIFF, exit 0" {
  mod '.identity.ip="9.9.9.9"|.identity.hostname="vps2"|.identity.netplan_sha="n2"|.host.kernel="6.8.0-200"|(.host.listening[]|select(.port==22)|.addr)="10.0.0.5"'
  run_cmp
  [ "$status" -eq 0 ]
  [[ "$output" == *"EXPECTED-DIFF identity ip"* ]]
  [[ "$output" == *"EXPECTED-DIFF host kernel"* ]]
  [[ "$output" == *"EXPECTED-DIFF ports tcp:22"* ]]
}

@test "extra container only on target -> DIFF extra" {
  mod '.docker.containers += [{"name":"stray","image":"x","image_digest":"","state":"running","mounts":[]}]'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFF containers stray extra"* ]]
}

@test "extra systemd unit on target is EXPECTED-DIFF, missing unit is MISSING" {
  mod '.host.systemd_enabled += ["qemu-guest-agent.service"]'
  run_cmp
  [ "$status" -eq 0 ]
  [[ "$output" == *"EXPECTED-DIFF systemd qemu-guest-agent.service"* ]]
  mod '.host.systemd_enabled |= map(select(.!="cloudflared.service"))'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING systemd cloudflared.service"* ]]
}

@test "missing manual package -> MISSING; kernel packages and auto packages ignored" {
  mod '.host.packages |= map(select(.name!="jq" and .name!="libjq1" and (.name|startswith("linux-image")|not)))'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING packages jq"* ]]
  [[ "$output" != *"linux-image"* ]]
  [[ "$output" != *"libjq1"* ]]
}

@test "package version differs -> EXPECTED-DIFF (apt never downgrades), exit 0" {
  mod '(.host.packages[]|select(.name=="jq")|.version)="1.6"'
  run_cmp
  [ "$status" -eq 0 ]
  [[ "$output" == *"EXPECTED-DIFF packages jq 1.7 != 1.6"* ]]
}

@test "missing listening port -> MISSING; ephemeral port >=32768 ignored" {
  mod '.host.listening |= map(select(.port!=5432 and .port!=51051))'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING ports tcp:5432"* ]]
  [[ "$output" != *"51051"* ]]
}

@test "app dir hash differs -> DIFF; live dirs (db mount, /srv, /etc, /root) -> EXPECTED-DIFF" {
  mod '.dirs["/opt/conf"].sha256_tree="bbb" | .dirs["/etc"].sha256_tree="e2" | .dirs["/root"].sha256_tree="r2" | .dirs["/opt/postgres"].sha256_tree="x" | .dirs["/srv/gitlab"].sha256_tree="y"'
  run_cmp
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFF dirs /opt/conf"* ]]
  [[ "$output" == *"EXPECTED-DIFF dirs /etc"* ]]
  [[ "$output" == *"EXPECTED-DIFF dirs /root"* ]]
  [[ "$output" == *"EXPECTED-DIFF dirs /srv/gitlab"* ]]
  [[ "$output" == *"EXPECTED-DIFF dirs /opt/postgres"* ]]
}

@test "database missing on target -> MISSING; source dump FAILED -> DIFF" {
  mod 'del(.databases["postgres/postgres"])'
  run_cmp
  [[ "$output" == *"MISSING databases postgres/postgres"* ]]
  jq '.databases["postgres/postgres"].status="FAILED"' "$T/src.json" > "$T/s2.json"
  run compare_manifests "$T/s2.json" "$T/src.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFF databases postgres/postgres source dump was FAILED"* ]]
}

@test "extra table on target -> DIFF" {
  mod '.databases["postgres/postgres"].rows["postgres.public.junk"]=1'
  run_cmp
  [[ "$output" == *"DIFF databases postgres/postgres postgres.public.junk extra"* ]]
}

@test "verify.sh CLI with two manifest files returns the same exit code" {
  run /engine/verify.sh --source-manifest "$T/src.json" --target-manifest "$T/tgt.json"
  [ "$status" -eq 0 ]
  mod '.docker.containers |= map(select(.name!="zoraxy"))'
  run /engine/verify.sh --source-manifest "$T/src.json" --target-manifest "$T/tgt.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING containers zoraxy"* ]]
}

@test "C3: a realistic restored root (etc differs, newer pkgs, provider unit absent, one-shot container exited->running) passes" {
  mod '.dirs["/etc"].sha256_tree="other" | .dirs["/root"].sha256_tree="other" | (.host.packages[]|select(.name=="jq")|.version)="1.8" | .host.systemd_enabled |= map(select(.!="cloud-init.service")) | (.docker.containers[]|select(.name=="job")|.state)="running"'
  run_cmp
  [ "$status" -eq 0 ]
  ! grep -qE '^(DIFF|MISSING) ' <<<"$output"
}

@test "C3: provider/system packages absent on target are not MISSING" {
  mod '.host.packages |= map(select(.name!="jq"))'
  jq '.host.packages += [{"name":"cloud-init","version":"1","manual":true},{"name":"qemu-guest-agent","version":"1","manual":true}]' "$T/src.json" > "$T/s3.json"
  run compare_manifests "$T/s3.json" "$T/tgt.json"
  [[ "$output" != *"MISSING packages cloud-init"* ]]
  [[ "$output" != *"MISSING packages qemu-guest-agent"* ]]
}
