#!/bin/zsh
# Builds Citrus.app from the Swift package. Usage: scripts/bundle.sh [debug|release]
set -euo pipefail
CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# A failed build must stop here (pipefail), or an old binary gets bundled.
swift build -c "$CONFIG" 2>&1 | sed '/^\[/d'
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Citrus"
[[ -x "$BIN" ]] || { echo "build failed"; exit 1; }
APP="$ROOT/build/Citrus.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Citrus"
cp "$ROOT/Support/Info.plist" "$APP/Contents/Info.plist"
[[ -f "$ROOT/Support/AppIcon.icns" ]] && cp "$ROOT/Support/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
echo -n "APPL????" > "$APP/Contents/PkgInfo"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "warning: ad-hoc codesign failed"
echo "Built $APP"
