#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/dot Progress.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ROOT/build/module-cache"
/usr/bin/xcrun swiftc -target arm64-apple-macos26.0 -O -module-cache-path "$ROOT/build/module-cache" -framework AppKit -framework SwiftUI -framework Combine "$ROOT/Sources/Layout.swift" "$ROOT/Sources/Editing.swift" "$ROOT/Sources/PageTasks.swift" "$ROOT/Sources/InlineEditing.swift" "$ROOT/Sources/main.swift" -o "$APP/Contents/MacOS/dot-progress"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.dot.progress</string>
<key>CFBundleName</key><string>dot Progress</string>
<key>CFBundleExecutable</key><string>dot-progress</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.2</string>
<key>CFBundleVersion</key><string>4</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - "$APP"
printf '%s\n' "$APP"
