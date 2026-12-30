#!/usr/bin/env bash
# Installer lifecycle: keep the consumer binary in bin/ (sha256-pinned at
# download time by the release's own SHA256SUMS when present) and run it as
# a user systemd unit with the verified host-key trust, if we have one.

installer_ensure_binary() {
  local bin
  bin="$(cfg .build.installerBinary)"
  [ -n "$bin" ] && [ -x "$bin" ] || bin="$HARNESS_DIR/bin/tollgate-installer-linux-amd64"
  if [ ! -x "$bin" ]; then
    log "downloading installer binary..."
    mkdir -p "$HARNESS_DIR/bin"
    curl -fsSL --retry 3 -o "$bin" "$(cfg .installer.source)" || die "installer download failed"
    chmod +x "$bin"
    local sum_url sums
    sum_url="$(cfg .installer.source | sed 's|/[^/]*$|/SHA256SUMS|')"
    if sums="$(curl -fsL --max-time 20 "$sum_url")"; then
      local expected actual name
      name="$(basename "$bin")"
      expected="$(awk -v n="$name" '$2 ~ n {print $1}' <<<"$sums")"
      actual="$(sha256sum "$bin" | awk '{print $1}')"
      [ -n "$expected" ] && [ "$expected" = "$actual" ] || die "installer checksum mismatch (expected=${expected:-none} got=$actual)"
      log "installer checksum verified"
    fi
  fi
  echo "$bin"
}

installer_start() {
  local bin port flags trust
  bin="$(installer_ensure_binary)"
  port="$(cfg .deploy.port)"
  trust="$(cfg .credentials.trustFingerprint)"
  flags="$(cfg '.deploy.installerFlags | join(" ")')"
  [ -n "$trust" ] && flags="$flags -trust-host-key $trust"
  stop_unit tollgate-installer-demo
  systemd-run --user --unit=tollgate-installer-demo --collect \
    --setenv=TOLLGATE_STAGE_ALL=1 \
    ${TOLLGATE_FEED_RELEASE_TAG:+--setenv=TOLLGATE_FEED_RELEASE_TAG=${TOLLGATE_FEED_RELEASE_TAG}} \
    bash -c "exec >>$HARNESS_DIR/installer.log 2>&1; exec $bin -port $port $flags" >/dev/null \
    || die "could not start installer unit"
  for _ in $(seq 1 30); do
    curl -s -o /dev/null --max-time 1 "http://127.0.0.1:${port}" && break
    sleep 1
  done
  curl -s -o /dev/null --max-time 2 "http://127.0.0.1:${port}" || die "installer did not come up on :${port}"
  log "installer serving on http://localhost:${port}"
}
