#!/usr/bin/env bash
# Reinstall the manually-installed packages recorded in a manifest. Source after common.sh.
APT_GET="${APT_GET:-apt-get}"
export DEBIAN_FRONTEND=noninteractive
_APT_OPTS=(-o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)
# kernel / boot / provider-specific packages are never reinstalled from the source host
_PKG_SKIP='^(linux-|grub|cloud-init|ubuntu-(server|minimal|standard)|shim|lxd|snapd|open-vm-tools|qemu-guest-agent|initramfs|amd64-microcode|intel-microcode|irqbalance|multipath)'

# install_packages <manifest.json>: pinned install first; per-package fallback to the latest available version.
install_packages() {
  local m="$1" line name ver failed=0
  local pinned=() names=()
  while IFS=$'\t' read -r name ver; do
    [[ "$name" =~ $_PKG_SKIP ]] && continue
    pinned+=("$name=$ver"); names+=("$name")
  done < <(jq -r '.host.packages[]? | select(.manual) | [.name,.version] | @tsv' "$m")
  [ "${#pinned[@]}" -gt 0 ] || { log_info "no manual packages to install"; return 0; }
  log_info "installing ${#pinned[@]} manual packages"
  if "$APT_GET" "${_APT_OPTS[@]}" install -y --no-install-recommends "${pinned[@]}"; then return 0; fi
  local i
  for i in "${!pinned[@]}"; do
    if ! "$APT_GET" "${_APT_OPTS[@]}" install -y --no-install-recommends "${pinned[$i]}"; then
      log_warn "version unavailable for ${names[$i]}; installing the latest available"
      "$APT_GET" "${_APT_OPTS[@]}" install -y --no-install-recommends "${names[$i]}" || { log_warn "cannot install ${names[$i]}"; failed=$((failed+1)); }
    fi
  done
  [ "$failed" -eq 0 ]
}
