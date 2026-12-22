#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."
mkdir -p .build/cache/clang
job=$(mktemp -d "$PWD/.build/console-test-XXXXXXXX")
export TMPDIR="$job" CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
/usr/bin/swiftc -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    Sources/Shared/AppPaths.swift Sources/Shared/ControlClient.swift Sources/Daemon/LocalServer.swift Sources/Daemon/DeviceArbiter.swift \
    Sources/App/DeviceStatusRows.swift Sources/Daemon/PhoneNotificationCenter.swift Sources/Preview/*.swift Tests/ConsoleTests.swift -o "$job/console-test"
IPADUSE_APP_SUPPORT="$job" "$job/console-test" "$job" "$@"
printf '%s\n' "$job"
