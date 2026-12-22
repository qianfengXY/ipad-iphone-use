#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."
mkdir -p .build/cache/clang
job=$(mktemp -d "$PWD/.build/recording-test-XXXXXXXX")
export TMPDIR="$job" CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
/usr/bin/swiftc -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    Sources/Shared/AppPaths.swift Sources/Daemon/LocalServer.swift Sources/Daemon/DeviceRecorder.swift \
    Tests/RecordingTests.swift -o "$job/smoke"
"$job/smoke" "$job"
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then
    for kind in cropped full; do
        file="$job/$kind.mp4"
        test -z "$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$file")"
        height=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$file")
        ffmpeg -v error -xerror -i "$file" -f null -
        ffprobe -v error -select_streams v:0 -show_entries packet=pts,dts -of csv=p=0 "$file" |
            awk -F, '$1 != $2 || (NR > 1 && $1 <= prior) {bad=1} {prior=$1} END {exit bad || NR == 0}'
        # A red strip appears exclusively in the top 24 rows of the original.
        set -- $(ffmpeg -v error -i "$file" -vf 'crop=12:12:10:2,scale=1:1' -pix_fmt rgb24 -frames:v 1 -f rawvideo - | od -An -tu1)
        case "$kind" in
            cropped) test "$height" = 176 && test "$2" -gt "$1" || exit 1 ;;
            full) test "$height" = 200 && test "$1" -gt "$2" || exit 1 ;;
        esac
    done
    printf '%s\n' 'OK: media decoded, full top edge retained by default, opt-in crop removes it, no audio track'
fi
