#!/usr/bin/env bash
# Host-level (non-Docker) discovery. Source after common.sh.

_unit_file() {
  local u="$1" d
  for d in /etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
    [ -f "$d/$u" ] && { echo "$d/$u"; return 0; }
  done
  return 1
}

# host_service_paths <unit>: candidate config/data/app dirs for a systemd service (one per line, deduped).
host_service_paths() {
  local unit="$1" svc f line val exe
  svc="${unit%.service}"; svc="${svc%%@*}"
  {
    echo "/etc/$svc"; echo "/var/lib/$svc"
    if f="$(_unit_file "$unit")"; then
      while IFS= read -r line; do
        case "$line" in
          WorkingDirectory=*) val="${line#WorkingDirectory=}"; val="${val#-}"; [ "${val:0:1}" = "/" ] && echo "$val" ;;
          EnvironmentFile=*)  val="${line#EnvironmentFile=}"; val="${val#-}"; [ "${val:0:1}" = "/" ] && echo "$val" ;;
          ExecStart=*)
            val="${line#ExecStart=}"; val="${val#[-@+!:]}"; exe="${val%% *}"
            case "$exe" in
              /opt/*|/srv/*|/home/*) echo "$exe" | cut -d/ -f1-3 ;;
              /usr/local/*)          echo "$exe" ;;
              /*)                    dirname "$exe" ;;
            esac ;;
        esac
      done < "$f"
    fi
  } | awk 'NF && !seen[$0]++'
}

_packages_json() {
  local manual; manual="$(mktemp)"
  apt-mark showmanual 2>/dev/null | sort > "$manual"
  dpkg-query -W -f='${Package}\t${Version}\n' 2>/dev/null | jq -Rcn --rawfile m "$manual" '
    ($m | split("\n") | map(select(length>0))) as $man
    | [inputs | split("\t") | {name: .[0], version: .[1], manual: (.[0] as $n | $man | index($n) != null)}]'
  rm -f "$manual"
}

_listening_json() {
  ss -tulnpH 2>/dev/null | while read -r proto _ _ _ local _ proc; do
    port="${local##*:}"; addr="${local%:*}"
    pname="$(sed -n 's/.*(("\([^"]*\)".*/\1/p' <<<"$proc")"
    pid="$(sed -n 's/.*pid=\([0-9]*\).*/\1/p' <<<"$proc")"
    bin=""; [ -n "$pid" ] && bin="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
    jq -cn --arg p "$proto" --arg a "$addr" --argjson port "${port:-0}" --arg n "$pname" --arg pid "$pid" --arg b "$bin" \
      '{proto:$p,addr:$a,port:$port,process:$n,pid:($pid|tonumber? // 0),binary:$b}'
  done | jq -cs 'unique_by([.proto,.port,.addr])'
}

_files_json() { # _files_json <glob...> : existing paths as JSON array
  local f; for f in "$@"; do [ -e "$f" ] && echo "$f"; done | jq -Rcn '[inputs]'
}

discover_host() {
  local os kernel users snaps
  os="$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
  kernel="$(uname -r)"
  users="$(awk -F: '$3>=1000 || $3==0 {printf "%s\t%s\t%s\t%s\n",$1,$3,$6,$7}' /etc/passwd \
    | jq -Rcn '[inputs|split("\t")|{name:.[0],uid:(.[1]|tonumber),home:.[2],shell:.[3]}]')"
  snaps="$(command -v snap >/dev/null && snap list 2>/dev/null | awk 'NR>1{print $1}' | jq -Rcn '[inputs]' || echo '[]')"
  jq -cn \
    --arg os "$os" --arg kernel "$kernel" \
    --argjson packages "$(_packages_json)" \
    --argjson apt_sources "$(_files_json /etc/apt/sources.list /etc/apt/sources.list.d/* /etc/apt/keyrings/* /etc/apt/trusted.gpg.d/* /usr/share/keyrings/*-archive-keyring.gpg /etc/apt/preferences /etc/apt/preferences.d/* /etc/apt/apt.conf.d/*)" \
    --argjson systemd_enabled "$(find /etc/systemd/system -path '*.wants/*' \( -type l -o -type f \) -printf '%f\n' 2>/dev/null | sort -u | jq -Rcn '[inputs]')" \
    --argjson listening "$(_listening_json)" \
    --argjson users "$users" \
    --argjson crontabs "$(_files_json /var/spool/cron/crontabs/* /etc/crontab /etc/cron.d/*)" \
    --argjson snaps "$snaps" \
    --argjson local_bin "$(find /usr/local/bin /usr/local/sbin -maxdepth 1 -type f 2>/dev/null | sort | jq -Rcn '[inputs]')" \
    '{os:$os,kernel:$kernel,packages:$packages,apt_sources:$apt_sources,systemd_enabled:$systemd_enabled,listening:$listening,users:$users,crontabs:$crontabs,snaps:$snaps,local_bin:$local_bin}'
}

# discover_sqlite: JSON array of real SQLite files (magic-header checked) under SQLITE_SCAN_DIRS.
discover_sqlite() {
  local d f dirs="${SQLITE_SCAN_DIRS:-/opt /srv /home /root /var/lib /usr/local}"
  for d in $dirs; do
    [ -d "$d" ] || continue
    find "$d" -maxdepth 6 -path /var/lib/docker -prune -o -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -size +0 -print 2>/dev/null
  done | while IFS= read -r f; do
    # strip NUL bytes first: binary files (BoltDB etc.) would make bash warn "ignored null byte"
    [ "$(head -c 15 "$f" 2>/dev/null | tr -d '\000')" = "SQLite format 3" ] && printf '%s\n' "$f"
  done | jq -Rcn '[inputs]'
}
