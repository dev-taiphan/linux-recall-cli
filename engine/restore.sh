#!/usr/bin/env bash
# One-command restore of a backup snapshot onto a fresh Ubuntu VPS (or into --target for rehearsal).
# Usage: restore.sh --repo URL --password-file FILE [--snapshot latest|ID] [--target /] [--dry-run]
#                   [--skip-packages] [--skip-docker] [--no-verify] [--keep-ssh-host-keys] [--keep-staging]
# Idempotent: safe to run again. Network identity (IP, netplan, hostname, fstab, machine-id) is never restored.
# Exit: 0 ok | 1 some step failed | 2 cannot start | 3 restored but verify found drift.
set -uo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in common discover_docker discover_host plugins manifest recreate restore_packages; do source "$ENGINE_DIR/lib/$f.sh"; done

SNAP="" ACCEPT=0 ISOLATED=0 ACTIVATE=0 TARGET=/ DRY=0 SKIP_PKG=0 SKIP_DOCKER=0 NO_VERIFY=0 KEEP_SSH=0 KEEP_STAGE=0 EXCL_C="" ONLY_C="" SPACE_CHECK=1
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) export RESTIC_REPOSITORY="$2"; shift 2 ;;
    --password-file) export RESTIC_PASSWORD_FILE="$2"; shift 2 ;;
    --snapshot) SNAP="$2"; shift 2 ;;
    --target) TARGET="${2%/}"; [ -n "$TARGET" ] || TARGET=/; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --accept-latest) ACCEPT=1; shift ;;
    --exclude-container) EXCL_C="$2"; shift 2 ;;
    --only-container) ONLY_C="$2"; shift 2 ;;
    --no-space-check) SPACE_CHECK=0; shift ;;
    --isolated) ISOLATED=1; shift ;;
    --activate) ACTIVATE=1; shift ;;
    --skip-packages) SKIP_PKG=1; shift ;;
    --skip-docker) SKIP_DOCKER=1; shift ;;
    --no-verify) NO_VERIFY=1; shift ;;
    --keep-ssh-host-keys) KEEP_SSH=1; shift ;;
    --keep-staging) KEEP_STAGE=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
if [ "$ACTIVATE" = 0 ] && [ -z "$SNAP" ]; then
  if [ "$ACCEPT" = 1 ]; then SNAP=latest
  else
    echo "refusing to guess the snapshot: pass --snapshot ID (see: restic snapshots) or --accept-latest." >&2
    echo "Choose a snapshot from BEFORE any suspected compromise: an append-only key can still add malicious snapshots." >&2
    exit 2
  fi
fi
[ -n "${RESTIC_REPOSITORY:-}" ] && [ -n "${RESTIC_PASSWORD_FILE:-}" ] || [ "$ACTIVATE" = 1 ] || load_config || exit 2
IS_ROOT=0; { [ "$TARGET" = / ] || [ -z "$TARGET" ]; } && IS_ROOT=1
[ "$IS_ROOT" = 1 ] && export RESTORE_TARGET="" || export RESTORE_TARGET="$TARGET"
STAGE="${RESTORE_STAGING:-/var/restore-staging}"
# NOT applied automatically (lock-out risk, kept in vps1-etc-backup): ssh/sshd_config*, ufw, netplan, fstab, hostname, passwd...
ETC_ALLOW="cron.d cron.daily cron.hourly cron.weekly crontab systemd/system docker cloudflared nginx letsencrypt apt/sources.list.d apt/keyrings apt/preferences.d apt/trusted.gpg.d gitlab"
N=8; STEPN=0; rc=0
if [ "$ISOLATED" = 1 ] || [ "$ACTIVATE" = 1 ]; then ISOLATED_LIST="$TARGET/var/lib/vps-backup/isolated.txt"; fi
if [ "$ISOLATED" = 1 ]; then export RESTORE_ISOLATED=1 ISOLATED_LIST; mkdir -p "$(dirname "$ISOLATED_LIST")"; : > "$ISOLATED_LIST"; fi
if [ "$ACTIVATE" = 1 ]; then
  [ -s "$ISOLATED_LIST" ] || { log_info "nothing to activate"; exit 0; }
  while read -r kind a b; do
    case "$kind" in
      container) docker update --restart "${b:-no}" "$a" >/dev/null 2>&1 || true; docker start "$a" >/dev/null || { log_error "cannot start $a"; rc=1; } ;;
      unit) systemctl daemon-reload >/dev/null 2>&1; systemctl enable --now "$a" >/dev/null 2>&1 || { log_error "cannot enable $a"; rc=1; } ;;
    esac
  done < "$ISOLATED_LIST"
  [ "$rc" -ne 0 ] || : > "$ISOLATED_LIST"
  exit "$rc"
fi
step() { STEPN=$((STEPN+1)); echo "$(_c '1;36' "STEP $STEPN/$N:") $*" >&2; }
do_() { if [ "$DRY" = 1 ]; then echo "  would: $*" >&2; else "$@"; fi; }

step "connect to repository"
timeout 120 restic snapshots --compact --last >/dev/null 2>&1 || { log_error "cannot open restic repository"; exit 2; }
restic snapshots "$SNAP" --json 2>/dev/null | jq -e 'length>0' >/dev/null || { log_error "snapshot $SNAP not found"; exit 2; }

# disk space: the snapshot is unpacked into staging and then copied to the target (about 2x), plus Docker images on top
size_b="$(restic stats "$SNAP" --json 2>/dev/null | jq -r '.total_size // 0')"
need_mb=$(( ${size_b:-0} / 1048576 * 2 + 2048 ))
free_mb="$(df -Pm "$(dirname "$STAGE")" | awk 'NR==2{print $4}')"
echo "space: need ~${need_mb} MB for staging + files (Docker images are pulled in addition), free ${free_mb} MB" >&2
if [ "$SPACE_CHECK" = 1 ] && [ "${free_mb:-0}" -lt "$need_mb" ]; then
  log_error "not enough disk space (need ~${need_mb} MB, free ${free_mb} MB). Use a bigger disk, or --exclude-container for the big apps, or --no-space-check."
  exit 2
fi

if [ "$DRY" = 1 ]; then
  step "fetch snapshot $SNAP into $STAGE";           echo "  would: restic restore $SNAP --target $STAGE" >&2
  step "restore files (allowlisted /etc, merged authorized_keys, fresh DB dirs)"; echo "  would: rsync backup paths into $TARGET" >&2
  step "packages";                                    echo "  would: reinstall manual packages (root target only)" >&2
  step "docker containers + database import";         echo "  would: recreate containers, import dumps" >&2
  step "host services";                               echo "  would: sqlite/cloudflared/systemd units" >&2
  step "verify";                                      echo "  would: run verify.sh" >&2
  step "summary";                                     echo "dry-run complete: nothing was changed" >&2
  exit 0
fi

step "fetch snapshot $SNAP into $STAGE"
rm -rf "$STAGE"; mkdir -p "$STAGE"; chmod 700 "$STAGE"
restic restore "$SNAP" --target "$STAGE" --quiet || { log_error "restic restore failed"; exit 2; }
WORK="$(find "$STAGE" -type d -name vps-backup-work | head -n1)"
[ -n "$WORK" ] || { log_error "snapshot has no vps-backup-work dir (not made by this engine?)"; exit 2; }
DUMPS="$WORK/dumps"; INV="$WORK/inventory.json"; MAN="$WORK/manifest.json"; INSPECT="$WORK/docker-inspect.json"
[ -f "$INSPECT" ] || echo '[]' > "$INSPECT"

step "restore files"
# directories of DB containers whose dump succeeded are NOT copied: they get fresh data + dump import
EXCL="$(mktemp)"
while IFS= read -r c; do
  nm="$(jq -r .name <<<"$c")"; img="$(jq -r .image <<<"$c")"
  [ "$(db_kind "$img")" != unknown ] || continue
  ok=0; for m in "$DUMPS"/*/"$(printf '%s' "$nm" | tr -c 'A-Za-z0-9._-' '_')"/meta.json; do
    [ -f "$m" ] && [ "$(jq -r .status "$m")" = OK ] && ok=1; done
  [ "$ok" = 1 ] || continue
  db_data_mount_sources "$c" "$DOCKER_ROOT" >> "$EXCL"
done < <(jq -c '.docker[]?' "$INV")

merge_keys() { # merge_keys <staged_file> <dest_file>
  mkdir -p "$(dirname "$2")"; touch "$2"; chmod 600 "$2"
  while IFS= read -r l; do [ -n "$l" ] && { grep -qxF "$l" "$2" || echo "$l" >> "$2"; }; done < "$1"
}
RSEXCL="$(mktemp)"
while IFS= read -r p; do
  [ -n "$p" ] || continue
  src="$STAGE$p"; [ -e "$src" ] || continue
  if [ "$p" = /etc ]; then
    allow="$ETC_ALLOW"; [ "$KEEP_SSH" = 1 ] && allow="$allow ssh/ssh_host_ed25519_key ssh/ssh_host_ed25519_key.pub ssh/ssh_host_rsa_key ssh/ssh_host_rsa_key.pub"
    for a in $allow; do
      [ -e "$STAGE/etc/$a" ] || continue
      ropts=(--exclude authorized_keys)
      case "$a" in apt/*) ropts+=(--ignore-existing --exclude ubuntu.sources --exclude sources.list) ;; esac   # never replace the new provider's mirrors
      rsync -a --relative "${ropts[@]}" "$STAGE/./etc/$a" "$TARGET/" || log_warn "rsync of /etc/$a failed"
    done
    mkdir -p "$TARGET/root"; rm -rf "$TARGET/root/vps1-etc-backup"; cp -a "$STAGE/etc" "$TARGET/root/vps1-etc-backup"; chmod 700 "$TARGET/root/vps1-etc-backup"
    continue
  fi
  if [ -f "$src" ]; then mkdir -p "$(dirname "$TARGET$p")"; cp -a "$src" "$TARGET$p"; continue; fi
  : > "$RSEXCL"; echo authorized_keys >> "$RSEXCL"
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    [ "$x" = "$p" ] && continue 2
    case "$x" in "$p"/*) echo "/${x#"$p"/}" >> "$RSEXCL" ;; esac
  done < "$EXCL"
  mkdir -p "$TARGET$p"
  rsync -a --exclude-from="$RSEXCL" "$src/" "$TARGET$p/" || { log_error "rsync failed for $p"; rc=1; }
  while IFS= read -r k; do merge_keys "$k" "$TARGET${k#"$STAGE"}"; done < <(find "$src" -name authorized_keys -type f 2>/dev/null)
done < "$WORK/paths.txt"
rm -f "$EXCL" "$RSEXCL"

# SQLite files are restored BEFORE any container starts (a running app may hold them open)
for d in "$DUMPS"/sqlite/*; do
  [ -d "$d" ] || continue
  ( source "$PLUGINS_DIR/sqlite.sh"; plugin_restore_host "$d" ) || { log_error "sqlite restore failed for $d"; rc=1; }
done

step "packages"
if [ "$SKIP_PKG" = 1 ] || [ "$IS_ROOT" = 0 ]; then log_info "skipped (--skip-packages or non-root target)"
else
  apt-get update -qq || log_warn "apt-get update failed"
  apt-get install -y -qq rsync restic jq curl sqlite3 >/dev/null || log_warn "base tools install failed"
  command -v docker >/dev/null 2>&1 || apt-get install -y -qq docker.io >/dev/null || log_warn "docker install failed"
  install_packages "$MAN" || rc=1
fi

step "docker containers and database import"
if [ "$SKIP_DOCKER" = 1 ] || ! command -v docker >/dev/null 2>&1 || [ "$(jq 'length' "$INSPECT")" = 0 ]; then
  log_info "skipped (no docker, --skip-docker, or no containers in snapshot)"
else
  [ "$IS_ROOT" = 0 ] || systemctl enable --now docker >/dev/null 2>&1 || true
  filter_containers "$INSPECT" "$EXCL_C" "$ONLY_C" > "$STAGE/inspect.filtered.json"
  [ -z "$EXCL_C$ONLY_C" ] || log_info "partial restore: excluding [${EXCL_C:-none}], only [${ONLY_C:-all}]"
  restore_containers "$STAGE/inspect.filtered.json" "$INV" "$DUMPS" || rc=1
fi

step "host services"
for d in "$DUMPS"/cloudflared/*; do
  [ -d "$d" ] || continue
  plugin="$(basename "$(dirname "$d")")"
  ( source "$PLUGINS_DIR/$plugin.sh"; plugin_restore_host "$d" ) || { log_error "restore of $plugin failed"; rc=1; }
done
if [ "$IS_ROOT" = 1 ]; then
  systemctl daemon-reload >/dev/null 2>&1 || true
  while IFS= read -r u; do
    [ -f "/etc/systemd/system/$u" ] || continue
    if [ "$ISOLATED" = 1 ]; then echo "unit $u" >> "$ISOLATED_LIST"
    else systemctl enable --now "$u" >/dev/null 2>&1 || log_warn "could not enable $u"; fi
  done < <(jq -r '.host.systemd_enabled[]?' "$MAN")
fi

step "verify"
if [ "$NO_VERIFY" = 1 ] || [ "$IS_ROOT" = 0 ]; then log_info "skipped (verify only meaningful on the real root)"
else
  "$ENGINE_DIR/verify.sh" --snapshot "$SNAP"; vrc=$?
  [ "$vrc" -eq 0 ] || { [ "$rc" -ne 0 ] || { [ "$vrc" -eq 1 ] && rc=3 || rc=1; }; }
fi

step "summary"
[ "$KEEP_STAGE" = 1 ] || rm -rf "$STAGE"
echo "Full copy of the source /etc is in $TARGET/root/vps1-etc-backup (not applied). Restore finished with code $rc." >&2
exit "$rc"
