#!/usr/bin/env bash
# sustained.sh — ops#726: hold cashud on a TollGate AP for a while with a probe
# through the paid tunnel, then report renewals and downtime.
#
#   ./sustained.sh --duration 3600 [--out DIR] [--min-renewals 13]
#                  [--probe-url http://example.com/] [--source-ip IP]
#                  [--cashud http://127.0.0.1:3939] [--skip-harness-first]
#                  [--watchdog-at SECONDS] [--ap-down CMD] [--ap-up CMD] [--watchdog-hold 30]
#                  [--ethernet --gateway IP]
#
# --ethernet: the client is wired to the router (PRTA's local QEMU venue: the
#   Debian client VM sits on the OpenWrt VM's LAN by virtio-net). cashud's
#   first-connect autopay and its fallback need an active "TollGate*" SSID, so
#   there is nothing to join or restore; instead the first payment is made
#   explicitly (/tollgate/pay with the gateway) and the run measures what is
#   SSID-independent: the renewal loop, the tunnel, the gaps. --watchdog-* are
#   Wi-Fi-only (no rejoin without an SSID).
#
# Phases
#   0  run.sh e2e once (the moved rig harness: join → autopay → internet → restore)
#      — proves the loop before anything is measured. --skip-harness-first skips it.
#   1  join the TollGate AP again and STAY joined (the same two cashud calls
#      cli/e2e-payment.sh makes in phases 1–2, without its trap-restore)
#   2  hold for --duration: probe/probe.py at 1 Hz through the tunnel, one
#      cashud /status sample per second into status.jsonl
#   3  optional fallback watchdog at --watchdog-at: run --ap-down, wait for
#      cashud to report off the AP, hold, run --ap-up, wait for the rejoin
#   4  probe/report.py → report.json + report.md; restore the previous WiFi
#
# A FAIL verdict is the finding. Do not iterate on a run that shows downtime;
# fetch the report directory and file it (ops#726).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CASHUD="${CASHUD:-http://127.0.0.1:3939}"
DURATION=3600; OUT=""; MIN_RENEWALS=13; URL="http://example.com/"; SRC=""
WATCH_AT=0; AP_DOWN=""; AP_UP=""; HOLD=30; HARNESS_FIRST=1; MODE=wifi; GW=""

while [ $# -gt 0 ]; do
  case "$1" in
    --duration) DURATION="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --min-renewals) MIN_RENEWALS="$2"; shift 2 ;;
    --probe-url) URL="$2"; shift 2 ;;
    --source-ip) SRC="$2"; shift 2 ;;
    --cashud) CASHUD="$2"; shift 2 ;;
    --watchdog-at) WATCH_AT="$2"; shift 2 ;;
    --ap-down) AP_DOWN="$2"; shift 2 ;;
    --ap-up) AP_UP="$2"; shift 2 ;;
    --watchdog-hold) HOLD="$2"; shift 2 ;;
    --skip-harness-first) HARNESS_FIRST=0; shift ;;
    --ethernet) MODE=ethernet; HARNESS_FIRST=0; shift ;;
    --gateway) GW="$2"; shift 2 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$OUT" ] || OUT="$PWD/sustained-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
LOG="$OUT/sustained.log"; EVENTS="$OUT/events.jsonl"; STATUS="$OUT/status.jsonl"; PROBES="$OUT/probes.jsonl"

log() { printf '[%s] %s\n' "$(date -u +%T)" "$*" | tee -a "$LOG"; }
die() { log "FATAL: $*"; exit 1; }
now() { date -u +%s.%N; }
event() { printf '{"event":"%s","t_epoch":%s%s}\n' "$1" "$(now)" "${2:+,$2}" | tee -a "$EVENTS"; }
cashud() { curl -s --max-time 8 "$CASHUD/$1" ${2:+-X POST -H 'Content-Type: application/json' -d "$2"}; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

on_ap()      { cashud status | jq -r '.wifi.on_tollgate_ap // empty' 2>/dev/null; }
active_ssid(){ cashud wifi   | jq -r '.active_ssid // empty' 2>/dev/null; }

wait_for() {  # wait_for <seconds> <description> <command...>; returns 0 when it prints "true"
  local deadline=$(( $(date +%s) + $1 )) desc="$2"; shift 2
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$("$@")" = "true" ] && { log "  ok: $desc"; return 0; }
    sleep 2
  done
  log "  TIMEOUT: $desc"; return 1
}

join_and_stay() {   # cli/e2e-payment.sh phases 1–2, no trap-restore
  local tg sess
  tg="$(cashud wifi | jq -r '.tollgates[0].ssid // empty' 2>/dev/null)"
  [ -n "$tg" ] || die "no TollGate AP visible to cashud"
  log "join: $tg"
  cashud wifi/connect "{\"profile\":{\"ssid\":\"${tg}\"}}" >/dev/null
  wait_for 90 "joined $tg" ap_is_joined || return 1
  for _ in $(seq 1 30); do
    sess="$(cashud tollgate/session 2>/dev/null)"
    if [ -n "$sess" ] && jq -e '.. | numbers | select(. > 0)' <<<"$sess" >/dev/null 2>&1; then
      log "session: $(jq -c '{session_id,allotment,used,metric}' <<<"$sess" 2>/dev/null || echo "$sess")"; return 0
    fi
    sleep 3
  done
  die "no paid session after 90 s on $tg"
}
ap_is_joined() { [ -n "${TG_SSID:-}" ] && [ "$(active_ssid)" = "$TG_SSID" ] && echo true || echo false; }
fell_back()   { [ "$(on_ap)" = "false" ] && echo true || echo false; }
rejoined()    { [ "$(on_ap)" = "true" ] && [ "$(active_ssid)" = "$TG_SSID" ] && echo true || echo false; }

status_sampler() {
  while :; do
    local gw_ip up
    gw_ip="${GW:-$(cashud status | jq -r '.wifi.gateway_ip // empty' 2>/dev/null)}"
    up=false
    if [ -n "$gw_ip" ] && [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://${gw_ip}:2121/" 2>/dev/null)" = "200" ]; then up=true; fi
    cashud status | jq -c --argjson t "$(now)" --argjson up "$up" '{t_epoch:$t, renewals, autopay_halted, quarantined_payments,
      blind_payments, payment_phase, balance_sats, pending_sats, gateway_up:$up, wifi:{on_tollgate_ap,active_ssid,fallback}}' 2>/dev/null >> "$STATUS"
    sleep 1
  done
}

pay_first_session() {   # --ethernet: explicit gateway wins (main.rs tollgate_pay), no SSID gate
  [ -n "$GW" ] || die "--ethernet needs --gateway <router ip>"
  local resp sess
  resp="$(cashud tollgate/pay "{\"gateway\":\"${GW}\"}")"
  jq -e '.ok == true or has("session")' <<<"${resp:-{}}" >/dev/null 2>&1 \
    || die "first payment refused by cashud: ${resp:-<empty>}"
  for _ in $(seq 1 30); do
    sess="$(cashud tollgate/session 2>/dev/null)"
    if [ -n "$sess" ] && jq -e '.. | numbers | select(. > 0)' <<<"$sess" >/dev/null 2>&1; then
      log "session: $(jq -c '{session_id,allotment,used,metric}' <<<"$sess" 2>/dev/null || echo "$sess")"; return 0
    fi
    sleep 3
  done
  die "paid but no session visible after 90 s"
}

restore_wifi() {   # cli/e2e-payment.sh e2e_restore
  if [ "$MODE" = ethernet ]; then log "restore: nothing to restore on a wired client"; return 0; fi
  log "restore: wifi fallback"
  cashud wifi/fallback '{}' >/dev/null 2>&1 || true
  wait_for 40 "previous wifi back (active_ssid != TollGate)" back_on_fallback
}
back_on_fallback() { [ "$(active_ssid)" != "${TG_SSID:-x}" ] && echo true || echo false; }

cleanup() {
  local rc=$?
  trap - EXIT
  [ -n "${PROBE_PID:-}" ] && kill -TERM "$PROBE_PID" 2>/dev/null
  [ -n "${SAMPLER_PID:-}" ] && kill -TERM "$SAMPLER_PID" 2>/dev/null
  wait 2>/dev/null
  # The rig's lesson: whatever happened, put the client back on its own WiFi
  # (a laptop left on an unpaid TollGate AP loses its operator too).
  if [ "${JOINED:-0}" -eq 1 ]; then JOINED=0; restore_wifi || true; fi
  exit "$rc"
}
trap cleanup EXIT

need curl; need jq; need python3
cashud status >/dev/null 2>&1 || die "cashud not reachable at $CASHUD"
python3 "$HERE/probe/report.py" --help >/dev/null || die "probe/report.py not runnable"

log "=== sustained run: mode=$MODE duration=${DURATION}s out=$OUT cashud=$CASHUD ==="
TG_SSID="$(cashud wifi | jq -r '.tollgates[0].ssid // empty' 2>/dev/null)"

if [ "$HARNESS_FIRST" -eq 1 ]; then
  log "phase 0: run.sh e2e (the moved harness, once)"
  (cd "$HERE" && ./run.sh e2e) >> "$LOG" 2>&1 || die "run.sh e2e failed - see $LOG (the loop is not proven; nothing measured)"
fi

if [ "$MODE" = ethernet ]; then
  log "phase 0 skipped: run.sh e2e joins by WiFi (nmcli); this client is wired"
  log "phase 1: first payment to the gateway $GW, then stay"
  pay_first_session || die "no session"
else
  log "phase 1: join and stay"
  join_and_stay || die "could not join"
fi
JOINED=1

log "phase 2: hold ${DURATION}s with probe + status sampler"
: > "$STATUS"; : > "$EVENTS"
event run_start "\"duration\":$DURATION,\"tg_ssid\":\"$TG_SSID\""
status_sampler & SAMPLER_PID=$!
python3 "$HERE/probe/probe.py" --out "$PROBES" --url "$URL" --interval 1 ${SRC:+--source-ip "$SRC"} >> "$LOG" 2>&1 & PROBE_PID=$!
START=$(date +%s); WATCHED=0
while :; do
  ELAPSED=$(( $(date +%s) - START ))
  kill -0 "$PROBE_PID" 2>/dev/null || die "probe died at ${ELAPSED}s - see $LOG"
  if [ "$WATCH_AT" -gt 0 ] && [ "$MODE" = ethernet ]; then die "--watchdog-* need a Wi-Fi venue: cashud's first-connect autopay is SSID-gated, a wired client cannot rejoin"; fi
  if [ "$WATCH_AT" -gt 0 ] && [ "$WATCHED" -eq 0 ] && [ "$ELAPSED" -ge "$WATCH_AT" ]; then
    WATCHED=1
    [ -n "$AP_DOWN" ] && [ -n "$AP_UP" ] || die "--watchdog-at needs --ap-down and --ap-up"
    log "phase 3: watchdog at ${ELAPSED}s"
    event ap_down; eval "$AP_DOWN" >> "$LOG" 2>&1 || log "  ap-down command rc=$?"
    wait_for 180 "fallback (off the AP)" fell_back && event fallback_observed
    sleep "$HOLD"
    event ap_up; eval "$AP_UP" >> "$LOG" 2>&1 || log "  ap-up command rc=$?"
    wait_for 300 "rejoin ($TG_SSID, on the AP)" rejoined && event rejoin_observed
    log "phase 3 done; resuming hold"
    START=$(( START + ELAPSED )); log "  (hold clock restarts after the watchdog window)"
  fi
  [ "$ELAPSED" -ge "$DURATION" ] && break
  sleep 5
done
event run_end "\"elapsed\":$(( $(date +%s) - START ))"

log "phase 4: report"
kill -TERM "$PROBE_PID" 2>/dev/null; kill -TERM "$SAMPLER_PID" 2>/dev/null; wait "$PROBE_PID" 2>/dev/null; PROBE_PID=""; SAMPLER_PID=""
cashud status > "$OUT/cashud-status-final.json" 2>/dev/null || true
python3 "$HERE/probe/report.py" --probes "$PROBES" --status "$STATUS" --min-renewals "$MIN_RENEWALS" \
  --json "$OUT/report.json" --md "$OUT/report.md" | tee -a "$LOG"
RC=${PIPESTATUS[0]}
restore_wifi
log "evidence: $OUT (report.json, report.md, probes.jsonl, status.jsonl, events.jsonl, sustained.log)"
exit "$RC"
