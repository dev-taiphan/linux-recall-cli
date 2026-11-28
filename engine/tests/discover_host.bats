#!/usr/bin/env bats
setup() { source /engine/lib/common.sh; source /engine/lib/discover_host.sh; }

@test "packages marks apt-mark manual packages manual=true" {
  apt-mark manual jq >/dev/null
  out="$(discover_host)"
  jq -e '.packages[] | select(.name=="jq" and .manual==true and (.version|length>0))' <<<"$out" >/dev/null
}
@test "packages marks auto-installed dependency manual=false" {
  apt-mark auto libjq1 >/dev/null
  jq -e '.packages[] | select(.name=="libjq1" and .manual==false)' <<<"$(discover_host)" >/dev/null
}
@test "listening maps nc -l to its process and binary" {
  nc -l -p 19999 >/dev/null 2>&1 &
  pid=$!; sleep 0.5
  out="$(discover_host)"
  kill $pid 2>/dev/null || true
  jq -e '.listening[] | select(.port==19999 and .process=="nc" and .proto=="tcp" and (.binary|length>0))' <<<"$out" >/dev/null
}
@test "host_service_paths reads WorkingDirectory and ExecStart dir from a custom unit" {
  cat > /etc/systemd/system/myapp.service <<'U'
[Service]
WorkingDirectory=/srv/myapp
ExecStart=/opt/myapp/bin/run --port 1
U
  run host_service_paths myapp.service
  [[ "$output" == *"/srv/myapp"* ]]
  [[ "$output" == *"/opt/myapp"* ]]
  [[ "$output" == *"/etc/myapp"* ]]
  [[ "$output" == *"/var/lib/myapp"* ]]
}
@test "apt_sources includes third-party list, sources and keyrings" {
  mkdir -p /etc/apt/sources.list.d /etc/apt/keyrings
  echo "deb http://x y z" > /etc/apt/sources.list.d/vpsbk-test.list
  echo k > /etc/apt/keyrings/vpsbk-test.gpg
  out="$(discover_host)"
  jq -e '.apt_sources | index("/etc/apt/sources.list.d/vpsbk-test.list")' <<<"$out" >/dev/null
  jq -e '.apt_sources | index("/etc/apt/keyrings/vpsbk-test.gpg")' <<<"$out" >/dev/null
}
@test "systemd_enabled lists units from wants symlinks" {
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -sf /etc/systemd/system/myapp.service /etc/systemd/system/multi-user.target.wants/myapp.service
  jq -e '.systemd_enabled | index("myapp.service")' <<<"$(discover_host)" >/dev/null
}
@test "local_bin lists files in /usr/local/bin" {
  echo x > /usr/local/bin/vpsbk-custom; chmod +x /usr/local/bin/vpsbk-custom
  jq -e '.local_bin | index("/usr/local/bin/vpsbk-custom")' <<<"$(discover_host)" >/dev/null
}
@test "discover_host output has os, kernel, users, crontabs, snaps keys" {
  jq -e 'has("os") and has("kernel") and has("users") and has("crontabs") and has("snaps")' <<<"$(discover_host)" >/dev/null
}

@test "discover_sqlite finds real sqlite files and ignores fake .db files" {
  mkdir -p /srv/vpsbk-sq
  sqlite3 /srv/vpsbk-sq/app.sqlite "create table a(x); insert into a values (1);"
  echo "not a db" > /srv/vpsbk-sq/fake.db
  out="$(SQLITE_SCAN_DIRS=/srv/vpsbk-sq discover_sqlite)"
  rm -rf /srv/vpsbk-sq
  jq -e 'index("/srv/vpsbk-sq/app.sqlite")' <<<"$out" >/dev/null
  ! jq -e 'index("/srv/vpsbk-sq/fake.db")' <<<"$out" >/dev/null
}
