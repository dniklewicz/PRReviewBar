#!/bin/bash
# Builds PRReviewBar.app.
#   --install    copy it to ~/Applications and launch it
#   --universal  build for both Apple silicon and Intel, as the published releases are
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=0
ARCHS=()
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --universal) ARCHS=(--arch arm64 --arch x86_64) ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

swift build -c release ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"

APP="build/PRReviewBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/PRReviewBar" "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ $INSTALL == 1 ]]; then
    pkill -x PRReviewBar || true
    mkdir -p ~/Applications
    rm -rf ~/Applications/PRReviewBar.app
    cp -R "$APP" ~/Applications/
    open ~/Applications/PRReviewBar.app
    echo "Installed to ~/Applications/PRReviewBar.app"
fi
