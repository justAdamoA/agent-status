#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build-swiftc/e2e"
CACHE_DIR="$BUILD_DIR/cache"
ARCH="$(uname -m)"
TARGET="$ARCH-apple-macosx14.0"
mkdir -p "$BUILD_DIR" "$CACHE_DIR"

swiftc \
    -module-cache-path "$CACHE_DIR" -target "$TARGET" -swift-version 5 \
    -parse-as-library -emit-module -emit-library -static -module-name AgentStatusCore \
    -emit-module-path "$BUILD_DIR/AgentStatusCore.swiftmodule" \
    -o "$BUILD_DIR/libAgentStatusCore.a" \
    "$ROOT_DIR"/Sources/AgentStatusCore/*.swift

swiftc \
    -module-cache-path "$CACHE_DIR" -target "$TARGET" -swift-version 5 -parse-as-library \
    -I "$BUILD_DIR" -L "$BUILD_DIR" -lAgentStatusCore \
    -framework AppKit -framework SwiftUI -framework Combine \
    -o "$BUILD_DIR/agent-status-e2e-server" \
    "$ROOT_DIR/Sources/AgentStatusApp/StatusStore.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/CodexStatusCoordinator.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/CodexTranscriptWatcher.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/SocketServer.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/SoundPlayer.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/PillView.swift" \
    "$ROOT_DIR/Tests/e2e/StatusServer.swift"
