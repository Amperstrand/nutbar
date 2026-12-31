#!/usr/bin/env bash
# Shared helpers. Sourced by run.sh and lib/*.sh, never executed directly.
# Reads ./config.json once; exposes cfg() for nested lookups.

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$HARNESS_DIR/config.json}"

log()  { printf '[%s] %s\n' "$(date +%T)" "$*"; }
die()  { log "FATAL: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

cfg() {
  jq -r "$1" "$CONFIG_FILE"
}

cfg_has() {
  cfg "$@" >/dev/null 2>&1
}

systemd_unit_active() {
  systemctl --user is-active --quiet "$1" 2>/dev/null
}

stop_unit() {
  systemd_unit_active "$1" && systemctl --user stop "$1" 2>/dev/null
  systemctl --user reset-failed "$1" 2>/dev/null || true
}
