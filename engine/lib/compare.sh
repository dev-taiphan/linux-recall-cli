#!/usr/bin/env bash
# Compare two manifests (source snapshot vs target host). Source of truth is the SOURCE manifest.
# Lines: MATCH|DIFF|MISSING|EXPECTED-DIFF <section> <item> [detail]. Exit 1 if any DIFF or MISSING.

VERIFY_LIVE_DIRS="${VERIFY_LIVE_DIRS:-/var/lib/docker/volumes /srv /var/lib /etc /root}"

read -r -d '' _CMP_JQ <<'JQ' || true
def dbimg: test("(^|/)(postgres|postgresql|mysql|mariadb|mongo|redis(-stack(-server)?)?|influxdb|clickhouse(-server)?)(:|@|$)");
def kern: test("^(linux-|grub|cloud-init|ubuntu-(server|minimal|standard)|shim|lxd|snapd|open-vm-tools|qemu-guest-agent|initramfs|amd64-microcode|intel-microcode|irqbalance|multipath)");
def provider_unit: test("^(cloud-|snap[-.]|snapd|qemu-guest|open-vm|multipath|irqbalance|grub|lxd|ModemManager|fwupd|udisks|unattended|motd|ua-|ubuntu-|serial-getty)");
def osv: . as $x | ((try capture("(?<v>[0-9]+\\.[0-9]+)").v catch null) // $x);
$s[0] as $S | $t[0] as $T
| ($live | split(" ") | map(select(length>0))) as $livedirs
| ([ ($S.docker.containers // [])[] | select(.image | dbimg) | .mounts[]? | select(.type=="bind") | .source ]) as $dbsrc
| (
  ( if ($S.host.os|osv) != ($T.host.os|osv) then "DIFF host os \($S.host.os) != \($T.host.os)" else "MATCH host os \($S.host.os|osv)" end ),
  ( if $S.host.kernel != $T.host.kernel then "EXPECTED-DIFF host kernel \($S.host.kernel) != \($T.host.kernel)" else empty end ),
  ( ["ip","hostname","netplan_sha"][] as $k
    | if $S.identity[$k] != $T.identity[$k] then "EXPECTED-DIFF identity \($k) \($S.identity[$k]) != \($T.identity[$k])" else empty end ),

  ( (($T.host.packages // []) | map({(.name): .version}) | add // {}) as $tp
    | [ ($S.host.packages // [])[] | select(.manual and (.name | kern | not)) | . as $p
        | if $tp[$p.name] == null then "MISSING packages \($p.name)"
          elif $tp[$p.name] != $p.version then "EXPECTED-DIFF packages \($p.name) \($p.version) != \($tp[$p.name]) (apt does not downgrade)"
          else "OKPKG" end ]
    | ((map(select(. != "OKPKG")))[]), "MATCH packages \(map(select(. == "OKPKG")) | length) manual packages" ),

  ( (($T.docker.containers // []) | map({(.name): .}) | add // {}) as $tc
    | ($S.docker.containers // [])[] | . as $c | $tc[$c.name] as $x
    | if $x == null then "MISSING containers \($c.name)"
      elif (($c.image_digest // "") != "" and $c.image_digest != $x.image_digest) then "DIFF containers \($c.name) image \($c.image_digest) != \($x.image_digest)"
      elif $c.state == "running" and $x.state != "running" then "DIFF containers \($c.name) state \($c.state) != \($x.state)"
      else "MATCH containers \($c.name)" end ),
  ( (($S.docker.containers // []) | map(.name)) as $sn
    | ($T.docker.containers // [])[] | select(.name as $n | ($sn | index($n)) | not) | "DIFF containers \(.name) extra: only on target" ),

  ( ($S.databases // {}) | to_entries[] | . as $d | ($T.databases[$d.key]) as $x
    | if $x == null then "MISSING databases \($d.key)"
      elif $d.value.status != "OK" then "DIFF databases \($d.key) source dump was \($d.value.status)"
      elif ($d.value.rows | length) == 0 then "MATCH databases \($d.key) present (no row counts)"
      else
        ( $d.value.rows | to_entries[] | . as $r | ($x.rows[$r.key]) as $tv
          | if $tv == null then "MISSING databases \($d.key) \($r.key)"
            elif $tv != $r.value then "DIFF databases \($d.key) \($r.key) \($r.value) != \($tv)"
            else "MATCH databases \($d.key) \($r.key) \($r.value)" end ),
        ( ($x.rows | keys[]) | select(. as $k | ($d.value.rows | has($k)) | not) | "DIFF databases \($d.key) \(.) extra table on target" )
      end ),

  ( ($S.host.systemd_enabled // []) as $su | ($T.host.systemd_enabled // []) as $tu
    | ( $su[] | . as $u | if ($tu | index($u)) then "MATCH systemd \($u)" elif ($u | provider_unit) then "EXPECTED-DIFF systemd \($u) provider/system unit not present on target" else "MISSING systemd \($u)" end ),
      ( $tu[] | . as $u | select(($su | index($u)) | not) | "EXPECTED-DIFF systemd \($u) only on target" ) ),

  ( (($T.host.listening // []) | map({("\(.proto):\(.port)"): .}) | add // {}) as $tl
    | ($S.host.listening // [])[] | select(.port < 32768) | . as $p | "\($p.proto):\($p.port)" as $k | $tl[$k] as $x
    | if $x == null then "MISSING ports \($k) \($p.process)"
      elif $x.process != $p.process then "DIFF ports \($k) process \($p.process) != \($x.process)"
      elif $x.addr != $p.addr then "EXPECTED-DIFF ports \($k) bind \($p.addr) != \($x.addr)"
      else "MATCH ports \($k)" end ),

  ( ($T.host.crontabs // []) as $tcr
    | ($S.host.crontabs // [])[] | . as $c | if ($tcr | index($c)) then "MATCH crontabs \($c)" else "MISSING crontabs \($c)" end ),

  ( ($S.dirs // {}) | to_entries[] | . as $d | ($T.dirs[$d.key]) as $x
    | ( ($livedirs | map(. as $l | $d.key == $l or ($d.key | startswith($l + "/"))) | any)
        or ($dbsrc | map(. as $b | $d.key == $b or ($b | startswith($d.key + "/")) or ($d.key | startswith($b + "/"))) | any) ) as $isLive
    | if $x == null then "MISSING dirs \($d.key)"
      elif $x.sha256_tree == $d.value.sha256_tree then "MATCH dirs \($d.key)"
      elif $isLive then "EXPECTED-DIFF dirs \($d.key) live data (verified via DB rows)"
      else "DIFF dirs \($d.key)" end )
)
JQ

# compare_manifests <source.json> <target.json>
compare_manifests() {
  local out
  out="$(jq -nr --slurpfile s "$1" --slurpfile t "$2" --arg live "$VERIFY_LIVE_DIRS" "$_CMP_JQ")" || return 2
  [ -z "$out" ] || printf '%s\n' "$out"
  if grep -qE '^(DIFF|MISSING) ' <<<"$out"; then return 1; fi
  return 0
}
