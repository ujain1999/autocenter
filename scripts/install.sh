#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_APP="$ROOT_DIR/dist/AutoCenter.app"
TARGET_APP="/Applications/AutoCenter.app"

if [[ ! -d "$SOURCE_APP" ]]; then
    "$ROOT_DIR/scripts/build_app.sh"
fi

# Gracefully quit any currently running AutoCenter instance before replacing
osascript -e 'tell application id "com.autocenter.app" to quit' 2>/dev/null || true
sleep 0.4

echo "==> Installing AutoCenter.app to $TARGET_APP..."
rm -rf "$TARGET_APP"
cp -R "$SOURCE_APP" "$TARGET_APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP" 2>/dev/null || true
echo "==> Installed to $TARGET_APP"
echo "Run: open /Applications/AutoCenter.app"
