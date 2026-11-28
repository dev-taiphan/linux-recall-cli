#!/usr/bin/env bash
# Common helpers: logging (with secret redaction), config, alerts, locks, disk check.
# Sourced by every engine script. Does not set shell options itself.

LOCK_DIR="${LOCK_DIR:-/run}"

# Replace values of secret-looking env vars (*PASSWORD*, *KEY*, *TOKEN*, *SECRET*) in a string.
_redact() {
  local s="$1" name val
  while IFS='=' read -r name val; do
    case "$name" in *PASSWORD_FILE) continue ;; esac
    case "$name" in *PASSWORD*|*KEY*|*TOKEN*|*SECRET*) ;; *) continue ;; esac
    [ "${#val}" -ge 4 ] || continue
    s="${s//"$val"/[REDACTED]}"
  done < <(env)
  printf '%s' "$s"
}

# Colors: only on a terminal (never in journald/pipes), NO_COLOR disables, FORCE_COLOR=1 forces.
_use_color() { [ -z "${NO_COLOR:-}" ] && { [ -n "${FORCE_COLOR:-}" ] || [ -t "${1:-2}" ]; }; }

# _c <ansi-code> <text>: colored text (plain when colors are off)
_c() { if _use_color 2; then printf '\033[%sm%s\033[0m' "$1" "$2"; else printf '%s' "$2"; fi; }

_log() {
  local lvl="$1" msg ts code
  msg="$(_redact "$2")"; ts="$(date -u +%FT%TZ)"
  if ! _use_color 2; then printf '%s [%s] %s\n' "$ts" "$lvl" "$msg" >&2; return 0; fi
  case "$lvl" in
    INFO|ALERT-INFO) code=32 ;;
    WARN|ALERT-WARN) code=33 ;;
    ERROR|ALERT-ERROR) code=31 ;;
    *) code=0 ;;
  esac
  case "$lvl" in
    INFO) printf '\033[2m%s\033[0m \033[%sm[%s]\033[0m %s\n' "$ts" "$code" "$lvl" "$msg" >&2 ;;
    *)    printf '\033[2m%s\033[0m \033[%sm[%s] %s\033[0m\n' "$ts" "$code" "$lvl" "$msg" >&2 ;;
  esac
}

# colorize_report: color a verify report on stdout (MATCH green, EXPECTED-DIFF yellow, DIFF/MISSING red, summary bold)
colorize_report() {
  if ! _use_color 1; then cat; return; fi
  local e=$'\033' r=$'\033[0m'
  sed -E \
    -e "s/^(MATCH)( |$)/${e}[32m\1${r}\2/" \
    -e "s/^(EXPECTED-DIFF)( |$)/${e}[33m\1${r}\2/" \
    -e "s/^(DIFF|MISSING)( |$)/${e}[31m\1${r}\2/" \
    -e "s/^(SUMMARY)/${e}[1m\1${r}/" \
    -e "s/^(RESULT: PASS)/${e}[1;32m\1${r}/" \
    -e "s/^(RESULT: FAIL)/${e}[1;31m\1${r}/"
}
log_info()  { _log INFO  "$*"; }
log_warn()  { _log WARN  "$*"; }
log_error() { _log ERROR "$*"; }

# Source the env file and verify required settings.
load_config() {
  local f="${VPS_BACKUP_CONF:-/etc/vps-backup/backup.env}"
  [ -r "$f" ] || { log_error "config not readable: $f"; return 1; }
  set -a; . "$f"; set +a
  local v
  for v in RESTIC_REPOSITORY RESTIC_PASSWORD_FILE; do
    [ -n "${!v:-}" ] || { log_error "missing required config: $v"; return 1; }
  done
}

# alert <level> <message>: log, and POST JSON to $ALERT_WEBHOOK when set.
alert() {
  local level="$1"; shift
  local msg; msg="$(_redact "$*")"
  _log "ALERT-${level^^}" "$msg"
  [ -n "${ALERT_WEBHOOK:-}" ] || return 0
  local body
  body="$(jq -cn --arg l "$level" --arg m "$msg" --arg h "$(hostname)" '{level:$l,message:$m,host:$h}')"
  curl -fsS -m 10 -H 'Content-Type: application/json' -d "$body" "$ALERT_WEBHOOK" >/dev/null 2>&1 \
    || log_warn "alert webhook delivery failed"
  return 0
}

# acquire_lock <name>: non-blocking flock held for the life of the calling shell.
acquire_lock() {
  local fd
  exec {fd}>"$LOCK_DIR/vps-backup-$1.lock" || return 1
  flock -n "$fd" || return 1
}

# require_free_space <path> <min_mb>
require_free_space() {
  local avail
  avail="$(df -Pm "$1" | awk 'NR==2{print $4}')"
  if [ "${avail:-0}" -lt "$2" ]; then
    log_error "low disk space on $1: ${avail}MB free, need ${2}MB"
    return 1
  fi
}
