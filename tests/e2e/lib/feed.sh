#!/usr/bin/env bash
# Feed layer: resolve which feed release to deploy, verify its signed
# manifest (SSHSIG, key pinned by fingerprint in config), expose the tag to
# the installer via TOLLGATE_FEED_RELEASE_TAG.

feed_cache_releases() {
  local cache="$HARNESS_DIR/bin/feed-releases.json"
  if [ ! -s "$cache" ] || [ -n "$(find "$cache" -mmin +15 2>/dev/null)" ]; then
    curl -fsL --max-time 20 "https://api.github.com/repos/$(cfg .feed.repo)/releases?per_page=30" \
      -o "$cache" || die "cannot list feed releases"
  fi
}

feed_resolve_tag() {
  local want channel
  want="$(cfg .feed.tag)"
  channel="$(cfg .feed.channel)"
  if [ -n "$want" ] && [ "$want" != "latest" ]; then
    echo "$want"
    return 0
  fi
  feed_cache_releases
  jq -r --arg chan "$channel" \
    '([.[] | select(.tag_name | contains($chan))][0].tag_name // empty)' \
    "$HARNESS_DIR/bin/feed-releases.json"
}

feed_verify() {
  local tag="$1" dir base signers out fp
  dir="$HARNESS_DIR/bin/feed-${tag}"
  mkdir -p "$dir"
  base="https://github.com/$(cfg .feed.repo)/releases/download/${tag}"
  curl -fsL --retry 2 "$base/SHA256SUMS" -o "$dir/SHA256SUMS" || die "no manifest for ${tag}"
  curl -fsL --retry 2 "$base/SHA256SUMS.sig" -o "$dir/SHA256SUMS.sig" || die "no manifest signature for ${tag}"
  signers="$dir/allowed_signers"
  printf '%s %s\n' "$(cfg .feed.signIdentity)" "$(cfg .feed.signKey)" > "$signers"
  chmod 600 "$signers"
  out="$(ssh-keygen -Y verify -f "$signers" \
    -I "$(cfg .feed.signIdentity)" -n "$(cfg .feed.signNamespace)" \
    -s "$dir/SHA256SUMS.sig" < "$dir/SHA256SUMS" 2>&1)" \
    || die "manifest signature verification FAILED for ${tag}: $out"
  fp="$(grep -oE 'SHA256:[A-Za-z0-9+/=]+' <<<"$out" | head -1)"
  [ "$fp" = "$(cfg .feed.signFingerprint)" ] || die "signer fingerprint mismatch: got ${fp:-none}"
  echo "$dir"
}

feed_prepare() {
  local tag dir
  tag="$(feed_resolve_tag)"
  [ -n "$tag" ] || die "no feed release matches channel '$(cfg .feed.channel)'"
  log "feed tag: ${tag}"
  dir="$(feed_verify "$tag")"
  log "manifest signature verified (pinned key $(cfg .feed.signFingerprint))"
  export TOLLGATE_FEED_RELEASE_TAG="$tag"
  export FEED_MANIFEST_DIR="$dir"
}
