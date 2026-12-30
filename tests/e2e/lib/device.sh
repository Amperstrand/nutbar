#!/usr/bin/env bash
# Device layer: identify the router and decide whether the feed can serve it.

device_info() {
  ssh_router '
. /etc/openwrt_release 2>/dev/null
echo "model=$(cat /tmp/sysinfo/model 2>/dev/null)"
echo "board=$(cat /tmp/sysinfo/board_name 2>/dev/null)"
echo "desc=${DISTRIB_DESCRIPTION:-unknown}"
echo "arch=${DISTRIB_ARCH:-unknown}"
echo "release=${DISTRIB_RELEASE:-unknown}"
if command -v apk >/dev/null 2>&1; then echo "pkg=apk"; else echo "pkg=opkg"; fi
'
}

_device_field() { printf '%s\n' "$DEVICE_INFO" | sed -n "s/^$1=//p"; }

device_summarize() {
  DEVICE_INFO="$(device_info)" || die "could not read device info over SSH"
  log "device : $(_device_field model) [$(_device_field board)]"
  log "system : $(_device_field desc) pkg=$(_device_field pkg)"
  log "arch   : $(_device_field arch)"
}

feed_latest_assets() {
  local cache="$HARNESS_DIR/bin/feed-release.json" repo
  repo="$(cfg .feed.repo)"
  if [ ! -s "$cache" ] || [ -n "$(find "$cache" -mmin +60 2>/dev/null)" ]; then
    curl -fsL --max-time 20 "https://api.github.com/repos/${repo}/releases/latest" -o "$cache" \
      || die "cannot reach feed ${repo}"
  fi
  jq -r '.assets[].name // empty' "$cache"
}

feed_support_check() {
  local arch assets tag
  arch="$(_device_field arch)"
  [ "$arch" = "unknown" ] && die "cannot check support: arch unknown"
  assets="$(feed_latest_assets)"
  tag="$(jq -r '.tag_name // "?"' "$HARNESS_DIR/bin/feed-release.json")"
  log "feed   : $(cfg .feed.repo) @ ${tag}"
  if grep -q "tollgate-wrt.*_${arch}\.\(apk\|ipk\)" <<<"$assets"; then
    log "support: YES - feed ships tollgate-wrt for ${arch}"
    return 0
  fi
  log "support: NO - no tollgate-wrt package for ${arch} in latest feed release"
  log "available arches:"
  grep -oE '_[a-z0-9_]+\.(apk|ipk)' <<<"$assets" | sort -u | sed 's/^/  /'
  return 1
}
