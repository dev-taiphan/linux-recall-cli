#!/usr/bin/env bash
# Install the engine on the source VPS: packages, config dir, systemd timer, repo init, first backup.
# Usage: install.sh [--dry-run]   (config must already exist at /etc/vps-backup/backup.env)
# The 6-hour timer is enabled even if the first backup is partial (exit 1) or fails (exit 2): the schedule must
# exist so the next run retries. A failed first backup still makes this script exit 2 so you notice.
set -euo pipefail
ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
INSTALL_DIR="${INSTALL_DIR:-/opt/vps-backup}"
CONF_DIR="${CONF_DIR:-/etc/vps-backup}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
BIN_DIR="${BIN_DIR:-/usr/local/bin}"

if [ -z "${NO_COLOR:-}" ] && { [ -n "${FORCE_COLOR:-}" ] || [ -t 2 ]; }; then G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; O=$'\033[0m'; else G=""; Y=""; R=""; O=""; fi
run() { if [ "$DRY" = 1 ]; then echo "+ $*"; else "$@"; fi; }

run apt-get update -qq
run apt-get install -y -qq restic jq curl sqlite3 rsync
run install -d -m 700 "$CONF_DIR"
run install -d -m 755 "$INSTALL_DIR"
run cp -a "$ENGINE_DIR/." "$INSTALL_DIR/"
run chmod +x "$INSTALL_DIR"/*.sh "$INSTALL_DIR"/admin/*.sh "$INSTALL_DIR/vpsbk"
run ln -sf "$INSTALL_DIR/vpsbk" "$BIN_DIR/vpsbk"
run install -m 644 "$ENGINE_DIR/systemd/vps-backup.service" "$ENGINE_DIR/systemd/vps-backup.timer" "$SYSTEMD_DIR/"
run systemctl daemon-reload

if [ "$DRY" = 1 ]; then
  echo "+ restic init   (only if the repository at \$RESTIC_REPOSITORY is empty)"
  echo "+ $INSTALL_DIR/backup.sh   (first backup; exit 1 = partial is tolerated)"
  run systemctl enable --now vps-backup.timer
  exit 0
fi

set -a; . "$CONF_DIR/backup.env"; set +a
restic cat config >/dev/null 2>&1 || restic init

brc=0
"$INSTALL_DIR/backup.sh" || brc=$?
systemctl enable --now vps-backup.timer

case "$brc" in
  0) echo "${G}Installed. First backup OK; the 6-hour timer is enabled.${O}" ;;
  1) echo "${Y}Installed. The first backup was partial (a dump failed, some data is uncovered, or some files were unreadable): read the warnings above. The 6-hour timer is enabled.${O}" ;;
  *) echo "${R}The first backup FAILED (exit $brc): read the errors above. The 6-hour timer is enabled so it will retry.${O}" >&2; exit 2 ;;
esac
echo "Store the restic password OFF this VPS. Quick status any time: sudo vpsbk"
