#!/usr/bin/env bash
# Access layer: figure out HOW to reach the router's root shell and expose
# one ssh_router() wrapper every other layer uses.
#
# Probe order (each is a distinct real-world entry state):
#   key       - an authorized_keys we already hold (user key or harness key)
#   fresh     - brand-new OpenWrt: dropbear grants passwordless root SSH
#   password  - known root password, driven via OpenSSH's askpass protocol

ACCESS_MODE=""
ACCESS_KEY=""

_access_try_key() {
  local router_ip="$1" key
  for key in "$(cfg .credentials.harnessKey | sed "s|^$HOME|~|;s|^~|$HOME|")" \
             "$HOME/.ssh/id_ed25519" \
             "$HOME/.ssh/id_rsa"; do
    [ -f "$key" ] || continue
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
         -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
         -i "$key" "root@${router_ip}" true 2>/dev/null; then
      ACCESS_KEY="$key"
      return 0
    fi
  done
  return 1
}

_access_try_fresh() {
  local router_ip="$1"
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      -o PreferredAuthentications=none \
      "root@${router_ip}" true 2>/dev/null
}

_access_askpass_run() {
  local router_ip="$1" password="$2"; shift 2
  local askpass
  askpass="$(mktemp)"
  printf '#!/bin/sh\nprintf %%s "%s"\n' "$password" > "$askpass"
  chmod 700 "$askpass"
  SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
    setsid ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      -o PubkeyAuthentication=no -o PreferredAuthentications=password \
      "root@${router_ip}" "$@" 2>/dev/null
  local rc=$?
  rm -f "$askpass"
  return $rc
}

_access_try_password() {
  local router_ip="$1" password
  password="$(router_password)"
  [ -n "$password" ] || return 1
  _access_askpass_run "$router_ip" "$password" true
}

access_detect() {
  local router_ip="$1"
  ACCESS_MODE=""
  if _access_try_key "$router_ip"; then
    ACCESS_MODE="key"
  elif _access_try_fresh "$router_ip"; then
    ACCESS_MODE="fresh"
  elif _access_try_password "$router_ip"; then
    ACCESS_MODE="password"
  fi
  [ -n "$ACCESS_MODE" ] || return 1
  log "access mode: $ACCESS_MODE${ACCESS_KEY:+ ($ACCESS_KEY)}"
}

ssh_router() {
  local router_ip
  router_ip="$(cfg .router.ip)"
  [ -n "$ACCESS_MODE" ] || { access_detect "$router_ip" || die "no working access mode (key/fresh/password)"; }
  case "$ACCESS_MODE" in
    key)
      ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
          -i "$ACCESS_KEY" "root@${router_ip}" "$@"
      ;;
    fresh)
      ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
          -o PreferredAuthentications=none "root@${router_ip}" "$@"
      ;;
    password)
      _access_askpass_run "$router_ip" "$(router_password)" "$@"
      ;;
  esac
}
