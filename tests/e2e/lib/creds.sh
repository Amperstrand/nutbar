#!/usr/bin/env bash
# Secrets policy: no default passwords. The root password is random, generated
# locally, persisted only in .env (0600, gitignored), and set on the router
# only AFTER key-based login is confirmed working. Key auth is primary.

ENV_FILE="$HARNESS_DIR/.env"

creds_ensure_env() {
  touch "$ENV_FILE"
  chmod 600 "$ENV_FILE"
}

creds_password() {
  grep -E '^TOLLGATE_ROOT_PASSWORD=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-
}

creds_gen_password() {
  openssl rand -base64 24 2>/dev/null | tr -d '/+=Il0O' | cut -c1-20
}

creds_persist_password() {
  local pw="$1"
  creds_ensure_env
  sed -i '/^TOLLGATE_ROOT_PASSWORD=/d' "$ENV_FILE"
  printf 'TOLLGATE_ROOT_PASSWORD=%s\n' "$pw" >> "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  log "random root password persisted to ${ENV_FILE#$HARNESS_DIR/} (0600)"
}

router_password() {
  if [ -n "${TOLLGATE_ROOT_PASSWORD:-}" ]; then echo "$TOLLGATE_ROOT_PASSWORD"; return; fi
  local pw
  pw="$(creds_password)"
  [ -n "$pw" ] && { echo "$pw"; return; }
  cfg .credentials.password
}

provision_secure_access() {
  local key
  key="$(provision_ensure_key)"

  if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
       -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
       -i "$key" "root@$(cfg .router.ip)" true 2>/dev/null; then
    log "key login already works (primary auth confirmed)"
  else
    [ -n "$ACCESS_MODE" ] || access_detect "$(cfg .router.ip)" || die "no access mode to install key"
    ssh_router "mkdir -p /etc/dropbear && touch /etc/dropbear/authorized_keys && chmod 700 /etc/dropbear
grep -qF '$(cat "${key}.pub")' /etc/dropbear/authorized_keys || echo '$(cat "${key}.pub")' >> /etc/dropbear/authorized_keys
chmod 600 /etc/dropbear/authorized_keys" 2>/dev/null || die "key install failed"
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -i "$key" "root@$(cfg .router.ip)" true 2>/dev/null \
      || die "key login does NOT work after install - refusing to touch the password"
    log "key installed into /etc/dropbear/authorized_keys and verified"
  fi

  ACCESS_MODE="key"
  ACCESS_KEY="$key"

  local pw
  pw="$(creds_password)"
  if [ -z "$pw" ] || [ "${ROTATE:-0}" = "1" ]; then
    pw="$(creds_gen_password)"
    ssh_router "printf '%s\n%s\n' '$pw' '$pw' | passwd root >/dev/null 2>&1" 2>/dev/null \
      || die "setting random password failed"
    creds_persist_password "$pw"
    export TOLLGATE_ROOT_PASSWORD="$pw"
    log "random root password set on router (20 chars, alphanumeric)"
  else
    export TOLLGATE_ROOT_PASSWORD="$pw"
    log "using persisted random password from .env"
  fi
}
