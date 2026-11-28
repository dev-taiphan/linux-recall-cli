#!/usr/bin/env bash
# Planned move VPS 1 -> VPS 2 with zero data loss: freeze writes -> final backup -> restore on target -> verify.
# Runs from an operator machine with SSH (key) access to both hosts. The engine must be installed on the source.
# Usage: cutover.sh --source USER@HOST --target USER@HOST --conf READ_ENV_FILE --password-file FILE [--yes] [--allow-partial]
#   --conf: backup.env-format file with RESTIC_REPOSITORY and READ-capable credentials for the target.
#   Without --yes only the plan is printed. CUTOVER_KEEP_RUNNING="a,b": containers that must NOT be stopped.
# Exit: 0 GO | 1 NO-GO (source containers restarted) | 2 usage.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SRC="" DST="" CONF="" PASSF="" YES=0 PARTIAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --source) SRC="$2"; shift 2 ;; --target) DST="$2"; shift 2 ;;
    --conf) CONF="$2"; shift 2 ;; --password-file) PASSF="$2"; shift 2 ;;
    --yes) YES=1; shift ;; --allow-partial) PARTIAL=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -n "$SRC" ] && [ -n "$DST" ] && [ -n "$CONF" ] && [ -n "$PASSF" ] || { echo "usage: see header of cutover.sh" >&2; exit 2; }

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new)
r() { local h="$1"; shift; ssh "${SSH_OPTS[@]}" "$h" "$@"; }

cat >&2 <<PLAN
PLAN (nothing is executed without --yes):
  1. on $SRC: stop the cloudflared tunnel and the WRITER containers (everything except databases, GitLab and [${CUTOVER_KEEP_RUNNING:-none}]);
     freeze GitLab's web/sidekiq/sshd. Databases and GitLab's data services stay up so they can be dumped consistently.
  2. on $SRC: run the final backup (/opt/vps-backup/backup.sh); must exit 0${PARTIAL:+ (or 1 with --allow-partial)}
  3. on $SRC: only now stop the databases and GitLab (no split-brain)
  4. copy the engine and read credentials to $DST
  5. on $DST: restore.sh --isolated (files, containers, databases, verify; tunnel and CI runners are NOT started)
  6. GO only if the restore verified clean: then restore.sh --activate on $DST. Otherwise everything stopped on $SRC is restarted (NO-GO)
PLAN
[ "$YES" = 1 ] || exit 0

stopped=()      # containers stopped on the source (restarted on rollback)
gl_frozen=()    # GitLab containers whose web services were frozen
cf_stopped=0
rollback() {
  [ "${#stopped[@]}" -eq 0 ] || { echo "Rolling back: restarting ${stopped[*]} on $SRC" >&2; r "$SRC" "docker start ${stopped[*]}" >&2; }
  local g; for g in "${gl_frozen[@]}"; do r "$SRC" "docker exec $g gitlab-ctl start nginx puma sidekiq gitlab-sshd" >&2 || true; done
  [ "$cf_stopped" = 0 ] || r "$SRC" "systemctl start cloudflared" >&2 || true
}
cleanup() { r "$DST" "rm -f /root/.cutover.env /root/.cutover.pass" >/dev/null 2>&1 || true; }
no_go() { echo "NO-GO: $*" >&2; rollback; cleanup; exit 1; }
trap cleanup EXIT

keep=",${CUTOVER_KEEP_RUNNING:-},"
writers=(); tier2=(); gitlabs=()
while read -r n img; do
  [ -n "$n" ] || continue
  case "$keep" in *",$n,"*) continue ;; esac
  case "$img" in
    *gitlab/gitlab-ce*|*gitlab/gitlab-ee*) tier2+=("$n"); gitlabs+=("$n") ;;
    *postgres*|*mysql*|*mariadb*|*mongo*|*redis*|*influxdb*|*clickhouse*|*valkey*) tier2+=("$n") ;;
    *) writers+=("$n") ;;
  esac
done < <(r "$SRC" "docker ps --format '{{.Names}} {{.Image}}'")

# the tunnel goes first so no new traffic reaches a half-frozen source
r "$SRC" "systemctl stop cloudflared" >/dev/null 2>&1 && cf_stopped=1
if [ "${#writers[@]}" -gt 0 ]; then
  r "$SRC" "docker stop ${writers[*]}" >/dev/null || { stopped+=("${writers[@]}"); no_go "could not stop writer containers on $SRC"; }
  stopped+=("${writers[@]}")
fi
for g in "${gitlabs[@]}"; do
  r "$SRC" "docker exec $g gitlab-ctl stop nginx puma sidekiq gitlab-sshd" >/dev/null && gl_frozen+=("$g")
done

r "$SRC" "/opt/vps-backup/backup.sh"; brc=$?
if [ "$brc" -eq 2 ] || { [ "$brc" -eq 1 ] && [ "$PARTIAL" = 0 ]; }; then no_go "final backup on $SRC was not clean (exit $brc)"; fi

# databases and GitLab are stopped only AFTER they have been dumped
if [ "${#tier2[@]}" -gt 0 ]; then
  r "$SRC" "docker stop ${tier2[*]}" >/dev/null || { stopped+=("${tier2[@]}"); no_go "could not stop databases on $SRC"; }
  stopped+=("${tier2[@]}")
fi

rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$ENGINE_DIR/" "$DST:/opt/vps-backup/" || no_go "could not copy the engine to $DST"
scp "${SSH_OPTS[@]}" "$CONF" "$DST:/root/.cutover.env" || no_go "could not copy credentials to $DST"
scp "${SSH_OPTS[@]}" "$PASSF" "$DST:/root/.cutover.pass" || no_go "could not copy password file to $DST"
r "$DST" "echo RESTIC_PASSWORD_FILE=/root/.cutover.pass >> /root/.cutover.env && chmod 600 /root/.cutover.env /root/.cutover.pass"

r "$DST" "VPS_BACKUP_CONF=/root/.cutover.env /opt/vps-backup/restore.sh --isolated --accept-latest"; rrc=$?
[ "$rrc" -eq 0 ] || no_go "restore/verify on $DST failed (exit $rrc; 3 = drift between snapshot and restored host)"
r "$DST" "VPS_BACKUP_CONF=/root/.cutover.env /opt/vps-backup/restore.sh --activate" || no_go "activation on $DST failed"

cat >&2 <<DONE
GO: $DST is restored, verified against the final snapshot and ACTIVATED (tunnel + runners started). Everything on $SRC stays STOPPED (no split-brain).
Next: point traffic to $DST (Cloudflare tunnel origin / DNS), test, and only then retire $SRC.
DONE
exit 0
