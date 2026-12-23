#!/bin/sh
# Builds build/Memwhere.app for Apple silicon and Intel, with the command line tool inside.
# Signs for this Mac only, unless SIGN_IDENTITY names a Developer ID Application certificate.
set -eu
cd "$(dirname "$0")/.."
version=$(sed -n 's/^let version = "\(.*\)"$/\1/p' Sources/memwhere/main.swift)
swift build -c release --arch arm64 --arch x86_64
bin=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
app=build/Memwhere.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$bin/MemwhereApp" "$app/Contents/MacOS/Memwhere"
cp "$bin/memwhere" "$app/Contents/Helpers/memwhere"
swift scripts/make-icon.swift "$app/Contents/Resources/Memwhere.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.w3h9uf.memwhere</string>
<key>CFBundleName</key><string>Memwhere</string>
<key>CFBundleExecutable</key><string>Memwhere</string>
<key>CFBundleIconFile</key><string>Memwhere</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
if [ -n "${SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app/Contents/Helpers/memwhere"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
else
    codesign --force --sign - "$app/Contents/Helpers/memwhere"
    codesign --force --sign - "$app"
fi
codesign --verify --strict --deep "$app"
echo "$app"
