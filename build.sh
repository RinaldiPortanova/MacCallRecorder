#!/bin/bash
# Builds build/MacCallRecorder.app from the Swift package (Command Line Tools are enough).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/MacCallRecorder"

APP="build/MacCallRecorder.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/MacCallRecorder"
cp Resources/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp -R Resources/*.lproj "$APP/Contents/Resources/"   # permission texts in English and Italian

# Ad-hoc signature: no Apple developer certificate on this Mac.
codesign --force --sign - "$APP"
echo "Built $APP"

# ./build.sh --install : move the fresh build into /Applications.
# The previously installed version goes to the Trash (recoverable), never deleted.
if [[ "${1:-}" == "--install" ]]; then
    if pgrep -x MacCallRecorder >/dev/null; then
        echo "MacCallRecorder is running: quit it from its menu first (a recording would be cut)." >&2
        exit 1
    fi
    if [[ -e /Applications/MacCallRecorder.app ]]; then
        mv /Applications/MacCallRecorder.app "$HOME/.Trash/MacCallRecorder $(date +%Y-%m-%d\ %H-%M-%S).app"
    fi
    mv "$APP" /Applications/
    echo "Installed /Applications/MacCallRecorder.app"
fi
