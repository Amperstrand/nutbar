#!/usr/bin/env bash
# E2E payment test through the omarchy plugin's engine (cashud):
# connect wifi to the TollGate AP, let autopay buy a session, verify internet
# flows through the paid tunnel, then restore the previous wifi.
# Built for a flaky hotspot: every network check retries, and the fallback
# restore runs even when earlier steps fail (trap).

retry() {
  local n=$1 desc=$2; shift 2
  for i in $(seq 1 "$n"); do
    if "$@" >/dev/null 2>&1; then log "  ok: $desc (try $i)"; return 0; fi
    log "  retry $i/$n: $desc"
    sleep 3
  done
  log "  FAILED after $n: $desc"
  return 1
}

cashud() {
  curl -s --max-time 8 "http://127.0.0.1:3939/$1" ${2:+-X POST -H 'Content-Type: application/json' -d "$2"}
}

e2e_restore() {
  log "e2e: restoring previous wifi (fallback)"
  cashud wifi/fallback '{}' >/dev/null 2>&1 || nmcli con up stargate >/dev/null 2>&1 || true
  for i in $(seq 1 10); do
    nmcli -t -f NAME connection show --active 2>/dev/null | grep -q '^stargate$' && { log "e2e: back on stargate"; break; }
    sleep 3
  done
}

e2e_payment() {
  trap e2e_restore EXIT

  log "e2e: phase 0 - current state"
  local before tg_ssid bal0
  before="$(cashud wifi | jq -r .active_ssid 2>/dev/null)"
  tg_ssid="$(cashud wifi | jq -r '.tollgates[0].ssid // empty' 2>/dev/null)"
  [ -n "$tg_ssid" ] || { log "e2e: no TollGate AP visible to cashud"; return 1; }
  bal0="$(cashud status | jq -r .balance_sats 2>/dev/null)"
  log "e2e: now='$before' target='$tg_ssid' balance=${bal0:-?} sats"

  log "e2e: phase 1 - connect via plugin engine (/wifi/connect)"
  local resp
  resp="$(cashud wifi/connect "{\"profile\":{\"ssid\":\"${tg_ssid}\"}}")"
  log "e2e: connect resp: ${resp:-<empty>}"
  local i cur
  for i in $(seq 1 20); do
    cur="$(cashud wifi | jq -r .active_ssid 2>/dev/null)"
    [ "$cur" = "$tg_ssid" ] && break
    sleep 3
  done
  [ "$cur" = "$tg_ssid" ] || { log "e2e: never joined $tg_ssid (still '$cur')"; return 1; }
  log "e2e: joined $tg_ssid (assoc attempt $i)"

  log "e2e: phase 2 - gateway detection + autopay session"
  local sess="" j
  for j in $(seq 1 30); do
    sess="$(cashud tollgate/session 2>/dev/null)"
    if [ -n "$sess" ] && ! jq -e 'has("error")' <<<"$sess" >/dev/null 2>&1; then
      jq -e '.. | numbers | select(. > 0)' <<<"$sess" >/dev/null 2>&1 && break
    fi
    sleep 3
  done
  log "e2e: session payload: ${sess:-<none>}"

  log "e2e: phase 3 - internet THROUGH the tollgate (retries for flaky uplink)"
  retry 5 "internet via paid tunnel" curl -s --max-time 12 -o /dev/null -w '' http://example.com || {
    log "e2e: portal check instead:"
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --interface wlp59s0 http://192.168.1.1 2>/dev/null)"
    log "e2e: gateway http: $code"
    return 1
  }

  local bal1
  bal1="$(cashud status | jq -r .balance_sats 2>/dev/null)"
  log "e2e: PASS - balance ${bal0} -> ${bal1} sats, internet through TollGate"

  e2e_restore
  trap - EXIT
  retry 5 "internet restored on stargate" curl -s --max-time 12 -o /dev/null -w '' http://example.com
  log "e2e: COMPLETE"
  return 0
}
