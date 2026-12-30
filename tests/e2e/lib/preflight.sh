#!/usr/bin/env bash
# Preflight: fail fast, verbose. Small independent checks with reasons.
# Also stages the deploy artifact (download + signed-manifest verify + warm
# the installer cache) so the deploy itself never depends on live downloads.

preflight_package() {
  local arch="$1" manifest name expected base dir url actual t0 sz cachekey
  [ -n "$FEED_MANIFEST_DIR" ] || die "feed manifest not prepared (feed_prepare first)"
  [ -n "$TOLLGATE_FEED_RELEASE_TAG" ] || die "feed tag not resolved"
  manifest="$FEED_MANIFEST_DIR/SHA256SUMS"

  name="$(grep -E "tollgate-wrt.*_${arch}\.apk" "$manifest" | awk '{print $2}' | head -1)"
  [ -n "$name" ] || die "no tollgate-wrt apk for ${arch} in the signed manifest"
  expected="$(grep " ${name}\$" "$manifest" | awk '{print $1}')"

  base="https://github.com/$(cfg .feed.repo)/releases/download/${TOLLGATE_FEED_RELEASE_TAG}"
  url="${base}/${name}"
  dir="$HARNESS_DIR/bin/preflight"
  mkdir -p "$dir"

  if [ -f "$dir/$name" ] && [ "$(sha256sum "$dir/$name" | awk '{print $1}')" = "$expected" ]; then
    log "preflight: $name already downloaded and verified"
  else
    t0=$SECONDS
    curl -fL --retry 3 --max-time 600 -o "$dir/$name" "$url" \
      || die "preflight download failed for ${name}"
    actual="$(sha256sum "$dir/$name" | awk '{print $1}')"
    [ "$actual" = "$expected" ] || die "preflight checksum mismatch for ${name} (got ${actual})"
    sz=$(( $(stat -c%s "$dir/$name") / 1024 ))
    log "preflight: ${name} (${sz} KiB) downloaded + verified vs signed manifest in $(( SECONDS - t0 ))s"
  fi

  cachekey="$(printf '%s' "$url" | sha256sum | awk '{print $1}')"
  mkdir -p "$HOME/.tollgate-stage"
  cp -f "$dir/$name" "$HOME/.tollgate-stage/$cachekey"
  log "preflight: stage cache warmed (~/.tollgate-stage/${cachekey:0:16}...)"
}

PF_PASS=0; PF_FAIL=0; PF_WARN=0; PF_FAILED=()
pf_ok()   { PF_PASS=$((PF_PASS+1)); printf '  [PASS] %s\n' "$1"; }
pf_bad()  { PF_FAIL=$((PF_FAIL+1)); PF_FAILED+=("$1"); printf '  [FAIL] %s\n' "$1"; }
pf_warn() { PF_WARN=$((PF_WARN+1)); printf '  [WARN] %s\n' "$1"; }
pf_hdr()  { printf '\n== %s\n' "$1"; }

_router_toolbox() {
  ssh_router 'for t in curl wget nc nslookup; do command -v $t >/dev/null 2>&1 && printf "%s " $t; done; echo'
}

_router_http_code() {
  local url="$1"
  case " $ROUTETOOLS " in
    *" curl "*) ssh_router "curl -s -o /dev/null -w '%{http_code}' --max-time 8 '$url' 2>/dev/null" ;;
    *" wget "*) ssh_router "wget -T 8 -q -O /dev/null '$url' 2>/dev/null && echo 200 || echo ERR" ;;
    *) echo NOTOOL ;;
  esac
}

preflight_laptop() {
  pf_hdr "laptop"
  for dep in jq curl ssh systemctl node; do
    command -v "$dep" >/dev/null 2>&1 && pf_ok "dependency: $dep" || pf_bad "dependency missing: $dep"
  done
  node -e "require('playwright')" >/dev/null 2>&1 && pf_ok "playwright importable (node)" || pf_warn "playwright not importable - GUI mode will fail"
  command -v gpu-screen-recorder >/dev/null 2>&1 && pf_ok "gpu-screen-recorder (--record)" || pf_warn "no recorder - --record will fail"
  jq -e . "$CONFIG_FILE" >/dev/null 2>&1 && pf_ok "config.json parses" || pf_bad "config.json invalid"
  for f in .router.ip .wifi.ssid .wifi.psk .payout.lightningAddress; do
    [ -n "$(cfg "$f")" ] && pf_ok "config: $f set" || pf_bad "config: $f empty"
  done
  curl -s -o /dev/null --max-time 6 https://api.github.com && pf_ok "laptop internet" || pf_bad "laptop has no internet"
  local fm
  fm=$(df -m "$HOME/Videos" 2>/dev/null | awk 'NR==2{print $4}')
  [ "${fm:-0}" -gt 1024 ] && pf_ok "recording space ${fm} MiB" || pf_warn "low space ~/Videos (${fm:-?} MiB)"
  [ -n "$(creds_password)" ] && pf_ok "random password present in .env" || pf_warn "no .env password yet (will be generated at provision)"
}

preflight_router() {
  pf_hdr "router link + access"
  ip -br link | grep -qE 'en[px].*[0-9]+: .*UP' || ip -br link | grep -qE 'en[px].*UP' && true
  if ip -br link | grep -E 'en[px]' | grep -qv DOWN; then pf_ok "wired NIC with carrier"; else pf_bad "no wired NIC with carrier"; fi
  link_router_reachable "$(cfg .router.ip)" && pf_ok "router reachable (tcp/22 or icmp)" || pf_bad "router $(cfg .router.ip) unreachable"
  access_detect "$(cfg .router.ip)" 2>/dev/null && pf_ok "access mode: $ACCESS_MODE" || pf_bad "no access mode works"

  pf_hdr "router toolbox (never assume binaries)"
  ROUTETOOLS="$(_router_toolbox)"
  printf '  [info] tools: %s\n' "${ROUTETOOLS:-none}"
  case " ${ROUTETOOLS} " in
    *" wget "*|*" curl "*) pf_ok "http client on router" ;;
    *) pf_bad "NO http client on router (mint/internet checks impossible)" ;;
  esac

  pf_hdr "router system"
  DEVICE_INFO="$(device_info 2>/dev/null)" || pf_bad "cannot read device info over SSH"
  printf '  [info] device : %s [%s]\n' "$(_device_field model)" "$(_device_field board)"
  printf '  [info] system : %s pkg=%s\n' "$(_device_field desc)" "$(_device_field pkg)"
  printf '  [info] arch   : %s\n' "$(_device_field arch)"
  feed_support_check >/dev/null 2>&1 && pf_ok "feed supports $(_device_field arch)" || pf_bad "feed lacks package for $(_device_field arch)"
  local up
  up="$(ssh_router 'cut -d. -f1 /proc/uptime' 2>/dev/null)"
  [ "${up:-0}" -gt 120 ] && pf_ok "uptime ${up}s (settled)" || pf_warn "uptime ${up:-?}s - radio/scan races possible"

  pf_hdr "router internet (via available tool)"
  local c
  c="$(_router_http_code 'http://example.com')"
  [ "$c" = "200" ] && pf_ok "internet via example.com (200)" || pf_bad "router internet: $c"

  pf_hdr "router wireless + ipv4 posture"
  local ifaces country ra
  ifaces="$(ssh_router 'iw dev 2>/dev/null | grep -c Interface' 2>/dev/null)"
  [ "${ifaces:-0}" -ge 2 ] && pf_ok "wireless ifaces: $ifaces" || pf_warn "wireless ifaces: ${ifaces:-0} (radios down/settling)"
  country="$(ssh_router 'uci -q get wireless.@wifi-device[0].country' 2>/dev/null)"
  [ -n "$country" ] && pf_ok "country: $country (ch12/13 scannable)" || pf_warn "no country - ch12/13 upstreams invisible"
  ra="$(ssh_router "uci -q get dhcp.lan.ra; uci -q get dhcp.lan.dhcpv6; cat /proc/sys/net/ipv6/conf/all/disable_ipv6" 2>/dev/null | tr '\n' ' ')"
  case "$ra" in *"disabled disabled 1"*) pf_ok "ipv6 fully off (nodogsplash posture, belt and braces)" ;; *) pf_warn "ipv6 posture unexpected: ${ra:-unknown}" ;; esac
}

preflight_deployed() {
  pf_hdr "deployed tollgate"
  ssh_router 'pgrep -f tollgate-wrt >/dev/null' 2>/dev/null && pf_ok "tollgate-wrt running" || pf_warn "tollgate-wrt not running (undeployed?)"
  for p in 80 2050 2121; do
    ssh_router "netstat -tln 2>/dev/null | grep -q ':$p '" 2>/dev/null && pf_ok "port $p open" || pf_warn "port $p closed"
  done
  local ssids
  ssids="$(ssh_router 'uci -q show wireless | grep -c "ssid=.TollGate"' 2>/dev/null)"
  [ "${ssids:-0}" -ge 1 ] && pf_ok "TollGate captive SSID broadcasting" || pf_warn "no TollGate SSID (undeployed)"
}

preflight_payment() {
  pf_hdr "payment path (cashud + omarchy plugin)"
  local st bal mint
  st="$(curl -s --max-time 4 http://127.0.0.1:3939/status 2>/dev/null)"
  [ -n "$st" ] && pf_ok "cashud on :3939" || { pf_bad "cashud not responding"; return; }
  bal="$(jq -r .balance_sats <<<"$st" 2>/dev/null)"
  [ "${bal:-0}" -gt 0 ] 2>/dev/null && pf_ok "wallet balance: ${bal} sats" || pf_warn "wallet balance: ${bal:-0}"
  mint="$(jq -r .mint <<<"$st" 2>/dev/null)"
  [ -n "$mint" ] && [ "$mint" != "null" ] && pf_ok "default mint: $mint" || pf_warn "no default mint"
  curl -s --max-time 4 http://127.0.0.1:3939/wifi 2>/dev/null | jq -e '.enabled' >/dev/null 2>&1 && pf_ok "cashud wifi integration on (CASHUD_WIFI=1)" || pf_bad "cashud wifi integration off"
  jq -e '.. | objects | select(.id? == "user.cashu")' ~/.config/omarchy/shell.json >/dev/null 2>&1 && pf_ok "user.cashu plugin registered" || pf_warn "user.cashu not in shell.json"
  pgrep -x quickshell >/dev/null && pf_ok "quickshell running" || pf_warn "quickshell not running"
  curl -s --max-time 4 http://127.0.0.1:3939/wifi 2>/dev/null | jq -e '.tollgates[0]' >/dev/null 2>&1 && pf_ok "a TollGate AP is in wifi scan" || pf_warn "no TollGate AP in cashud scan"
  if [ -n "$mint" ] && [ "$mint" != "null" ]; then
    local n c
    n="$(ssh_router "jq -r '.accepted_mints[].url' /etc/tollgate/config.json 2>/dev/null | grep -cxF '$mint'" 2>/dev/null)"
    [ "${n:-0}" -ge 1 ] && pf_ok "router accepts wallet mint" || pf_bad "router does NOT accept wallet mint ($mint)"
    c="$(_router_http_code "$mint/v1/keys")"
    [ "$c" = "200" ] && pf_ok "router reaches mint /v1/keys (200)" || pf_bad "router cannot reach mint ($c)"
    curl -s --max-time 5 http://192.168.1.1:2121/ -o /tmp/opencode/ad-pf.json 2>/dev/null
    if [ -s /tmp/opencode/ad-pf.json ]; then
      if python3 "$HARNESS_DIR/tests/ad_validate.py" /tmp/opencode/ad-pf.json >/dev/null 2>&1; then
        pf_ok "gateway advertisement validates (cashud v1 parser replica)"
      else
        pf_bad "gateway advertisement would be REJECTED by cashud (run tests/ad_validate.py for detail)"
      fi
    fi
  fi
}

run_preflight() {
  log "PREFLIGHT - fail fast, be verbose"
  preflight_laptop
  preflight_router
  preflight_deployed
  preflight_payment
  printf '\n== preflight: %d pass / %d warn / %d fail\n' "$PF_PASS" "$PF_WARN" "$PF_FAIL"
  [ "$PF_FAIL" -eq 0 ] || { printf 'failing:\n'; printf '  - %s\n' "${PF_FAILED[@]}"; die "preflight FAILED - fix before e2e"; }
  log "preflight PASS"
}
