#!/usr/bin/env bash
# Build layer: compile from source when pinning to a ref.
#   build_installer <ref> - local Go build (reproducible flags per REPRODUCE.txt)
#   build_wrt <ref>       - remote OpenWrt-SDK build on cfg build.wrtHost
#                           via cfg build.wrtCommand ({repo} {ref} placeholders)

_config_set() {
  local tmp
  tmp="$(mktemp)"
  jq --argjson k "\"$1\"" --arg v "$2" 'setpath($k | split("."); $v)' "$CONFIG_FILE" > "$tmp"
  mv "$tmp" "$CONFIG_FILE"
}

build_installer() {
  local ref="$1" sha dir out
  need git
  dir="$HARNESS_DIR/build/installer-src"
  mkdir -p "$dir"
  if [ ! -d "$dir/.git" ]; then
    git clone -q "$(cfg .build.installerRepo)" "$dir" || die "clone failed"
  fi
  git -C "$dir" fetch -q --all --tags || true
  local sha
  sha="$(git -C "$dir" rev-parse --verify "${ref}^{commit}" 2>/dev/null)" || die "cannot resolve ref ${ref}"
  git -C "$dir" checkout -q --detach "$sha" || die "cannot checkout ${ref} (${sha})"
  sha="$(git -C "$dir" rev-parse --short HEAD)"
  out="$HARNESS_DIR/bin/tollgate-installer-local-${ref}"
  local GO=go
  command -v go >/dev/null 2>&1 || GO="mise x -C ${HARNESS_DIR} -- go"
  (cd "$dir" && CGO_ENABLED=0 $GO build -trimpath -buildvcs=false \
     -ldflags "-s -w -X main.version=${ref} -X main.commit=${sha}" \
     -o "$out" .) || die "go build failed (try: mise install go@latest)"
  _config_set build.installerBinary "$out"
  log "installer built: $out (${sha})"
}

build_wrt() {
  local ref="$1" host cmd
  host="$(cfg .build.wrtHost)"
  cmd="$(cfg .build.wrtCommand)"
  [ -n "$host" ] && [ -n "$cmd" ] \
    || die "build.wrtHost and build.wrtCommand must be set (remote SDK build, e.g. on ai-legion)"
  cmd="${cmd//\{repo\}/$(cfg .build.installerRepo | sed 's|tollgate-installer$|tollgate-wrt|')}"
  cmd="${cmd//\{ref\}/$ref}"
  log "remote build on ${host}: ${cmd}"
  ssh "$host" "$cmd" || die "remote build failed"
  local artifact
  artifact="$(ssh "$host" 'ls -t ~/tollgate-wrt*.apk ~/tollgate-wrt*.ipk 2>/dev/null | head -1')"
  [ -n "$artifact" ] || die "no artifact found on ${host}"
  scp -q "$host:$artifact" "$HARNESS_DIR/bin/" || die "artifact copy failed"
  _config_set build.wrtArtifact "$HARNESS_DIR/bin/$(basename "$artifact")"
  log "wrt artifact: $(basename "$artifact")"
}
