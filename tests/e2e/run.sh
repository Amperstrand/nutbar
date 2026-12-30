#!/usr/bin/env bash
# tollgate-demo harness entrypoint.
#
#   ./run.sh detect              link + access mode + device + feed support
#   ./run.sh provision           detect + install keys + ensure password + pin host key
#   ./run.sh device              detect + support matrix detail
#   ./run.sh cli   [--record]    unattended deploy via the installer API + verify
#   ./run.sh gui   [--record]    attended wizard in a full-screen browser (on camera)
#   ./run.sh verify              post-deploy router-side checks
#   ./run.sh rec-stop            stop an optional recording started with --record
#
# Entry states supported: fresh reset (no password), authorized SSH key,
# or known root password (driven via OpenSSH askpass; no sshpass needed).
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/share/mise/shims:$HOME/.local/share/mise/installs/node/26.8.2/bin:/usr/local/bin:/usr/bin:$PATH"

source lib/common.sh
need jq; need curl; need ssh; need systemctl

source lib/link.sh
source lib/access.sh
source lib/provision.sh
source lib/device.sh
source lib/record.sh
source lib/installer.sh
source lib/verify.sh
source lib/feed.sh
source lib/build.sh
source lib/preflight.sh
source lib/creds.sh
source cli/unattended.sh

MODE="${1:-}"
ARG=""
RECORD=0
FRESH=0
for arg in "${@:2}"; do
  case "$arg" in
    --record) RECORD=1 ;;
    --fresh) FRESH=1 ;;
    *) ARG="$arg" ;;
  esac
done

pin_fingerprint() {
  local fp tmp
  fp="$(provision_fingerprint)"
  [ -n "$fp" ] || die "could not read router host-key fingerprint"
  tmp="$(mktemp)"
  jq --arg fp "$fp" '.credentials.trustFingerprint = $fp' "$CONFIG_FILE" > "$tmp"
  mv "$tmp" "$CONFIG_FILE"
  log "host-key fingerprint pinned: $fp"
}

preflight() {
  link_preflight
  access_detect "$(cfg .router.ip)" || die "no access mode works (tried key, fresh, password)"
  local pinned current
  pinned="$(cfg .credentials.trustFingerprint)"
  current="$(provision_fingerprint)"
  if [ -z "$pinned" ] || [ "$FRESH" -eq 1 ]; then
    pin_fingerprint
  elif [ "$pinned" != "$current" ]; then
    die "router host key changed (pinned ${pinned}, now ${current}) — re-flashed? rerun with --fresh"
  fi
}

case "$MODE" in
  detect)
    preflight
    device_summarize
    feed_support_check
    ;;
  provision)
    preflight
    provision_run
    device_summarize
    feed_support_check
    ;;
  cli)
    if [ "$RECORD" -eq 1 ]; then record_start; fi
    preflight
    provision_secure_access
    provision_wifi_radios
    provision_disable_ipv6
    if [ -n "$(cfg .build.wrtArtifact)" ]; then
      deploy_local
    else
      feed_prepare
      preflight_package "$(_device_field arch)"
      installer_start
      deploy_unattended
    fi
    verify_deployed
    provision_secure_access
    if [ "$RECORD" -eq 1 ]; then record_stop; fi
    ;;
  e2e)
    run_preflight
    source cli/e2e-payment.sh
    e2e_payment
    ;;
  demo)
    source cli/demo.sh
    demo_run "${RECORD}"
    ;;
  preflight)
    run_preflight
    ;;
  rotate-password)
    preflight
    ROTATE=1 provision_secure_access
    ;;
  mint)
    [ -n "$ARG" ] || die "usage: ./run.sh mint <mint-url>"
    preflight
    provision_add_mint "$ARG"
    ;;
  gui)
    if [ "$RECORD" -eq 1 ]; then record_start; fi
    preflight
    if [ "$FRESH" -eq 1 ]; then
      log "FRESH mode: harness provisioning skipped - wizard does radios/password (patched installer)"
      provision_stage_country
    else
      provision_run
      provision_wifi_radios
      provision_gate_upstream_visible
    fi
    provision_disable_ipv6
    device_summarize
    feed_support_check
    feed_prepare
    preflight_package "$(_device_field arch)"
    installer_start
    log "GUI drive starting (full-screen browser); recording keeps rolling - './run.sh rec-stop' when done"
    CONFIG="$CONFIG_FILE" node wizard_drive.mjs
    ;;
  feed)
    feed_prepare
    log "assets in verified manifest:"
    grep -oE 'tollgate-wrt[^ ]+' "$FEED_MANIFEST_DIR/SHA256SUMS" | sed 's/^/  /'
    ;;
  build-installer)
    [ -n "$ARG" ] || die "usage: ./run.sh build-installer <ref>"
    build_installer "$ARG"
    ;;
  build-wrt)
    [ -n "$ARG" ] || die "usage: ./run.sh build-wrt <ref>"
    build_wrt "$ARG"
    ;;
  verify)
    link_preflight
    access_detect "$(cfg .router.ip)" || die "no access mode works"
    verify_deployed
    ;;
  rec-stop)
    record_stop
    ;;
  *)
    sed -n '2,16p' "$0"
    exit 1
    ;;
esac
