#!/usr/bin/env bash
# One-command installer for the VPS backup engine (run on the VPS you want to back up, as root).
#
#   curl -fsSL https://git.awatrust.vn/awa/os-replica/-/raw/main/engine/bootstrap.sh | sudo bash -s -- --dry-run
#   curl -fsSL https://git.awatrust.vn/awa/os-replica/-/raw/main/engine/bootstrap.sh | sudo bash
#
# SAFER than piping into a root shell: download it, read it, then run it (and pin the version):
#   curl -fsSLo bootstrap.sh https://git.awatrust.vn/awa/os-replica/-/raw/<TAG>/engine/bootstrap.sh
#   less bootstrap.sh && sudo REF=<TAG> EXPECTED_SHA256=<sha256 of the tarball> bash bootstrap.sh --dry-run
#
# Environment (all optional):
#   REPO_URL         default https://git.awatrust.vn/awa/os-replica
#   REF              branch, tag or commit to install (default main). PIN A TAG/COMMIT for production.
#   EXPECTED_SHA256  sha256 of the downloaded tarball; the install aborts on mismatch.
#   GIT_TOKEN        GitLab token for a private repo (sent via curl stdin, never on the command line).
#   ARCHIVE_URL      override the full tarball URL (file:// works, used by the tests).
#   CONF_DIR / INSTALL_DIR  passed through to install.sh.
# Secrets are never taken from the command line: if /etc/vps-backup/backup.env is missing you are prompted on the terminal.
# Arguments after the script name are passed to engine/install.sh (e.g. --dry-run).
set -euo pipefail

REPO_URL="${REPO_URL:-https://git.awatrust.vn/awa/os-replica}"
REF="${REF:-main}"
ARCHIVE_URL="${ARCHIVE_URL:-$REPO_URL/-/archive/$REF/os-replica-$REF.tar.gz}"
CONF_DIR="${CONF_DIR:-/etc/vps-backup}"
export CONF_DIR

# colors only on a terminal; NO_COLOR disables, FORCE_COLOR=1 forces
if [ -z "${NO_COLOR:-}" ] && { [ -n "${FORCE_COLOR:-}" ] || [ -t 2 ]; }; then
  C_TAG=$'\033[1;36m'; C_ERR=$'\033[1;31m'; C_WARN=$'\033[33m'; C_OFF=$'\033[0m'
else C_TAG=""; C_ERR=""; C_WARN=""; C_OFF=""; fi
say() { case "$*" in ERROR:*) echo "${C_ERR}[bootstrap] $*${C_OFF}" >&2 ;; WARNING:*) echo "${C_WARN}[bootstrap] $*${C_OFF}" >&2 ;; *) echo "${C_TAG}[bootstrap]${C_OFF} $*" >&2 ;; esac; }
die() { say "ERROR: $*"; exit "${2:-1}"; }

DRY=0; for a in "$@"; do [ "$a" = "--dry-run" ] && DRY=1; done
if [ "$DRY" = 0 ] && [ "$(id -u)" -ne 0 ]; then die "run the real install as root (use sudo)" 2; fi

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
tgz="$tmp/src.tgz"

say "downloading $ARCHIVE_URL"
if command -v curl >/dev/null 2>&1; then
  if [ -n "${GIT_TOKEN:-}" ]; then
    printf 'header = "PRIVATE-TOKEN: %s"\n' "$GIT_TOKEN" | curl -fsSL --config - -o "$tgz" "$ARCHIVE_URL" || die "download failed"
  else
    curl -fsSL -o "$tgz" "$ARCHIVE_URL" || die "download failed"
  fi
elif command -v wget >/dev/null 2>&1; then
  [ -z "${GIT_TOKEN:-}" ] || die "GIT_TOKEN needs curl (wget would put the token on the command line)" 2
  wget -q -O "$tgz" "$ARCHIVE_URL" || die "download failed"
else
  die "need curl or wget (apt-get install -y curl)" 2
fi

if [ -n "${EXPECTED_SHA256:-}" ]; then
  actual="$(sha256sum "$tgz" | cut -d' ' -f1)"
  [ "$actual" = "$EXPECTED_SHA256" ] || die "checksum mismatch (expected $EXPECTED_SHA256, got $actual); refusing to run" 3
  say "checksum OK"
else
  say "WARNING: no EXPECTED_SHA256 given; the downloaded code is NOT verified. Pin REF to a tag/commit and set EXPECTED_SHA256 for production."
fi

mkdir -p "$tmp/src"
tar -xzf "$tgz" -C "$tmp/src" --strip-components=1 || die "cannot unpack the archive"
[ -f "$tmp/src/engine/install.sh" ] || die "archive has no engine/install.sh (wrong REPO_URL or REF?)"
chmod +x "$tmp/src/engine/"*.sh "$tmp/src/engine/admin/"*.sh "$tmp/src/engine/vpsbk" 2>/dev/null || true
printf 'ref=%s
sha256=%s
' "$REF" "$(sha256sum "$tgz" | cut -d" " -f1)" > "$tmp/src/engine/VERSION"

# configuration: never from argv/env history; prompt on the terminal if missing
if [ -f "$CONF_DIR/backup.env" ]; then
  say "using existing $CONF_DIR/backup.env"
elif [ "$DRY" = 1 ]; then
  say "dry-run: would ask for repository, B2 key and restic password and create $CONF_DIR/backup.env (mode 600)"
elif [ -r /dev/tty ] && : < /dev/tty 2>/dev/null; then
  say "creating $CONF_DIR/backup.env (nothing you type is echoed to history)"
  read -r -p "RESTIC_REPOSITORY (e.g. s3:https://s3.eu-central-003.backblazeb2.com/BUCKET): " repo < /dev/tty
  read -r -p "S3 key id: " kid < /dev/tty
  read -r -s -p "S3 application key: " ksec < /dev/tty; echo >&2
  read -r -s -p "restic password (the SAME one you saved offline): " pw < /dev/tty; echo >&2
  read -r -p "alert webhook URL (optional, Enter to skip): " hook < /dev/tty
  [ -n "$repo" ] && [ -n "$kid" ] && [ -n "$ksec" ] && [ -n "$pw" ] || die "repository, key id, key and password are all required" 2
  # subshell: the strict umask must NOT leak into install.sh (it made the systemd units 0600)
  ( umask 077
    install -d -m 700 "$CONF_DIR"
    printf '%s' "$pw" > "$CONF_DIR/restic.pass"
    printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s/restic.pass\nAWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\nALERT_WEBHOOK=%s\n' \
      "$repo" "$CONF_DIR" "$kid" "$ksec" "$hook" > "$CONF_DIR/backup.env"
    chmod 600 "$CONF_DIR/backup.env" "$CONF_DIR/restic.pass" )
else
  die "no $CONF_DIR/backup.env and no terminal to ask on. Create it first (see engine/backup.conf.example), or run this script from an interactive shell." 2
fi

say "running engine/install.sh $*"
"$tmp/src/engine/install.sh" "$@"
