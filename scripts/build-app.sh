#!/bin/sh
# Builds build/Memwhere.app, signed for this Mac only.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product MemwhereApp
app=build/Memwhere.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/MemwhereApp "$app/Contents/MacOS/Memwhere"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.w3h9uf.memwhere</string>
<key>CFBundleName</key><string>Memwhere</string>
<key>CFBundleExecutable</key><string>Memwhere</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
echo "$app"
