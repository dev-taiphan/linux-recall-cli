#!/usr/bin/env bats
# install.sh (real mode) with stubbed apt-get/systemctl and a stubbed first backup.
setup() {
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/bin" "$T/conf" "$T/sysd"
  cp -r /engine "$T/eng"
  printf '#!/bin/bash\necho "backup stub ran"; exit "${FAKE_BACKUP_RC:-0}"\n' > "$T/eng/backup.sh"; chmod +x "$T/eng/backup.sh"
  for c in apt-get systemctl; do printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
  export PATH="$T/bin:$PATH" CONF_DIR="$T/conf" INSTALL_DIR="$T/inst" SYSTEMD_DIR="$T/sysd"
  export RESTIC_PASSWORD_FILE="$T/pass" RESTIC_REPOSITORY="$T/repo"; echo pw > "$T/pass"
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\n' "$T/repo" "$T/pass" > "$T/conf/backup.env"
}

@test "first backup exit 1 (partial) must NOT stop the install: timer is still enabled, exit 0 with a warning" {
  export FAKE_BACKUP_RC=1
  run "$T/eng/install.sh"
  [ "$status" -eq 0 ]
  grep -q 'systemctl enable --now vps-backup.timer' "$T/calls"
  [[ "$output" == *"partial"* ]]
}

@test "first backup exit 2 (failed): timer is still enabled so it retries, but install exits 2 loudly" {
  export FAKE_BACKUP_RC=2
  run "$T/eng/install.sh"
  [ "$status" -eq 2 ]
  grep -q 'systemctl enable --now vps-backup.timer' "$T/calls"
  [[ "$output" == *"FAILED"* ]]
}

@test "clean first backup: timer enabled, exit 0" {
  run "$T/eng/install.sh"
  [ "$status" -eq 0 ]
  grep -q 'systemctl enable --now vps-backup.timer' "$T/calls"
}

@test "systemd units are installed world-readable (0644) even under a strict umask" {
  ( umask 077; "$T/eng/install.sh" >/dev/null 2>&1 )
  [ "$(stat -c %a "$T/sysd/vps-backup.timer")" = 644 ]
  [ "$(stat -c %a "$T/sysd/vps-backup.service")" = 644 ]
}

@test "bootstrap does not leak its secret-file umask into the install" {
  # the prompt branch must use a subshell for umask 077
  ! grep -nE '^\s*umask 077' /engine/bootstrap.sh
  grep -qE '\(\s*umask 077' /engine/bootstrap.sh
}

@test "install puts a 'vpsbk' command on the PATH (symlink)" {
  export BIN_DIR="$T/binlink"; mkdir -p "$BIN_DIR"
  run "$T/eng/install.sh"
  [ -L "$BIN_DIR/vpsbk" ]
  [ "$(readlink "$BIN_DIR/vpsbk")" = "$INSTALL_DIR/vpsbk" ]
}
