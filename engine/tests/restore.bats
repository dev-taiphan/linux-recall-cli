#!/usr/bin/env bats
# End-to-end: back up real postgres+redis containers, destroy them, restore into a target root, check data.
wait_for() { for _ in $(seq 1 90); do eval "$1" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

wipe() {
  docker rm -f vpsbk-e2e-pg vpsbk-e2e-redis >/dev/null 2>&1 || true
  docker volume rm -f vpsbk-e2e-pgdata vpsbk-e2e-redisdata >/dev/null 2>&1 || true
  docker network rm vpsbk-e2e-net >/dev/null 2>&1 || true
}

setup_file() {
  F="$BATS_FILE_TMPDIR"; export F
  wipe
  docker network create vpsbk-e2e-net >/dev/null
  docker run -d --name vpsbk-e2e-pg --restart unless-stopped --network vpsbk-e2e-net --network-alias db \
    -e POSTGRES_PASSWORD=E2ePgPass1 -v vpsbk-e2e-pgdata:/var/lib/postgresql/data -p 127.0.0.1:18433:5432 postgres:16-alpine >/dev/null
  docker run -d --name vpsbk-e2e-redis -v vpsbk-e2e-redisdata:/data redis:7-alpine >/dev/null
  wait_for "docker exec vpsbk-e2e-pg pg_isready -U postgres"; sleep 3
  docker exec vpsbk-e2e-pg psql -U postgres -c "create table t(id int); insert into t values (1),(2),(3);" >/dev/null
  wait_for "docker exec vpsbk-e2e-redis redis-cli ping"
  docker exec vpsbk-e2e-redis redis-cli set k1 v1 >/dev/null
  mkdir -p "$F/data/.ssh" /etc/netplan /etc/cron.d "$F/lock" "$F/state" "$F/work"
  echo hello > "$F/data/f"; echo "ssh-ed25519 KEYA a@a" > "$F/data/.ssh/authorized_keys"
  echo "network: x" > /etc/netplan/vpsbk.yaml; echo "* * * * * root true" > /etc/cron.d/vpsbk-cron
  mkdir -p /etc/apt/sources.list.d /etc/ssh/sshd_config.d /etc/ufw
  echo "deb http://third.example/ x y" > /etc/apt/sources.list.d/vpsbk-third.list
  echo "Types: deb" > /etc/apt/sources.list.d/ubuntu.sources
  echo "PermitRootLogin no" > /etc/ssh/sshd_config.d/99-vpsbk.conf; echo "ENABLED=yes" > /etc/ufw/ufw.conf
  echo e2epass > "$F/pass"; export RESTIC_PASSWORD_FILE="$F/pass" RESTIC_REPOSITORY="$F/repo"; restic init -q
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$F/repo" "$F/pass" > "$F/backup.env"
  VPS_BACKUP_CONF="$F/backup.env" STATE_DIR="$F/state" WORK_BASE="$F/work" LOCK_DIR="$F/lock" MIN_FREE_MB=1 \
    DOCKER_NAME_FILTER=vpsbk-e2e BACKUP_PATHS="$F/data /etc" /engine/backup.sh >"$F/backup.log" 2>&1 || { cat "$F/backup.log"; return 1; }
  wipe
}
teardown_file() { wipe; rm -f /etc/netplan/vpsbk.yaml /etc/cron.d/vpsbk-cron /etc/apt/sources.list.d/vpsbk-third.list /etc/ssh/sshd_config.d/99-vpsbk.conf /etc/ufw/ufw.conf; }

restore() { /engine/restore.sh --repo "$F/repo" --password-file "$F/pass" --target "$F/root" --skip-packages --no-verify --accept-latest "$@"; }

@test "restore recreates containers, network, ports, restart policy and restores postgres + redis data and files" {
  run restore
  echo "$output" | tail -30 >&2
  [ "$status" -eq 0 ]
  [ "$(docker inspect -f '{{.State.Running}}' vpsbk-e2e-pg)" = true ]
  [ "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' vpsbk-e2e-pg)" = unless-stopped ]
  [ "$(docker inspect -f '{{(index .HostConfig.PortBindings "5432/tcp" 0).HostPort}}' vpsbk-e2e-pg)" = 18433 ]
  docker inspect -f '{{json .NetworkSettings.Networks}}' vpsbk-e2e-pg | grep -q vpsbk-e2e-net
  [ "$(docker exec vpsbk-e2e-pg psql -U postgres -At -c 'select count(*) from t')" = 3 ]
  [ "$(docker exec vpsbk-e2e-redis redis-cli get k1)" = v1 ]
  [ "$(cat "$F/root$F/data/f")" = hello ]
}

@test "restore twice is idempotent (no duplicated rows, exit 0)" {
  run restore
  [ "$status" -eq 0 ]
  [ "$(docker exec vpsbk-e2e-pg psql -U postgres -At -c 'select count(*) from t')" = 3 ]
}

@test "netplan is not restored but allowlisted cron.d is" {
  run restore
  [ ! -e "$F/root/etc/netplan/vpsbk.yaml" ]
  [ -e "$F/root/etc/cron.d/vpsbk-cron" ]
}

@test "I1: third-party apt source is restored but the target's own ubuntu.sources/sources.list are never replaced" {
  run restore
  [ -e "$F/root/etc/apt/sources.list.d/vpsbk-third.list" ]
  [ ! -e "$F/root/etc/apt/sources.list.d/ubuntu.sources" ]
}

@test "I2: sshd drop-ins and ufw rules are NOT applied (lock-out risk) but kept for review in vps1-etc-backup" {
  run restore
  [ ! -e "$F/root/etc/ssh/sshd_config.d/99-vpsbk.conf" ]
  [ ! -e "$F/root/etc/ufw/ufw.conf" ]
  [ -e "$F/root/root/vps1-etc-backup/ssh/sshd_config.d/99-vpsbk.conf" ]
}

@test "authorized_keys is merged, never overwritten" {
  mkdir -p "$F/root$F/data/.ssh"; echo "ssh-ed25519 KEYB b@b" > "$F/root$F/data/.ssh/authorized_keys"
  run restore
  grep -q KEYA "$F/root$F/data/.ssh/authorized_keys"
  grep -q KEYB "$F/root$F/data/.ssh/authorized_keys"
}

@test "--dry-run changes nothing" {
  wipe; rm -rf "$F/root"
  run restore --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"STEP"* ]]
  ! docker inspect vpsbk-e2e-pg >/dev/null 2>&1
  [ ! -e "$F/root" ]
}

@test "--exclude-container restores everything except that container; --only-container restores just that one" {
  wipe; rm -rf "$F/root"
  run restore --exclude-container vpsbk-e2e-redis
  [ "$status" -eq 0 ]
  [ "$(docker inspect -f '{{.State.Running}}' vpsbk-e2e-pg)" = true ]
  ! docker inspect vpsbk-e2e-redis >/dev/null 2>&1
  [ "$(docker exec vpsbk-e2e-pg psql -U postgres -At -c 'select count(*) from t')" = 3 ]
  wipe; rm -rf "$F/root"
  run restore --only-container vpsbk-e2e-redis
  [ "$status" -eq 0 ]
  [ "$(docker exec vpsbk-e2e-redis redis-cli get k1)" = v1 ]
  ! docker inspect vpsbk-e2e-pg >/dev/null 2>&1
}

@test "restore prints the disk space it needs before doing anything (dry-run too)" {
  wipe; rm -rf "$F/root"
  run restore --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"space: need"* ]]
}

@test "install_packages: unavailable pinned version warns, falls back, skips kernel and auto packages" {
  source /engine/lib/common.sh; source /engine/lib/restore_packages.sh
  T="$BATS_TEST_TMPDIR"
  cat > "$T/apt" <<'S'
#!/bin/bash
echo "$@" >> "$APT_LOG"
for a in "$@"; do [ "$a" = "foo=1.0" ] && exit 100; done
exit 0
S
  chmod +x "$T/apt"; export APT_GET="$T/apt" APT_LOG="$T/apt.log"
  echo '{"host":{"packages":[{"name":"foo","version":"1.0","manual":true},{"name":"bar","version":"2.0","manual":true},{"name":"linux-image-x","version":"1","manual":true},{"name":"libauto","version":"1","manual":false}]}}' > "$T/m.json"
  run install_packages "$T/m.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"version unavailable for foo"* ]]
  grep -q 'install -y --no-install-recommends foo$' "$APT_LOG"
  grep -q 'bar=2.0' "$APT_LOG"
  ! grep -q 'linux-image' "$APT_LOG"
  ! grep -q 'libauto' "$APT_LOG"
}
