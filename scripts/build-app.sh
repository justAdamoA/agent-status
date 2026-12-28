#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build-swiftc"
CACHE_DIR="${AGENT_STATUS_CACHE_DIR:-${TMPDIR:-/tmp}/agent-status-swift-cache}"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/AgentStatus.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

mkdir -p "$BUILD_DIR" "$CACHE_DIR" "$DIST_DIR"

APP_VERSION="${AGENT_STATUS_VERSION:-}"
if [ -z "$APP_VERSION" ]; then
    RAW_TAG="$(git -C "$ROOT_DIR" describe --tags --abbrev=0 2>/dev/null || true)"
    APP_VERSION="${RAW_TAG#v}"
fi
APP_VERSION="${APP_VERSION:-0.1.0}"

APP_BUILD="${AGENT_STATUS_BUILD:-}"
if [ -z "$APP_BUILD" ]; then
    APP_BUILD="$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || true)"
fi
APP_BUILD="${APP_BUILD:-2}"

cat > "$BUILD_DIR/cli-Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.justadamoa.agent-status.cli</string>
    <key>CFBundleName</key>
    <string>agent-status</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
</dict>
</plist>
EOF

echo "1/3 Compiling AgentStatusCore ($TARGET)..."
swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -O \
    -swift-version 5 \
    -parse-as-library \
    -emit-module \
    -emit-module-path "$BUILD_DIR/AgentStatusCore.swiftmodule" \
    -emit-library \
    -static \
    -module-name AgentStatusCore \
    -o "$BUILD_DIR/libAgentStatusCore.a" \
    "$ROOT_DIR"/Sources/AgentStatusCore/*.swift

echo "2/3 Compiling agent-status CLI..."
swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -O \
    -swift-version 5 \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lAgentStatusCore \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$BUILD_DIR/cli-Info.plist" \
    -o "$DIST_DIR/agent-status" \
    "$ROOT_DIR"/Sources/agent-status-cli/main.swift

echo "3/3 Compiling AgentStatus.app..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -O \
    -swift-version 5 \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lAgentStatusCore \
    -framework AppKit \
    -framework Carbon \
    -framework SwiftUI \
    -framework Combine \
    -framework UserNotifications \
    -o "$MACOS_DIR/AgentStatus" \
    "$ROOT_DIR"/Sources/AgentStatusApp/*.swift

chmod +x "$MACOS_DIR/AgentStatus" "$DIST_DIR/agent-status"

echo "Generating AppIcon.icns..."
swift -module-cache-path "$CACHE_DIR" "$ROOT_DIR/scripts/generate-icon.swift" "$ROOT_DIR/assets/AppIcon.png" "$RESOURCES_DIR/AppIcon.icns"

# Bundle uninstall & hook-removal support scripts so `agent-status uninstall` works offline without a repo clone
SUPPORT_DIR="$RESOURCES_DIR/support"
mkdir -p "$SUPPORT_DIR/scripts" "$SUPPORT_DIR/hooks"
cp "$ROOT_DIR/scripts/uninstall.sh" "$ROOT_DIR/scripts/install-opencode-plugin.sh" "$SUPPORT_DIR/scripts/"
chmod +x "$SUPPORT_DIR/scripts/uninstall.sh" "$SUPPORT_DIR/scripts/install-opencode-plugin.sh"
cp "$ROOT_DIR/hooks/install-agy-hooks.py" "$ROOT_DIR/hooks/install-codex-hooks.py" "$ROOT_DIR/hooks/install-claude-hooks.py" "$ROOT_DIR/hooks/install-copilot-hooks.py" "$SUPPORT_DIR/hooks/"

cat > "$CONTENTS_DIR/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>AgentStatus</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.justadamoa.agent-status</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AgentStatus</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$APP_BUILD</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>AgentStatus uses Apple Events to jump directly to the iTerm2 tab or pane where your agent finished.</string>
</dict>
</plist>
EOF

# Ad-hoc code sign so macOS treats the bundle cleanly
codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true

echo "Built successfully:"
echo "  App: $APP_BUNDLE"
echo "  CLI: $DIST_DIR/agent-status"
