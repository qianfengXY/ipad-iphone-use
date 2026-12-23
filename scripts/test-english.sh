#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."
mkdir -p .build/cache/clang
job=$(mktemp -d "$PWD/.build/english-test-XXXXXXXX")
export TMPDIR="$job" CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
/usr/bin/swiftc -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    Sources/Shared/AppPaths.swift Sources/Shared/ControlClient.swift Sources/Daemon/LocalServer.swift Sources/Daemon/DeviceArbiter.swift \
    Sources/App/DeviceStatusRows.swift Sources/Daemon/PhoneNotificationCenter.swift Sources/Preview/*.swift Tests/EnglishConsoleTests.swift -o "$job/english-test"
DEVICEUSE_LANGUAGE=en IPADUSE_APP_SUPPORT="$job" "$job/english-test" "$job" "$@"
printf '%s\n' "$job"
