#!/usr/bin/env bash
# VPS backup: discover -> consistent dumps -> manifest -> coverage -> restic backup. Run by vps-backup.timer every 6h.
# Exit codes: 0 ok | 1 partial (snapshot taken, but a dump failed / state uncovered / unreadable files) | 2 fatal (no snapshot).
# This script deliberately never prunes or forgets snapshots: retention runs only from the admin host.
set -uo pipefail

ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
for f in common discover_docker discover_host plugins manifest coverage; do source "$ENGINE_DIR/lib/$f.sh"; done

STATE_DIR="${STATE_DIR:-/var/lib/vps-backup}"
WORK_BASE="${WORK_BASE:-/var/backups}"
MIN_FREE_MB="${MIN_FREE_MB:-2048}"
DEFAULT_PATHS="/etc /opt /srv /home /root /usr/local /var/spool/cron /var/lib/docker/volumes"

main() {
  umask 077
  load_config || exit 2
  acquire_lock backup || { alert warn "backup already running; this run is skipped"; exit 2; }
  mkdir -p "$STATE_DIR" "$WORK_BASE"
  require_free_space "$WORK_BASE" "$MIN_FREE_MB" || { alert error "backup aborted: low disk space"; exit 2; }

  local work="$WORK_BASE/vps-backup-work"
  rm -rf "$work"; mkdir -p "$work/dumps"
  trap 'rm -rf "$work"' EXIT

  if ! timeout 120 restic cat config >/dev/null 2>"$work/restic.err"; then
    alert error "backup aborted: restic repository unreachable ($(head -c 200 "$work/restic.err" | tr '\n' ' '))"
    exit 2
  fi

  # 1. backup paths that exist
  local p existing=()
  for p in ${BACKUP_PATHS:-$DEFAULT_PATHS} ${BACKUP_EXTRA_PATHS:-}; do [ -e "$p" ] && existing+=("$p"); done
  printf '%s\n' "${existing[@]}" > "$work/paths.txt"

  # 2. discovery
  local docker_json='[]'
  echo '[]' > "$work/docker-inspect.json"
  if [ "${SKIP_DOCKER:-0}" != 1 ] && command -v docker >/dev/null 2>&1 && ! docker info >/dev/null 2>&1; then
    alert error "backup aborted: docker is installed but its daemon is not usable (an empty backup would look successful)"
    exit 2
  fi
  if [ "${SKIP_DOCKER:-0}" != 1 ]; then
    docker_json="$(discover_docker)"
    jq -e . >/dev/null 2>&1 <<<"$docker_json" || { alert error "backup aborted: docker discovery returned invalid data"; exit 2; }
    docker_inspect_all > "$work/docker-inspect.json"
  fi
  jq -n --argjson d "$docker_json" --argjson h "$(discover_host)" --argjson s "$(discover_sqlite)" \
    '{docker:$d, host:$h, sqlite_files:$s}' > "$work/inventory.json"

  # 3. dumps (never abort on one failure)
  local partial=0 plugins_failed=0
  run_plugins "$work/inventory.json" "$work/dumps" || plugins_failed=$?
  [ "$plugins_failed" -eq 0 ] || { partial=1; alert warn "$plugins_failed dump(s) FAILED; see manifest databases[*].status"; }

  # 4. manifest and coverage
  build_manifest "$work/inventory.json" "$work/dumps" "$work/paths.txt" > "$work/manifest.json"
  local cov_rc=0
  coverage_report "$work/inventory.json" "$work/paths.txt" "$work/dumps" > "$work/coverage.txt" || cov_rc=$?
  [ "$cov_rc" -eq 0 ] || { partial=1; alert warn "uncovered state detected: $(grep -c '^UNCOVERED' "$work/coverage.txt") item(s), see coverage.txt"; }

  # 5. restic snapshot
  local rrc=0
  restic backup --tag 6h --host "$(hostname)" --exclude-file "$ENGINE_DIR/excludes.txt" \
    "${existing[@]}" "$work/dumps" "$work/manifest.json" "$work/coverage.txt" "$work/inventory.json" "$work/docker-inspect.json" "$work/paths.txt" || rrc=$?
  if [ "$rrc" -ne 0 ] && [ "$rrc" -ne 3 ]; then
    alert error "backup FAILED: restic exited $rrc, no snapshot"
    exit 2
  fi
  [ "$rrc" -eq 0 ] || { partial=1; alert warn "snapshot taken but some files were unreadable"; }

  date +%s > "$STATE_DIR/last_success"
  [ -z "${HEARTBEAT_URL:-}" ] || curl -fsS -m 10 "$HEARTBEAT_URL" >/dev/null 2>&1 || true
  log_info "backup finished (partial=$partial)"
  exit "$partial"
}

main "$@"
