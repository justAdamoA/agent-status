#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build-swiftc"
CACHE_DIR="/tmp/agent-status-swift-cache"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

COVERAGE=0
for arg in "$@"; do
    case "$arg" in
        --coverage) COVERAGE=1 ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

COV_FLAGS=()
if [[ "$COVERAGE" -eq 1 ]]; then
    COV_FLAGS=(-profile-generate -profile-coverage-mapping)
fi

mkdir -p "$BUILD_DIR" "$CACHE_DIR"

swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -swift-version 5 \
    ${COV_FLAGS[@]+"${COV_FLAGS[@]}"} \
    -parse-as-library \
    -emit-module \
    -emit-module-path "$BUILD_DIR/AgentStatusCore.swiftmodule" \
    -emit-library \
    -static \
    -module-name AgentStatusCore \
    -o "$BUILD_DIR/libAgentStatusCore.a" \
    "$ROOT_DIR"/Sources/AgentStatusCore/*.swift

swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -swift-version 5 \
    ${COV_FLAGS[@]+"${COV_FLAGS[@]}"} \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lAgentStatusCore \
    -o "$BUILD_DIR/run-tests" \
    "$ROOT_DIR/Tests/run-tests.swift"

swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -swift-version 5 \
    ${COV_FLAGS[@]+"${COV_FLAGS[@]}"} \
    -parse-as-library \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lAgentStatusCore \
    -framework AppKit \
    -framework Carbon \
    -framework SwiftUI \
    -framework Combine \
    -o "$BUILD_DIR/run-app-tests" \
    "$ROOT_DIR/Sources/AgentStatusApp/StatusStore.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/HotKeyManager.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/AppFocuser.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/CodexStatusCoordinator.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/CodexTranscriptWatcher.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/SocketServer.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/SoundPlayer.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/PillView.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/MenuBarWidgetView.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/FloatingPillWindow.swift" \
    "$ROOT_DIR/Sources/AgentStatusApp/HoverPopover.swift" \
    "$ROOT_DIR/Tests/run-app-tests.swift"

swiftc \
    -module-cache-path "$CACHE_DIR" \
    -target "$TARGET" \
    -swift-version 5 \
    ${COV_FLAGS[@]+"${COV_FLAGS[@]}"} \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lAgentStatusCore \
    -o "$BUILD_DIR/agent-status-test" \
    "$ROOT_DIR/Sources/agent-status-cli/main.swift"

if [[ "$COVERAGE" -eq 1 ]]; then
    LLVM_PROFILE_FILE="$BUILD_DIR/core.profraw" "$BUILD_DIR/run-tests"
    LLVM_PROFILE_FILE="$BUILD_DIR/app.profraw" "$BUILD_DIR/run-app-tests"
    xcrun llvm-profdata merge -sparse "$BUILD_DIR/core.profraw" "$BUILD_DIR/app.profraw" -o "$BUILD_DIR/merged.profdata"
    echo ""
    echo "=== Coverage: AgentStatusCore ==="
    xcrun llvm-cov report \
        "$BUILD_DIR/run-tests" \
        -object "$BUILD_DIR/run-app-tests" \
        -instr-profile="$BUILD_DIR/merged.profdata" \
        "$ROOT_DIR/Sources/AgentStatusCore/"
    echo ""
    echo "=== Coverage: StatusStore & SocketServer ==="
    xcrun llvm-cov report \
        "$BUILD_DIR/run-app-tests" \
        -instr-profile="$BUILD_DIR/merged.profdata" \
        "$ROOT_DIR/Sources/AgentStatusApp/StatusStore.swift" \
        "$ROOT_DIR/Sources/AgentStatusApp/SocketServer.swift"
else
    "$BUILD_DIR/run-tests"
    "$BUILD_DIR/run-app-tests"
fi
