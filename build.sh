#!/bin/bash
# Builds PRReviewBar.app. Pass --install to copy it to ~/Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build/PRReviewBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/PRReviewBar "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x PRReviewBar || true
    mkdir -p ~/Applications
    rm -rf ~/Applications/PRReviewBar.app
    cp -R "$APP" ~/Applications/
    open ~/Applications/PRReviewBar.app
    echo "Installed to ~/Applications/PRReviewBar.app"
fi
