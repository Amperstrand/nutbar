#!/usr/bin/env bash
# Unattended deploy: same consumer artifact and same HTTP API the GUI wizard
# uses (documented as the project's "full router test" path), driven with curl.

deploy_local() {
  local artifact ip
  artifact="$(cfg .build.wrtArtifact)"
  [ -n "$artifact" ] && [ -f "$artifact" ] || die "build.wrtArtifact not set to a file"
  ip="$(cfg .router.ip)"
  scp -q -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -i "$ACCESS_KEY" "$artifact" "root@${ip}:/tmp/tollgate-pkg.bin" || die "artifact upload failed"
  ssh_router 'apk add --allow-untrusted /tmp/tollgate-pkg.bin >/dev/null 2>&1 || opkg install /tmp/tollgate-pkg.bin >/dev/null 2>&1; rm -f /tmp/tollgate-pkg.bin; echo INSTALL-DONE' \
    | tail -1 | grep -q INSTALL-DONE || die "artifact install failed on router"
  log "local artifact installed: $(basename "$artifact")"
}

deploy_unattended() {
  local port router_ip password job_id status
  port="$(cfg .deploy.port)"
  router_ip="$(cfg .router.ip)"
  password="$(router_password)"

  local body
  body="$(jq -n \
    --arg ip "$router_ip" --arg pw "$password" \
    --arg ssid "$(cfg .wifi.ssid)" --arg wifipass "$(cfg .wifi.psk)" \
    --arg lnurl "$(cfg .payout.lightningAddress)" \
    --argjson devsplit "$(cfg .deploy.devSplit)" \
    --argjson margin "$(cfg .deploy.margin)" \
    --arg mint "$(cfg .deploy.mint)" \
    '{ip:$ip, password:$pw, mode:"sta", ssid:$ssid, wifiPass:$wifipass,
      lnurl:$lnurl, devSplit:$devsplit, margin:$margin, mint:$mint}')"

  local resp
  resp="$(curl -s --max-time 30 -X POST "http://127.0.0.1:${port}/api/deploy" \
    -H 'Content-Type: application/json' -d "$body")"
  job_id="$(jq -r '.job_id // empty' <<<"$resp")"
  [ -n "$job_id" ] || die "deploy rejected: $resp"

  local t0=$(( $(date +%s) )) timeout_s last=""
  timeout_s=$(( $(cfg .deploy.timeoutMs) / 1000 ))
  while :; do
    resp="$(curl -s --max-time 10 "http://127.0.0.1:${port}/api/status/${job_id}")"
    status="$(jq -r '.status // "unknown"' <<<"$resp")"
    local steps
    steps="$(jq -r '.steps[]? | "\(.status)\t\(.desc)"' <<<"$resp")"
    if [ "$steps" != "$last" ]; then
      awk -F'\t' '{printf "  [%-6s] %s\n", $1, $2}' <<<"$steps"
      last="$steps"
    fi
    [ "$status" = "done" ] && { log "deploy COMPLETE"; return 0; }
    [ "$status" = "failed" ] && { log "deploy FAILED: $(jq -r '.error // "?"' <<<"$resp")"; return 1; }
    [ $(( $(date +%s) - t0 )) -gt "$timeout_s" ] && { log "deploy timed out"; return 1; }
    sleep 3
  done
}
