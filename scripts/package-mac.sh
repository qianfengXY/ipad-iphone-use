#!/bin/sh
# Build a self-contained Apple silicon app in a fresh directory. No keychain access.
set -eu
umask 077
cd "$(dirname "$0")/.."
root=$(pwd -P)
test "$(uname -m)" = arm64 || { echo '请使用 Apple 芯片的 Mac 构建。' >&2; exit 1; }
case "${1:-}" in
    "") mkdir -p dist ;;
    --side-by-side) ;;
    *) echo '用法：scripts/package-mac.sh [--side-by-side]' >&2; exit 2 ;;
esac
mkdir -p .build/cache
job=$(mktemp -d "$root/.build/package-XXXXXXXX")
export TMPDIR="$job/tmp" CLANG_MODULE_CACHE_PATH="$root/.build/cache/clang"
name="iPad & iPhone Use.app"
app="$job/$name"
contents="$app/Contents"
helpers="$contents/Helpers"
res="$contents/Resources"
mkdir -p "$TMPDIR" "$contents/MacOS" "$helpers" "$res/Client" "$job/image"
cp Resources/Info.plist "$contents/"
id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$contents/Info.plist")
if [ "${1:-}" = --side-by-side ]; then
    id="$id.macdev"
    /usr/bin/plutil -replace CFBundleIdentifier -string "$id" "$contents/Info.plist"
fi
/usr/bin/plutil -replace CFBundleURLTypes -json "[{\"CFBundleURLName\":\"$id\",\"CFBundleURLSchemes\":[\"$id\"]}]" "$contents/Info.plist"
cp Resources/AppIcon.icns Resources/MenuBarTemplate*.png Resources/scroll-calibration.json \
    LICENSE Resources/Expat.txt "$res/"
cp -R Resources/en.lproj Resources/zh-Hans.lproj "$res/"
cp Sources/Client/app_runtime.py Sources/Client/mcp_server.py Sources/Client/textinput.py \
    Sources/Client/client_setup.py Sources/Client/clipboard.js "$res/Client/"
cp Sources/Client/cli.py "$res/Client/deviceuse"

sign() {
    /usr/bin/codesign --force --sign - --identifier "$2" --timestamp=none "$1"
}
target=arm64-apple-macosx26.0
compile() {
    /usr/bin/swiftc -target "$target" -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
        -file-prefix-map "$root=." "$@"
}

echo '正在准备内置运行环境…'
/usr/bin/python3 -B scripts/embed-client.py "$contents"
for file in "$contents"/Frameworks/*; do
    module=$(basename "$file" | cut -d . -f1 | tr _ -)
    sign "$file" "$id.runtime.$module"
done
sign "$contents/MacOS/deviceuse" "$id.cli"
ln -s deviceuse "$contents/MacOS/ipaduse"
"$contents/MacOS/deviceuse" --help > "$job/deviceuse-help"
"$contents/MacOS/ipaduse" --help | cmp "$job/deviceuse-help" -
"$contents/MacOS/deviceuse" recording --help >/dev/null

echo '正在构建 Mac 应用…'
/usr/bin/clang -target "$target" -fobjc-arc -Wall -Wextra -Werror "-ffile-prefix-map=$root=." \
    -c Sources/Transport/DirectPeer.m -o "$job/direct.o"
compile -O Sources/Shared/AppPaths.swift Sources/Shared/ControlClient.swift Sources/Daemon/*.swift Sources/Mac/*.swift Sources/Screen/*.swift Sources/Preview/PreviewPixels.swift Sources/Preview/PreviewClock.swift -o "$helpers/capture"
compile Sources/Shared/*.swift Sources/Publisher/*.swift Sources/Input/*.swift \
    Sources/Daemon/DeviceRegistry.swift Sources/Daemon/DeviceProfile.swift Sources/Daemon/LocalServer.swift \
    Sources/Daemon/InputBackend.swift Sources/Daemon/RuntimeSettings.swift -o "$helpers/publisher"
compile -parse-as-library Sources/Shared/*.swift -import-objc-header Sources/Transport/DirectTransport.h \
    Sources/Transport/*.swift Sources/Daemon/DeviceRegistry.swift Sources/Daemon/DeviceProfile.swift \
    Sources/Daemon/LocalServer.swift Sources/Daemon/InputBackend.swift Sources/Daemon/HIDClient.swift \
    Sources/Input/KeyboardReport.swift Sources/Input/HIDReportActions.swift Sources/Input/ClassicHIDDescriptor.swift \
    "$job/direct.o" -framework CoreBluetooth -framework IOBluetooth -o "$helpers/writer"
compile -O Sources/Recovery/PointerDifference.swift -o "$helpers/pointer-difference"
compile -O Sources/Shared/ControlClient.swift Sources/Screen/ScreenDiscovery.swift Sources/Mac/MacControlSettings.swift Sources/App/*.swift Sources/Input/ClassicHIDDescriptor.swift Sources/Daemon/PhoneNotificationCenter.swift Sources/Preview/*.swift \
    -framework ServiceManagement -framework IOBluetooth -framework AppKit -framework AVFoundation \
    -framework CoreBluetooth -o "$contents/MacOS/DeviceUseApp"
for role in capture publisher writer pointer-difference; do
    sign "$helpers/$role" "$id.$role"
done
sign "$app" "$id"
chmod -R go+rX "$app"
/usr/bin/codesign --verify --deep --strict "$app"

if [ "${1:-}" = --side-by-side ]; then
    printf '并排构建：%s\n' "$app"
    exit 0
fi
echo '正在生成安装盘…'
mv "$app" "$job/image/"
cp Resources/QuickStart.txt "$job/image/使用说明.txt"
cp Resources/QuickStart.en.txt "$job/image/Quick Start.txt"
chmod 755 "$job/image"
chmod 644 "$job/image/使用说明.txt" "$job/image/Quick Start.txt"
(umask 022; ln -s /Applications "$job/image/Applications")
dmg=iPad-iPhone-Use-arm64.dmg
hdiutil create -quiet -fs HFS+ -format UDZO -volname 'iPad & iPhone Use' -srcfolder "$job/image" "$job/$dmg"
hdiutil verify -quiet "$job/$dmg"
(cd "$job" && shasum -a 256 "$dmg" > "$dmg.sha256")
chmod 644 "$job/$dmg" "$job/$dmg.sha256"
mv "$job/$dmg" "$job/$dmg.sha256" dist/
printf '%s\n' "$root/dist/$dmg"
