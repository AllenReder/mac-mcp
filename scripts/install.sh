#!/bin/bash
# Build, install to ~/Applications/mac-mcp.app, and register the LaunchAgent.
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
Usage: scripts/install.sh

Build mac-mcp.app in a temporary staging directory, cleanly unregister any
existing LaunchAgent, install to ~/Applications/mac-mcp.app, and start the
background agent.

Environment variables:
  CONFIG, ARCH, VERSION, BUNDLE_ID, SIGN_IDENTITY  (forwarded to build-app.sh)
  DEST  install path (default: ~/Applications/mac-mcp.app)
EOF
  exit 0
fi

cd "$(dirname "$0")/.."

DEST="${DEST:-$HOME/Applications/mac-mcp.app}"
DOMAIN="gui/$(id -u)"
BIN="$DEST/Contents/MacOS/mac-mcp"

if [ -n "${BUNDLE_ID:-}" ]; then
  NEW_BUNDLE_ID="$BUNDLE_ID"
else
  NEW_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Resources/Info.plist)
fi
NEW_LABEL="${NEW_BUNDLE_ID}.agent"

OLD_LABEL="$NEW_LABEL"
if [ -f "$DEST/Contents/Info.plist" ]; then
  OLD_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$DEST/Contents/Info.plist" 2>/dev/null || true)
  [ -n "$OLD_BUNDLE_ID" ] && OLD_LABEL="${OLD_BUNDLE_ID}.agent"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
STAGED="$TMP_DIR/mac-mcp.app"

OUT="$STAGED" scripts/build-app.sh

# Unregister and wait for launchd to drop the previous job. SMAppService records
# the code signature requirement (cdhash for ad-hoc builds); re-registering before
# the old job unloads causes launchd to fail with EX_CONFIG (78).
unregister() {
  local label="$1"
  [ -x "$BIN" ] && "$BIN" uninstall >/dev/null 2>&1 || true
  launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  for _ in $(seq 1 20); do
    launchctl print "$DOMAIN/$label" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  echo "Warning: previous LaunchAgent job ($label) is still loaded" >&2
}

register() {
  "$BIN" install
  launchctl kickstart -k "$DOMAIN/$NEW_LABEL" 2>/dev/null || true
  for _ in $(seq 1 10); do
    launchctl print "$DOMAIN/$NEW_LABEL" 2>/dev/null | grep -q 'state = running' && return 0
    sleep 0.5
  done
  return 1
}

mkdir -p "$(dirname "$DEST")"
unregister "$OLD_LABEL"
rm -rf "$DEST"
cp -R "$STAGED" "$DEST"
# Remove staging copy before registration so only one bundle with this ID exists.
rm -rf "$STAGED"

if ! register; then
  echo "LaunchAgent did not start; retrying registration once" >&2
  unregister "$NEW_LABEL"
  register || echo "LaunchAgent still failed to start; run 'launchctl print $DOMAIN/$NEW_LABEL' to inspect last exit code" >&2
fi

"$BIN" status
echo
echo "MCP client command: $BIN"
