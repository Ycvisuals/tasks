#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Batsad.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ROOT/build/module-cache"
/usr/bin/xcrun swiftc -target arm64-apple-macos26.0 -O -module-cache-path "$ROOT/build/module-cache" -framework AppKit -framework SwiftUI -framework Combine -framework ApplicationServices "$ROOT/Sources/TaskHandoff.swift" "$ROOT/Sources/Countdown.swift" "$ROOT/Sources/EdgeDock.swift" "$ROOT/Sources/Layout.swift" "$ROOT/Sources/Editing.swift" "$ROOT/Sources/DraftRecovery.swift" "$ROOT/Sources/TaskKeyboard.swift" "$ROOT/Sources/PageTasks.swift" "$ROOT/Sources/InlineEditing.swift" "$ROOT/Sources/NotionAssetEdits.swift" "$ROOT/Sources/NotionAssets.swift" "$ROOT/Sources/main.swift" -o "$APP/Contents/MacOS/dot-progress"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.dot.progress</string>
<key>CFBundleName</key><string>Batsad</string>
<key>CFBundleDisplayName</key><string>Batsad</string>
<key>CFBundleExecutable</key><string>dot-progress</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.9.7</string>
<key>CFBundleVersion</key><string>45</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - "$APP"
printf '%s\n' "$APP"
