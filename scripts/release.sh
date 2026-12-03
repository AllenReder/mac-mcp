#!/bin/bash
# Package release artifacts: build/mac-mcp-macos.zip and build/checksums.txt.
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
Usage: scripts/release.sh [tag]

Build a universal mac-mcp.app in a temporary staging directory and package
build/mac-mcp-macos.zip alongside build/checksums.txt.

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
rm -f "$ZIP" build/checksums.txt
ditto -c -k --keepParent "$STAGED" "$ZIP"
(cd build && shasum -a 256 "$(basename "$ZIP")" > checksums.txt)

echo "$ZIP"
cat build/checksums.txt
