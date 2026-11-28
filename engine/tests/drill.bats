#!/usr/bin/env bats
setup() {
  T="$BATS_TEST_TMPDIR"; mkdir -p "$T/bin"; export SSHLOG="$T/ssh.log"; : > "$SSHLOG"
  # fake ssh: logs "<host>: <command>"; behaviour driven by env
  cat > "$T/bin/ssh" <<'S'
#!/bin/bash
args=("$@"); while [[ "${args[0]}" == -* ]]; do if [ "${args[0]}" = -o ]; then args=("${args[@]:2}"); else args=("${args[@]:1}"); fi; done
host="${args[0]}"; cmd="${args[*]:1}"
echo "$host: $cmd" >> "$SSHLOG"
case "$cmd" in
  *"docker ps"*) printf 'web nginx:1\ndb postgres:16\ngl gitlab/gitlab-ce:latest\nkeepme busybox\n' ;;
  *backup.sh*)   exit "${FAKE_BACKUP_RC:-0}" ;;
  *restore.sh*)  echo "SUMMARY match=10 diff=${FAKE_DIFF:-0}"; exit "${FAKE_RESTORE_RC:-0}" ;;
esac
exit 0
S
  printf '#!/bin/bash\necho "scp $*" >> "$SSHLOG"\n' > "$T/bin/scp"
  printf '#!/bin/bash\necho "rsync $*" >> "$SSHLOG"\n' > "$T/bin/rsync"
  chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH"
  echo 'RESTIC_REPOSITORY=x' > "$T/read.env"
  # drill stubs
  printf '#!/bin/bash\necho "$*" >> "$RESTORE_ARGS"; echo "restore stub: $*"; echo "SUMMARY match=10 diff=${FAKE_DIFF:-0}"; exit "${FAKE_RESTORE_RC:-0}"\n' > "$T/restore_stub.sh"
  chmod +x "$T/restore_stub.sh"
  export RESTORE_ARGS="$T/restore.args"
  export RESTORE_SH="$T/restore_stub.sh" ALERT_WEBHOOK="http://127.0.0.1:18200/h" DRILL_CONFIRM_THROWAWAY=yes
}

# ---------------- drill ----------------
@test "drill alerts PASS on match and exits 0" {
  nc -l -p 18200 > "$T/req" 3>&- &
  run /engine/drill.sh
  [ "$status" -eq 0 ]
  sleep 0.5; grep -q 'PASS' "$T/req"
  kill %1 2>/dev/null || true
}

@test "drill alerts FAIL with drift summary when restore reports drift (exit 3) and exits non-zero" {
  export FAKE_RESTORE_RC=3 FAKE_DIFF=2
  nc -l -p 18200 > "$T/req" 3>&- &
  run /engine/drill.sh
  [ "$status" -ne 0 ]
  sleep 0.5; grep -q 'FAIL' "$T/req"; grep -q 'diff=2' "$T/req"
  kill %1 2>/dev/null || true
}

@test "drill refuses to run unless DRILL_CONFIRM_THROWAWAY=yes (it restores onto the machine it runs on)" {
  unset DRILL_CONFIRM_THROWAWAY
  run /engine/drill.sh
  [ "$status" -eq 2 ]
  [[ "$output" == *"throwaway"* ]]
}

@test "drill timer is weekly and service runs drill.sh" {
  grep -q '^OnCalendar=Sun' /engine/systemd/vps-drill.timer
  grep -q 'drill.sh' /engine/systemd/vps-drill.service
}

@test "C1: drill restores in isolated mode so it never joins the live tunnel or CI" {
  run /engine/drill.sh
  grep -q -- '--isolated' "$RESTORE_ARGS"
}

# ---------------- cutover ----------------
run_cutover() { /engine/cutover.sh --source root@src --target root@dst --conf "$T/read.env" --password-file "$T/read.env" "$@"; }
line() { grep -n "$1" "$SSHLOG" | head -1 | cut -d: -f1; }

@test "cutover without --yes prints the plan and touches nothing" {
  run run_cutover
  [ "$status" -eq 0 ]
  [[ "$output" == *"PLAN"* ]]
  [ ! -s "$SSHLOG" ]
}

@test "C4: writers stop first, databases/GitLab stay up for the final backup and stop only AFTER it" {
  export CUTOVER_KEEP_RUNNING="keepme"
  run run_cutover --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"GO"* ]]
  grep -q 'root@src: docker stop web$' "$SSHLOG"
  ! grep -q 'docker stop.*keepme' "$SSHLOG"
  grep -q 'root@src: docker exec gl gitlab-ctl stop nginx puma sidekiq gitlab-sshd' "$SSHLOG"
  l_web=$(line 'docker stop web$'); l_bak=$(line 'backup.sh'); l_db=$(line 'docker stop db gl$'); l_res=$(line 'root@dst:.*restore.sh')
  [ "$l_web" -lt "$l_bak" ]
  [ "$l_bak" -lt "$l_db" ]
  [ "$l_db" -lt "$l_res" ]
  ! grep -q 'docker start' "$SSHLOG"
}

@test "C1: cutover stops the source tunnel before the final backup, restores isolated, activates only after GO" {
  run run_cutover --yes
  l_cf=$(line 'root@src: systemctl stop cloudflared'); l_bak=$(line 'backup.sh')
  l_res=$(line 'root@dst:.*restore.sh --isolated'); l_act=$(line 'root@dst:.*restore.sh --activate')
  [ -n "$l_cf" ]
  [ -n "$l_res" ]
  [ -n "$l_act" ]
  [ "$l_cf" -lt "$l_bak" ]
  [ "$l_res" -lt "$l_act" ]
}

@test "cutover aborts, restarts source containers + tunnel and never activates the target when verify finds drift" {
  export CUTOVER_KEEP_RUNNING="keepme" FAKE_RESTORE_RC=3
  run run_cutover --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"NO-GO"* ]]
  grep -q 'root@src: docker start web db gl$' "$SSHLOG"
  grep -q 'root@src: systemctl start cloudflared' "$SSHLOG"
  ! grep -q 'restore.sh --activate' "$SSHLOG"
}

@test "cutover aborts before restore when the final backup is not clean (exit 1) and restarts what it stopped" {
  export CUTOVER_KEEP_RUNNING="keepme" FAKE_BACKUP_RC=1
  run run_cutover --yes
  [ "$status" -eq 1 ]
  ! grep -q 'root@dst:.*restore.sh' "$SSHLOG"
  grep -q 'root@src: docker start web$' "$SSHLOG"
}

@test "cutover removes the copied credentials from the target afterwards" {
  run run_cutover --yes
  grep -q 'root@dst: rm -f' "$SSHLOG"
}
