#!/usr/bin/env bash
# Provision layer: make the router predictably ours, idempotently.
#   - ensure a dedicated harness SSH keypair exists on the laptop
#   - install harness key + user key into the router's authorized_keys
#   - ensure the root password matches config (skip in fresh mode only if
#     the deploy is expected to set it; we set it so both modes are uniform)
#   - capture the SSH host-key fingerprint for the installer trust flow

provision_ensure_key() {
  local key
  key="$HARNESS_DIR/$(cfg .credentials.harnessKey)"
  mkdir -p "$(dirname "$key")"
  [ -f "$key" ] || ssh-keygen -q -N "" -C tollgate-harness -f "$key"
  echo "$key"
}

provision_run() {
  local harness_key user_pub router_ip password
  router_ip="$(cfg .router.ip)"
  harness_key="$(provision_ensure_key)"
  user_key="$(cfg .credentials.userKey | sed "s|^~|$HOME|")"
  password="$(router_password)"
  user_pub="${user_key}.pub"

  local install_cmd=""
  install_cmd+="mkdir -p /etc/dropbear && touch /etc/dropbear/authorized_keys && chmod 700 /etc/dropbear;"
  if [ -f "$user_pub" ]; then
    install_cmd+="grep -qF '$(cat "$user_pub")' /etc/dropbear/authorized_keys || echo '$(cat "$user_pub")' >> /etc/dropbear/authorized_keys;"
  fi
  install_cmd+="grep -qF '$(cat "${harness_key}.pub")' /etc/dropbear/authorized_keys || echo '$(cat "${harness_key}.pub")' >> /etc/dropbear/authorized_keys;"
  install_cmd+="chmod 600 /etc/dropbear/authorized_keys;"
  if [ -n "$password" ]; then
    install_cmd+="printf '%s\\n%s\\n' '$password' '$password' | passwd root >/dev/null 2>&1;"
  fi
  install_cmd+="echo PROVISION-OK"
  ssh_router "$install_cmd" | tail -1 | grep -q PROVISION-OK || die "provisioning failed"

  ACCESS_MODE="key"
  ACCESS_KEY="$harness_key"
  log "provisioned: keys installed, password ensured"
}

provision_wifi_radios() {
  local ssid psk country ready
  ssid="$(cfg .wifi.setupSsid)"
  psk="$(cfg .wifi.setupPsk)"
  country="$(cfg .wifi.country)"
  [ -n "$ssid" ] && [ -n "$psk" ] || die "wifi.setupSsid/setupPsk not configured"

  ready="$(ssh_router "echo \$(iw dev 2>/dev/null | grep -c Interface) \$(uci -q get wireless.@wifi-device[0].country)")"
  if [ "$ready" = "2 ${country}" ]; then
    log "radios already up and configured (2 ifaces, country=$country) - skipping reload"
    return 0
  fi

  ssh_router "
uci -q set wireless.@wifi-device[0].disabled='0'
uci -q set wireless.@wifi-device[1].disabled='0'
uci -q set wireless.@wifi-device[0].country='$country'
uci -q set wireless.@wifi-device[1].country='$country'
uci -q set wireless.@wifi-iface[0].disabled='0'
uci -q set wireless.@wifi-iface[1].disabled='0'
uci -q set wireless.@wifi-iface[0].ssid='$ssid'
uci -q set wireless.@wifi-iface[1].ssid='$ssid'
uci -q set wireless.@wifi-iface[0].encryption='psk2'
uci -q set wireless.@wifi-iface[1].encryption='psk2'
uci -q set wireless.@wifi-iface[0].key='$psk'
uci -q set wireless.@wifi-iface[1].key='$psk'
uci -q commit wireless
wifi reload
i=0
while [ \$i -lt 20 ]; do
  n=\$(iw dev 2>/dev/null | grep -c Interface)
  [ \"\$n\" -ge 2 ] && break
  sleep 3
  i=\$((i+1))
done
sleep 5
iw dev 2>/dev/null | grep -c Interface
" | tail -1 | grep -q '^2$' || die "radios did not come up on BOTH phys (need 2 interfaces)"
  log "radios up (country=$country, both ifaces ready): SSID '${ssid}'"
}

provision_disable_ipv6() {
  local conf='
# TollGate is IPv4-only by design: nodogsplash cannot enforce the captive
# portal for IPv6 clients, so RA/DHCPv6 are disabled on the LAN and IPv6 is
# switched off kernel-side as belt and braces. Proper IPv6 portal support
# sits on the far-distant roadmap; until then guests are IPv4-only.
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1'
  if ssh_router "grep -q '99-tollgate' /etc/sysctl.d/99-tollgate-noipv6.conf 2>/dev/null || grep -q 'disable_ipv6' /etc/sysctl.d/99-tollgate-noipv6.conf 2>/dev/null" 2>/dev/null; then
    log "ipv6 already disabled on router (belt and braces)"
    return 0
  fi
  printf 'cat > /etc/sysctl.d/99-tollgate-noipv6.conf <<'"'"'EOF'"'"'\n%s\nEOF\nsysctl -w net.ipv6.conf.all.disable_ipv6=1\nsysctl -w net.ipv6.conf.default.disable_ipv6=1\necho v6-off\n' "$conf" > /tmp/opencode/v6off.sh
  ssh_router "sh -s" < /tmp/opencode/v6off.sh 2>/dev/null | grep -q v6-off || die "could not disable ipv6 on router"
  log "ipv6 disabled kernel-side (nodogsplash limitation; ipv4-only by design)"
}

provision_add_mint() {
  local url="$1"
  ssh_router "jq --arg u '$url' '.accepted_mints += ([.accepted_mints[0] // {} | .url = \$u]) | .accepted_mints |= unique_by(.url)' /etc/tollgate/config.json > /tmp/cfg.new && mv /tmp/cfg.new /etc/tollgate/config.json && echo MINT-ADDED" 2>/dev/null | grep -q MINT-ADDED || die "could not add mint $url"
  ssh_router '/etc/init.d/tollgate-wrt restart >/dev/null 2>&1; sleep 2; pgrep -f tollgate-wrt >/dev/null && echo OK' 2>/dev/null | grep -q OK || die "tollgate-wrt did not restart cleanly"
  log "mint added + tollgate-wrt restarted: $url"
}

provision_stage_country() {
  local country
  country="$(cfg .wifi.country)"
  ssh_router "uci -q set wireless.@wifi-device[0].country='${country}'; uci -q set wireless.@wifi-device[1].country='${country}'; uci -q commit wireless; echo staged" \
    | grep -q staged || die "could not stage country=${country}"
  log "country=${country} staged (applied when the wizard enables radios)"
}

provision_gate_upstream_visible() {
  local ssid
  ssid="$(cfg .wifi.ssid)"
  for _ in $(seq 1 20); do
    if ssh_router "for d in \$(iw dev 2>/dev/null | awk '/Interface/{print \$2}'); do iw dev \$d scan 2>/dev/null | grep -q 'SSID: $ssid' && exit 0; done; exit 1" 2>/dev/null; then
      log "upstream SSID '${ssid}' is scan-visible - good to go"
      return 0
    fi
    sleep 3
  done
  die "upstream SSID '${ssid}' not visible to the router's radios"
}

provision_fingerprint() {
  local router_ip
  router_ip="$(cfg .router.ip)"
  ssh-keyscan -T 5 -t ed25519 "$router_ip" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk '{print $2}'
}
