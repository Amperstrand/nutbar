#!/usr/bin/env bash
# Post-deploy verification, executed on the router over the provisioned key.

verify_deployed() {
  local rc=0 out
  out="$(ssh_router '
pgrep -f tollgate-wrt >/dev/null && echo "tollgate-wrt: running" || echo "tollgate-wrt: NOT running"
for p in 80 2050 2121; do
  if netstat -tln 2>/dev/null | grep -q ":${p} "; then echo "port ${p}: open"; else echo "port ${p}: closed"; fi
done
echo "ssids: $(uci -q show wireless | grep ssid= | sed "s/.*ssid=.//" | sed "s/.$//" | tr "\n" " ")"
grep -o "lnurl[^\"]*" /etc/tollgate/identities.json 2>/dev/null | head -1
' 2>/dev/null)" || rc=1
  printf '%s\n' "$out" | sed 's/^/  /'
  grep -q "tollgate-wrt: running" <<<"$out" || rc=1
  grep -q "port 2121: open" <<<"$out" || rc=1
  [ "$rc" -eq 0 ] && log "verify: PASS" || log "verify: FAIL"
  return $rc
}
