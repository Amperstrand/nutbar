#!/usr/bin/env bash
# Link layer: find a wired NIC (USB dongle under any name, or the built-in
# port once a cable gives it carrier), bind the static router-facing profile
# to it, and verify the router answers.

link_detect_nic() {
  ip -br link | awk '$1 ~ /^en[px]/ && $2 != "DOWN" {print $1; exit}'
}

link_wait_nic() {
  local nic
  for _ in $(seq 1 30); do
    nic="$(link_detect_nic)"
    [ -n "$nic" ] && { echo "$nic"; return 0; }
    sleep 2
  done
  return 1
}

link_up() {
  local nic="$1" ip="$2" prefix="$3" profile="openwrt-failsafe"
  if nmcli con show "$profile" >/dev/null 2>&1; then
    nmcli con modify "$profile" connection.interface-name "$nic"
  else
    nmcli con add type ethernet ifname "$nic" con-name "$profile" \
      ipv4.method manual \
      ipv4.addresses "${ip}/${prefix}" \
      ipv4.never-default yes ipv6.method disabled >/dev/null
  fi
  nmcli con down openwrt-dhcp >/dev/null 2>&1 || true
  nmcli con up "$profile" >/dev/null 2>&1 || die "could not bring up $profile on $nic"
  sleep 2
  ip -br addr show "$nic" | grep -q "${ip}/" || die "$nic did not get ${ip}/${prefix}"
  log "link up: $nic -> ${ip}/${prefix}"
}

link_router_reachable() {
  local router_ip="$1"
  timeout 3 bash -c "echo > /dev/tcp/${router_ip}/22" 2>/dev/null \
    || ping -c1 -W2 "$router_ip" >/dev/null 2>&1
}

link_preflight() {
  local router_ip nic
  router_ip="$(cfg .router.ip)"
  nic="$(link_wait_nic)" || die "no wired NIC with carrier found (plug the cable / dongle)"
  link_up "$nic" "$(cfg .router.laptopStaticIp)" "$(cfg .router.lanSubnet)"
  link_router_reachable "$router_ip" || die "router at $router_ip not answering ping"
  log "router reachable at $router_ip"
}
