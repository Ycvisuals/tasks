#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Batsad.app"
FLAGS=(-O)
BUNDLE_ID="local.dot.progress"
APP_NAME="Batsad"
UPDATE_KEY="$ROOT/Resources/UpdatePublicKey.txt"
if [[ "${1:-}" == "--fixture" ]]; then
  APP="$ROOT/build/Batsad Fixture.app"
  FLAGS+=(-D BATSAD_FIXTURE)
  BUNDLE_ID="local.dot.progress.fixture"
  APP_NAME="Batsad Fixture"
  UPDATE_KEY="${BATSAD_FIXTURE_UPDATE_KEY:-$UPDATE_KEY}"
fi
[[ -s "$UPDATE_KEY" ]]
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ROOT/build/module-cache"
/usr/bin/xcrun swiftc -target arm64-apple-macos26.0 "${FLAGS[@]}" -module-cache-path "$ROOT/build/module-cache" -framework AppKit -framework SwiftUI -framework Combine -framework ApplicationServices -framework ServiceManagement "$ROOT/Sources/Persistence.swift" "$ROOT/Sources/Countdown.swift" "$ROOT/Sources/EdgeDock.swift" "$ROOT/Sources/Categories.swift" "$ROOT/Sources/Layout.swift" "$ROOT/Sources/TaskPreferences.swift" "$ROOT/Sources/Editing.swift" "$ROOT/Sources/DraftRecovery.swift" "$ROOT/Sources/TaskKeyboard.swift" "$ROOT/Sources/PageTasks.swift" "$ROOT/Sources/InlineEditing.swift" "$ROOT/Sources/NotionAssetEdits.swift" "$ROOT/Sources/NotionAssets.swift" "$ROOT/Sources/SavedNews.swift" "$ROOT/Sources/MarketTicker.swift" "$ROOT/Sources/Weather.swift" "$ROOT/Sources/UpdatePackage.swift" "$ROOT/Sources/AppUpdate.swift" "$ROOT/Sources/main.swift" -o "$APP/Contents/MacOS/dot-progress"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>$APP_NAME</string>
<key>CFBundleDisplayName</key><string>$APP_NAME</string>
<key>CFBundleExecutable</key><string>dot-progress</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.9.26</string>
<key>CFBundleVersion</key><string>64</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/bin/cp "$ROOT/scripts/cache-news-images.py" "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/PageBridge"
/bin/cp "$ROOT/scripts/edits.py" "$ROOT/scripts/page_sync.py" "$ROOT/scripts/sync_sources.py" "$ROOT/scripts/task-handoffs.py" "$ROOT/PAGE_SYNC.md" "$APP/Contents/Resources/PageBridge/"
/bin/cp "$UPDATE_KEY" "$APP/Contents/Resources/UpdatePublicKey.txt"
/usr/bin/codesign --force --sign - "$APP"
printf '%s\n' "$APP"
