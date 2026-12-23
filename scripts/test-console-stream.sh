#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/.."
mkdir -p .build/cache/clang
job=$(mktemp -d "$PWD/.build/console-stream-test-XXXXXXXX")
export TMPDIR="$job" CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
files=()
for file in Sources/Daemon/*.swift; do
    if [[ "$file" != "Sources/Daemon/CaptureCommand.swift" ]]; then files+=("$file"); fi
done
/usr/bin/swiftc -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    Sources/Shared/AppPaths.swift Sources/Shared/ControlClient.swift "${files[@]}" Sources/Mac/*.swift Sources/Screen/*.swift \
    Sources/Preview/PreviewStream.swift Sources/Preview/PreviewPixels.swift Sources/Preview/PreviewClock.swift \
    Sources/Preview/AppText.swift Sources/Preview/ServiceText.swift \
    Sources/Input/KeyboardReport.swift Sources/Input/ClassicHIDDescriptor.swift Sources/Input/HIDReportActions.swift \
    Tests/MacDeviceTests.swift Tests/ConsoleStreamTests.swift -o "$job/stream-test"
IPADUSE_APP_SUPPORT="$job" "$job/stream-test"
