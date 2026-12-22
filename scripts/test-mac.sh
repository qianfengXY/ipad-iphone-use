#!/bin/sh
# Builds the Mac backend on its own and prints the path of a manual probe.
set -eu
umask 077
cd "$(dirname "$0")/.."
mkdir -p .build/cache/clang .build/mac-probe
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
/usr/bin/swiftc -target arm64-apple-macosx26.0 -warnings-as-errors -parse-as-library \
    -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    Sources/Shared/AppPaths.swift Sources/Daemon/LocalServer.swift Sources/Screen/VisionText.swift Sources/Mac/*.swift \
    Tests/MacDesktopProbe.swift -o .build/mac-probe/mac-probe
echo "已构建：$PWD/.build/mac-probe/mac-probe"
echo "示例：.build/mac-probe/mac-probe list_apps '{}'"
