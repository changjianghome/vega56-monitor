#!/bin/zsh
# Package Vega56Monitor.app into a compressed DMG.
# Usage: ./scripts/make_dmg.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="1.0.4"
APP="$ROOT/build/Vega56Monitor.app"
STAGE="$ROOT/build/dmg"
DMG="$ROOT/dist/Vega56_Monitor_v${VERSION}.dmg"

if [[ ! -d "$APP" ]]; then
  echo "app not found: $APP (run scripts/build.sh first)" >&2
  exit 1
fi

rm -rf "$STAGE"
mkdir -p "$STAGE" "$ROOT/dist"
cp -R "$APP" "$STAGE/Vega56Monitor.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/scripts/DMG_README.md" "$STAGE/使用说明.md"

rm -f "$DMG"
hdiutil create -volname "Vega56 Monitor" \
  -srcfolder "$STAGE" \
  -fs HFS+ \
  -format UDZO \
  -imagekey zlib-level=9 \
  -ov "$DMG" | tail -2

echo "==> dmg: $DMG"
hdiutil verify "$DMG" | tail -2
ls -lh "$DMG"
