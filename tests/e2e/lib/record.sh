#!/usr/bin/env bash
# Optional screen recording via gpu-screen-recorder as a user systemd unit
# (SIGTERM on unit stop finalizes the file cleanly).

REC_UNIT="tollgate-harness-rec"
REC_FILE=""

record_start() {
  local dir fps file
  dir="$(cfg .record.dir | sed "s|^~|$HOME|")"
  fps="$(cfg .record.fps)"
  mkdir -p "$dir"
  file="${dir}/$(cfg .record.prefix)-$(date +%Y%m%d-%H%M%S).mkv"
  stop_unit "$REC_UNIT"
  systemd-run --user --unit="$REC_UNIT" --collect \
    /usr/bin/gpu-screen-recorder -w screen -f "$fps" -o "$file" >/dev/null || die "recorder failed to start"
  sleep 2
  systemd_unit_active "$REC_UNIT" || die "recorder unit not active"
  REC_FILE="$file"
  log "recording -> $file"
}

record_stop() {
  if systemd_unit_active "$REC_UNIT"; then
    systemctl --user kill --signal=SIGINT "$REC_UNIT" 2>/dev/null || true
    for _ in $(seq 1 10); do
      systemd_unit_active "$REC_UNIT" || break
      sleep 1
    done
    stop_unit "$REC_UNIT"
    log "recording stopped${REC_FILE:+ ($REC_FILE)}"
  fi
}

record_file() { echo "$REC_FILE"; }
