#!/usr/bin/env bats
# App plugins, tested with a stubbed `docker` (fixture-driven) so no GitLab/Infisical image is needed.
setup() {
  source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh
  OUT="$BATS_TEST_TMPDIR/out"; mkdir -p "$OUT"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  export CALLS BATS_TEST_TMPDIR
  # docker stub: records args; emulates the few subcommands the plugins use
  docker() {
    echo "$*" >> "$CALLS"
    case "$1" in
      exec)
        shift; shift
        case "$*" in
          *"ls -t"*_gitlab_backup.tar*) echo /var/opt/gitlab/backups/1700_gitlab_backup.tar ;;
          *) : ;;
        esac ;;
      cp)
        case "$3" in *:*) return 0 ;; esac   # copy INTO a container: nothing to materialize
        src="${2#*:}"; dest="$3"
        if [ "$src" = /etc/gitlab/gitlab-secrets.json ] && [ -n "${NO_SECRETS:-}" ]; then return 1; fi
        echo "content-of-$src" > "$dest" ;;
      inspect) echo "${FAKE_ENV:-[]}" ;;
      run) echo "FAKE-TAR-BYTES" ;;
    esac
  }
  export -f docker
}

@test "gitlab plugin_matches gitlab-ce but not gitlab-runner" {
  ( source /engine/plugins.d/gitlab.sh
    plugin_matches '{"scope":"docker","name":"g","image":"gitlab/gitlab-ce:latest"}'
    plugin_matches '{"scope":"docker","name":"g","image":"ghcr.io/x/gitlab-ee:17"}'
    ! plugin_matches '{"scope":"docker","name":"r","image":"gitlab/gitlab-runner:latest"}' )
}

@test "gitlab dump creates app backup and copies backup tar, secrets and gitlab.rb" {
  e='{"scope":"docker","name":"g","image":"gitlab/gitlab-ce:latest"}'
  mkdir -p "$OUT/g"; ( source /engine/plugins.d/gitlab.sh; plugin_dump "$e" "$OUT/g" )
  grep -q 'gitlab-backup create' "$CALLS"
  [ -s "$OUT/g/gitlab_backup.tar" ]
  [ -s "$OUT/g/gitlab-secrets.json" ]
  [ -s "$OUT/g/gitlab.rb" ]
  [ "$(jq -r .status "$OUT/g/meta.json")" = OK ]
}

@test "gitlab FAILED when gitlab-secrets.json missing" {
  export NO_SECRETS=1
  e='{"scope":"docker","name":"g","image":"gitlab/gitlab-ce:latest"}'
  mkdir -p "$OUT/g"
  run bash -c 'source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/plugins.d/gitlab.sh; plugin_dump "$0" "$1"' "$e" "$OUT/g"
  [ "$status" -ne 0 ]
  [[ "$output" == *"gitlab-secrets.json missing"* ]]
}

@test "infisical matches infisical and awa-identity images" {
  ( source /engine/plugins.d/infisical.sh
    plugin_matches '{"scope":"docker","name":"i","image":"infisical/infisical:latest"}'
    plugin_matches '{"scope":"docker","name":"i","image":"ghcr.io/awa-vn/awa-identity:latest"}'
    ! plugin_matches '{"scope":"docker","name":"x","image":"nginx"}' )
}

@test "infisical saves ENCRYPTION_KEY with mode 600 and prints no secret values" {
  export FAKE_ENV='[{"x":1}]'
  export FAKE_ENV='["ENCRYPTION_KEY=enckey-VALUE-123","AUTH_SECRET=auth-VALUE-456","DB_CONNECTION_URI=postgres://u:pw@h/db","OTHER=1"]'
  e='{"scope":"docker","name":"i","image":"infisical/infisical"}'
  mkdir -p "$OUT/i"
  run bash -c 'source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/plugins.d/infisical.sh; plugin_dump "$0" "$1"' "$e" "$OUT/i"
  [ "$status" -eq 0 ]
  [[ "$output" != *"enckey-VALUE-123"* ]]
  grep -q '^ENCRYPTION_KEY=enckey-VALUE-123' "$OUT/i/secrets.env"
  [ "$(stat -c %a "$OUT/i/secrets.env")" = 600 ]
  ! grep -q OTHER "$OUT/i/secrets.env"
  ! grep -rq 'enckey-VALUE-123' "$OUT/i/meta.json"
}

@test "infisical FAILED without ENCRYPTION_KEY" {
  export FAKE_ENV='["AUTH_SECRET=a"]'
  e='{"scope":"docker","name":"i","image":"infisical/infisical"}'
  mkdir -p "$OUT/i"
  run bash -c 'source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/plugins.d/infisical.sh; plugin_dump "$0" "$1"' "$e" "$OUT/i"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ENCRYPTION_KEY not found"* ]]
}

@test "portainer streams the data volume to volume.tgz" {
  e='{"scope":"docker","name":"p","image":"portainer/portainer-ee:latest","mounts":[{"type":"volume","source":"portainer_data","destination":"/data","rw":true}]}'
  ( source /engine/plugins.d/portainer.sh; plugin_matches "$e" )
  mkdir -p "$OUT/p"; ( source /engine/plugins.d/portainer.sh; plugin_dump "$e" "$OUT/p" )
  grep -q 'portainer_data' "$CALLS"
  grep -q FAKE-TAR-BYTES "$OUT/p/volume.tgz"
  [ "$(jq -r .status "$OUT/p/meta.json")" = OK ]
}

@test "cloudflared dump includes token from ExecStart and config, token file mode 600" {
  export CF_ROOT="$BATS_TEST_TMPDIR/root"
  mkdir -p "$CF_ROOT/etc/systemd/system" "$CF_ROOT/etc/cloudflared"
  printf '[Service]\nExecStart=/usr/bin/cloudflared --no-autoupdate tunnel run --token TOKEN-abc-999\n' > "$CF_ROOT/etc/systemd/system/cloudflared.service"
  echo "tunnel: x" > "$CF_ROOT/etc/cloudflared/config.yml"
  e='{"scope":"host","listening":[{"process":"cloudflared","port":20241}],"systemd_enabled":["cloudflared.service"]}'
  ( source /engine/plugins.d/cloudflared.sh; plugin_matches "$e" )
  mkdir -p "$OUT/c"
  run bash -c 'source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/plugins.d/cloudflared.sh; plugin_dump "$0" "$1"' "$e" "$OUT/c"
  [ "$status" -eq 0 ]
  [[ "$output" != *"TOKEN-abc-999"* ]]
  [ "$(cat "$OUT/c/token.txt")" = "TOKEN-abc-999" ]
  [ "$(stat -c %a "$OUT/c/token.txt")" = 600 ]
  [ -s "$OUT/c/etc/cloudflared/config.yml" ]
  [ -s "$OUT/c/cloudflared.service" ]
}

@test "cloudflared FAILED when no token and no credentials found" {
  export CF_ROOT="$BATS_TEST_TMPDIR/empty"; mkdir -p "$CF_ROOT"
  e='{"scope":"host","listening":[{"process":"cloudflared"}],"systemd_enabled":[]}'
  mkdir -p "$OUT/c"
  run bash -c 'source /engine/lib/common.sh; source /engine/lib/discover_docker.sh; source /engine/lib/plugins.sh; source /engine/plugins.d/cloudflared.sh; plugin_dump "$0" "$1"' "$e" "$OUT/c"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no tunnel token or credentials"* ]]
}

@test "gitlab restore: secrets copied first, then backup tar, stop puma/sidekiq, restore with BACKUP=restored, reconfigure" {
  d="$BATS_TEST_TMPDIR/gd"; mkdir -p "$d"; echo s > "$d/gitlab-secrets.json"; echo t > "$d/gitlab_backup.tar"
  e='{"scope":"docker","name":"g","image":"gitlab/gitlab-ce:latest"}'
  ( source /engine/plugins.d/gitlab.sh; wait_ready() { return 0; }; plugin_restore "$e" "$d" )
  l1=$(grep -n 'gitlab-secrets.json' "$CALLS" | head -1 | cut -d: -f1)
  l2=$(grep -n 'restored_gitlab_backup.tar' "$CALLS" | head -1 | cut -d: -f1)
  l3=$(grep -n 'gitlab-backup restore BACKUP=restored force=yes' "$CALLS" | head -1 | cut -d: -f1)
  l4=$(grep -n 'gitlab-ctl reconfigure' "$CALLS" | head -1 | cut -d: -f1)
  [ "$l1" -lt "$l2" ] && [ "$l2" -lt "$l3" ] && [ "$l3" -lt "$l4" ]
  grep -q 'gitlab-ctl stop puma' "$CALLS"
}

@test "portainer restore_pre extracts volume.tgz into the data volume" {
  d="$BATS_TEST_TMPDIR/pd"; mkdir -p "$d"; echo x > "$d/volume.tgz"
  e='{"scope":"docker","name":"p","image":"portainer/portainer-ee","mounts":[{"type":"volume","source":"portainer_data","destination":"/data"}]}'
  ( source /engine/plugins.d/portainer.sh; plugin_restore_pre "$e" "$d" )
  grep -q 'run --rm -i -v portainer_data:/v busybox tar xzf' "$CALLS"
}

@test "cloudflared restore_host puts config, credentials and unit back under RESTORE_TARGET" {
  d="$BATS_TEST_TMPDIR/cd"; mkdir -p "$d/etc/cloudflared" "$d/root/.cloudflared"
  echo c > "$d/etc/cloudflared/config.yml"; echo k > "$d/root/.cloudflared/cert.pem"; echo u > "$d/cloudflared.service"
  export RESTORE_TARGET="$BATS_TEST_TMPDIR/tgt"
  ( source /engine/plugins.d/cloudflared.sh; plugin_restore_host "$d" )
  [ -s "$RESTORE_TARGET/etc/cloudflared/config.yml" ]
  [ -s "$RESTORE_TARGET/root/.cloudflared/cert.pem" ]
  [ -s "$RESTORE_TARGET/etc/systemd/system/cloudflared.service" ]
}
