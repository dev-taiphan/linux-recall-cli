#!/usr/bin/env bats
setup() {
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/os-replica-main" "$T/bin"
  cp -r /engine "$T/os-replica-main/engine"
  tar -czf "$T/src.tgz" -C "$T" os-replica-main
  export ARCHIVE_URL="file://$T/src.tgz" CONF_DIR="$T/conf" INSTALL_DIR="$T/inst"
}

@test "--dry-run downloads, unpacks and prints the install plan without touching the system" {
  run /engine/bootstrap.sh --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"restic init"* ]]
  [[ "$output" == *"systemctl enable --now vps-backup.timer"* ]]
  [ ! -e "$CONF_DIR" ]
  [ ! -e "$INSTALL_DIR" ]
}

@test "a wrong EXPECTED_SHA256 aborts before anything is run" {
  export EXPECTED_SHA256=deadbeef
  run /engine/bootstrap.sh --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum"* ]]
  [[ "$output" != *"restic init"* ]]
}

@test "the correct EXPECTED_SHA256 is accepted" {
  export EXPECTED_SHA256="$(sha256sum "$T/src.tgz" | cut -d' ' -f1)"
  run /engine/bootstrap.sh --dry-run
  [ "$status" -eq 0 ]
}

@test "without a pinned checksum it warns loudly" {
  run /engine/bootstrap.sh --dry-run
  [[ "$output" == *"no EXPECTED_SHA256"* ]]
}

@test "real install with no config and no terminal fails fast with a clear message (no hang, nothing installed)" {
  run bash -c '/engine/bootstrap.sh < /dev/null'
  [ "$status" -eq 2 ]
  [[ "$output" == *"backup.env"* ]]
  [ ! -e "$INSTALL_DIR" ]
}

@test "the default archive URL is built from REPO_URL and REF (pin a tag or commit)" {
  cat > "$T/bin/curl" <<'S'
#!/bin/bash
echo "$@" >> "$CURL_LOG"; cat > /dev/null 2>&1 || true
for ((i=1;i<=$#;i++)); do [ "${!i}" = -o ] && { j=$((i+1)); cp "$SRC_TGZ" "${!j}"; }; done
exit 0
S
  chmod +x "$T/bin/curl"; export PATH="$T/bin:$PATH" CURL_LOG="$T/curl.log" SRC_TGZ="$T/src.tgz"
  unset ARCHIVE_URL
  REPO_URL="https://git.example/awa/os-replica" REF="v1.2.3" run /engine/bootstrap.sh --dry-run
  [ "$status" -eq 0 ]
  grep -q 'https://git.example/awa/os-replica/-/archive/v1.2.3/os-replica-v1.2.3.tar.gz' "$T/curl.log"
}

@test "GIT_TOKEN is sent through curl's stdin config, never on the command line" {
  cat > "$T/bin/curl" <<'S'
#!/bin/bash
echo "$@" >> "$CURL_LOG"; cat > "$STDIN_LOG"
for ((i=1;i<=$#;i++)); do [ "${!i}" = -o ] && { j=$((i+1)); cp "$SRC_TGZ" "${!j}"; }; done
exit 0
S
  chmod +x "$T/bin/curl"; export PATH="$T/bin:$PATH" CURL_LOG="$T/curl.log" STDIN_LOG="$T/stdin.log" SRC_TGZ="$T/src.tgz"
  GIT_TOKEN="glpat-SECRET-TOKEN-123" run /engine/bootstrap.sh --dry-run
  [ "$status" -eq 0 ]
  ! grep -q 'SECRET-TOKEN-123' "$T/curl.log"
  grep -q 'PRIVATE-TOKEN: glpat-SECRET-TOKEN-123' "$T/stdin.log"
  [[ "$output" != *"SECRET-TOKEN-123"* ]]
}

@test "refuses to run a real install as a non-root user" {
  run setpriv --reuid=65534 --regid=65534 --clear-groups /engine/bootstrap.sh
  [ "$status" -eq 2 ]
  [[ "$output" == *"root"* ]]
}

@test "bootstrap records which version it installed (ref + tarball sha256) for 'vpsbk status'" {
  printf '#!/bin/bash\ncat "$(dirname "$0")/VERSION"\n' > "$T/os-replica-main/engine/install.sh"; chmod +x "$T/os-replica-main/engine/install.sh"
  tar -czf "$T/src.tgz" -C "$T" os-replica-main
  mkdir -p "$T/conf"; echo "RESTIC_REPOSITORY=x" > "$T/conf/backup.env"
  REF=v1.2.3 run /engine/bootstrap.sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"ref=v1.2.3"* ]]
  [[ "$output" == *"sha256=$(sha256sum "$T/src.tgz" | cut -d' ' -f1)"* ]]
}
