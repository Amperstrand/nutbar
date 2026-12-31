#!/usr/bin/env bash
# Autonomous TollGate demo - runs WITHOUT opencode/network-backing.
# Switching the laptop's wifi to the TollGate kills our own internet, so this
# script must be self-contained: no downloads, everything local, and a trap
# that always restores stargate (which also restores operator connectivity).
# All evidence lands in demo-logs/<timestamp>/ for post-hoc analysis.

demo_run() {
  local rec="${1:-0}"
  local ts dir LOG RESULT
  ts="$(date +%Y%m%d-%H%M%S)"
  dir="$HARNESS_DIR/demo-logs/$ts"
  mkdir -p "$dir"
  LOG="$dir/demo.log"
  RESULT="$dir/RESULT.json"

  dlog() { printf '[%s] %s\n' "$(date +%T)" "$*" | tee -a "$LOG"; }
  phase() { printf '{\n' > "$RESULT"; }
  jfield() { printf '  "%s": %s,\n' "$1" "$2" >> "$RESULT"; }

  dlog "DEMO start (record=$rec)"
  source "$HARNESS_DIR/lib/common.sh" 2>/dev/null || { dlog "FATAL: common.sh"; exit 1; }

  local tg bal0
  tg="$(curl -s --max-time 5 http://127.0.0.1:3939/wifi | jq -r '.tollgates[0].ssid // empty' 2>/dev/null)"
  bal0="$(curl -s --max-time 5 http://127.0.0.1:3939/status | jq -r '.balance_sats // 0' 2>/dev/null)"
  [ -n "$tg" ] || { dlog "FATAL: no TollGate AP visible"; exit 1; }
  dlog "target=$tg balance=${bal0} sats"

  if [ "$rec" = "1" ]; then
    "$HARNESS_DIR/run.sh" rec-stop >/dev/null 2>&1
    VID="$HOME/Videos/tollgate-demo-$ts.mkv"
    systemd-run --user --unit=tollgate-demo-rec --collect \
      /usr/bin/gpu-screen-recorder -w screen -f 30 -o "$VID" >/dev/null 2>&1 && dlog "recording -> $VID"
  fi

  demo_restore() {
    dlog "restore: wifi fallback to stargate"
    curl -s --max-time 8 -X POST -H 'Content-Type: application/json' \
      -d '{"profile":"stargate"}' http://127.0.0.1:3939/wifi/fallback >/dev/null 2>&1
    nmcli con up stargate >/dev/null 2>&1
    for _ in $(seq 1 20); do
      nmcli -t -f NAME connection show --active 2>/dev/null | grep -q '^stargate$' && { dlog "restore: back on stargate"; break; }
      sleep 3
    done
    if [ "$rec" = "1" ]; then "$HARNESS_DIR/run.sh" rec-stop >/dev/null 2>&1; fi
  }
  trap demo_restore EXIT

  phase
  jfield "target_ssid" "\"$tg\""
  jfield "balance_before" "$bal0"

  dlog "phase 1: connect via plugin engine"
  local t0=$SECONDS joined=0
  while [ $((SECONDS - t0)) -lt 90 ]; do
    curl -s --max-time 8 -X POST -H 'Content-Type: application/json' \
      -d "{\"ssid\":\"$tg\"}" http://127.0.0.1:3939/wifi/connect | tee -a "$LOG"
    sleep 5
    [ "$(curl -s --max-time 5 http://127.0.0.1:3939/wifi | jq -r '.active_ssid // empty' 2>/dev/null)" = "$tg" ] && { joined=1; break; }
    dlog "  reconnecting (NM may bounce)..."
  done
  jfield "joined_after_s" "$((SECONDS - t0))"
  [ "$joined" = "1" ] || { dlog "FAIL: never held $tg"; jfield "outcome" '"failed-join"'; printf '}\n' >> "$RESULT"; exit 1; }
  dlog "joined $tg"

  dlog "phase 2: hold AP + wait for session (autopay, manual fallback at 35s)"
  t0=$SECONDS
  local sess="" paid=0
  while [ $((SECONDS - t0)) -lt 120 ]; do
    [ "$(curl -s --max-time 5 http://127.0.0.1:3939/wifi | jq -r '.active_ssid // empty' 2>/dev/null)" = "$tg" ] || {
      curl -s --max-time 8 -X POST -H 'Content-Type: application/json' -d "{\"ssid\":\"$tg\"}" http://127.0.0.1:3939/wifi/connect >/dev/null 2>&1
    }
    sess="$(curl -s --max-time 8 http://127.0.0.1:3939/tollgate/session 2>/dev/null)"
    if printf '%s' "$sess" | jq -e '.. | numbers | select(. > 0)' >/dev/null 2>&1; then paid=1; break; fi
    if [ $((SECONDS - t0)) -ge 35 ] && [ "$paid" = "0" ]; then
      dlog "  autopay silent at +$((SECONDS - t0))s - manual pay"
      curl -s --max-time 30 -X POST -H 'Content-Type: application/json' \
        -d '{"gateway":"192.168.1.1"}' http://127.0.0.1:3939/tollgate/pay | head -c 200 | tee -a "$LOG"; echo
      sleep 4
      sess="$(curl -s --max-time 8 http://127.0.0.1:3939/tollgate/session 2>/dev/null)"
      printf '%s' "$sess" | jq -e '.. | numbers | select(. > 0)' >/dev/null 2>&1 && { paid=1; break; }
    fi
    sleep 5
  done
  printf '%s' "$sess" > "$dir/session.json"
  jfield "session_payload" "\"$(printf '%s' "$sess" | head -c 300 | tr -d '"')\""
  [ "$paid" = "1" ] || { dlog "FAIL: no paid session (see session.json + cashud logs)"; jfield "outcome" '"failed-payment"'; printf '}\n' >> "$RESULT"; exit 1; }
  dlog "session active: $(printf '%s' "$sess" | head -c 200)"

  dlog "phase 3: internet THROUGH the paid tunnel (retries)"
  local code=ERR i
  for i in $(seq 1 8); do
    code="$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' http://example.com 2>/dev/null)"
    [ "$code" = "200" ] && break
    dlog "  try $i: $code"
    sleep 4
  done
  jfield "internet_http" "\"$code\""
  if [ "$code" != "200" ]; then
    dlog "portal probe:"
    curl -s --max-time 10 -o "$dir/portal.html" -w 'portal: %{http_code} -> %{redirect_url}\n' http://192.168.1.1 2>/dev/null | tee -a "$LOG"
    jfield "outcome" '"failed-internet"'; printf '}\n' >> "$RESULT"; exit 1
  fi

  dlog "phase 4: portal visual (local browser, no internet needed)"
  timeout 30 chromium --headless=new --no-sandbox --disable-gpu \
    --screenshot="$dir/portal.png" --window-size=1280,900 \
    http://192.168.1.1 >/dev/null 2>&1 || dlog "  (screenshot failed - non-fatal)"

  local bal1
  bal1="$(curl -s --max-time 5 http://127.0.0.1:3939/status | jq -r '.balance_sats // 0' 2>/dev/null)"
  jfield "balance_after" "$bal1"
  jfield "spent_sats" "$(( bal0 - bal1 ))"
  jfield "outcome" '"PASS"'
  printf '  "ended": "%s"\n}\n' "$(date +%T)" >> "$RESULT"
  dlog "DEMO PASS: ${bal0} -> ${bal1} sats, internet through TollGate, evidence in $dir"

  demo_restore
  trap - EXIT
}
