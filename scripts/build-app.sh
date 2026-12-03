#!/bin/bash
# Build and package a signed mac-mcp.app bundle.
# Environment variables:
#   CONFIG        debug or release (default: release)
#   ARCH          empty for host arch; universal, arm64, or x86_64
#   VERSION       version written to Info.plist (leading "v" stripped)
#   BUNDLE_ID     override CFBundleIdentifier (default: from Resources/Info.plist)
#   SIGN_IDENTITY codesign identity (default: "-" ad-hoc)
#   OUT           output .app path (default: build/mac-mcp.app)
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
Usage: scripts/build-app.sh

Build and codesign a mac-mcp.app bundle using Resources/Info.plist as the
single source of truth for bundle metadata.

Environment variables:
  CONFIG         debug | release (default: release)
  ARCH           host arch (empty) | universal | arm64 | x86_64
  VERSION        override CFBundleShortVersionString (leading "v" stripped)
  BUNDLE_ID      override CFBundleIdentifier and LaunchAgent label
  SIGN_IDENTITY  codesign identity (default: "-" ad-hoc)
  OUT            output .app path (default: build/mac-mcp.app)
EOF
  exit 0
fi

cd "$(dirname "$0")/.."

CONFIG=${CONFIG:-release}
ARCH=${ARCH:-}
VERSION=${VERSION:-}
OUT=${OUT:-build/mac-mcp.app}

if [ -z "${BUNDLE_ID:-}" ]; then
  BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Resources/Info.plist)
fi
AGENT_LABEL="${BUNDLE_ID}.agent"

BUILD_ARGS=(-c "$CONFIG")
case "$ARCH" in
  "") ;;
  universal) BUILD_ARGS+=(--arch arm64 --arch x86_64) ;;
  arm64|x86_64) BUILD_ARGS+=(--arch "$ARCH") ;;
  *) echo "Unsupported ARCH: $ARCH (choose universal, arm64, or x86_64)" >&2; exit 2 ;;
esac

swift build "${BUILD_ARGS[@]}"
BIN="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/mac-mcp"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Library/LaunchAgents" "$OUT/Contents/Resources"
cp "$BIN" "$OUT/Contents/MacOS/mac-mcp"
cp Resources/Info.plist "$OUT/Contents/Info.plist"

AGENT_PLIST="$OUT/Contents/Library/LaunchAgents/${AGENT_LABEL}.plist"
cp Resources/agent.plist "$AGENT_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$OUT/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :Label $AGENT_LABEL" "$AGENT_PLIST"
/usr/libexec/PlistBuddy -c "Set :AssociatedBundleIdentifiers:0 $BUNDLE_ID" "$AGENT_PLIST"

if [ -n "$VERSION" ]; then
  VER="${VERSION#v}"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VER" "$OUT/Contents/Info.plist"
fi

codesign --force --options runtime --entitlements Resources/mac-mcp.entitlements \
  --sign "${SIGN_IDENTITY:--}" "$OUT"
codesign --verify --deep --strict "$OUT"
echo "$OUT"
