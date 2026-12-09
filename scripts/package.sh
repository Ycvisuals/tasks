#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/build/Batsad.app"
plist="$app/Contents/Info.plist"
identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")"
[[ "$identifier" == "local.dot.progress" ]]
/usr/bin/codesign --verify --deep --strict "$app"

output="$root/build/Batsad-$version-Test.zip"
[[ ! -e "$output" ]]
stage="$(mktemp -d "$root/build/batsad-package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
/usr/bin/ditto "$app" "$stage/Batsad.app"
/bin/cp "$root/INSTALL.txt" "$stage/Installation.txt"
/usr/bin/ditto -c -k --norsrc "$stage" "$output"
/usr/bin/unzip -tq "$output"
printf '%s\n' "$output"
