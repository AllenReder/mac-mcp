#!/bin/bash
# Package release artifacts: build/mac-mcp-macos.zip, build/mac-mcp-macos.mcpb and build/checksums.txt.
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
Usage: scripts/release.sh [tag]

Build a universal mac-mcp.app in a temporary staging directory and package
build/mac-mcp-macos.zip, build/mac-mcp-macos.mcpb (MCP Bundle for the MCP
Registry) and build/checksums.txt.

Arguments:
  tag  Optional version tag (e.g. v0.1.0); defaults to v<CFBundleShortVersionString>

Environment variables:
  ARCH, BUNDLE_ID, SIGN_IDENTITY  (forwarded to build-app.sh; ARCH defaults to universal)
EOF
  exit 0
fi

cd "$(dirname "$0")/.."

DEFAULT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
TAG="${1:-v$DEFAULT_VER}"
VER="${TAG#v}"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
STAGED="$TMP_DIR/mac-mcp.app"

ARCH="${ARCH:-universal}" VERSION="$VER" OUT="$STAGED" scripts/build-app.sh

mkdir -p build
ZIP="build/mac-mcp-macos.zip"
MCPB="build/mac-mcp-macos.mcpb"
rm -f "$ZIP" "$MCPB" build/checksums.txt
ditto -c -k --keepParent "$STAGED" "$ZIP"

# MCP Bundle: manifest.json at the root, the app under server/.
BUNDLE="$TMP_DIR/mcpb"
mkdir -p "$BUNDLE/server"
cp mcpb/manifest.json "$BUNDLE/manifest.json"
plutil -replace version -string "$VER" "$BUNDLE/manifest.json"
ditto "$STAGED" "$BUNDLE/server/mac-mcp.app"
ditto -c -k "$BUNDLE" "$MCPB"

(cd build && shasum -a 256 "$(basename "$ZIP")" "$(basename "$MCPB")" > checksums.txt)

echo "$ZIP"
echo "$MCPB"
cat build/checksums.txt
