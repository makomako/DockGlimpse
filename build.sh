#!/bin/sh
set -eu
cd "$(dirname "$0")"
APP="DockGlimpse.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>DockGlimpse</string>
    <key>CFBundleDisplayName</key><string>DockGlimpse</string>
    <key>CFBundleIdentifier</key><string>local.dockglimpse</string>
    <key>CFBundleVersion</key><string>1.0</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleExecutable</key><string>DockGlimpse</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key>
    <array><string>en</string><string>ja</string></array>
</dict>
</plist>
PLIST
cp -R ja.lproj en.lproj "$APP/Contents/Resources/"
iconutil -c icns assets/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
# ユニバーサルバイナリ（Apple silicon / Intel両対応）
swiftc -O main.swift -target arm64-apple-macos13.0 -o "$APP/Contents/MacOS/DockGlimpse-arm64" -framework AppKit -framework ApplicationServices -framework ServiceManagement
swiftc -O main.swift -target x86_64-apple-macos13.0 -o "$APP/Contents/MacOS/DockGlimpse-x86_64" -framework AppKit -framework ApplicationServices -framework ServiceManagement
lipo -create "$APP/Contents/MacOS/DockGlimpse-arm64" "$APP/Contents/MacOS/DockGlimpse-x86_64" -output "$APP/Contents/MacOS/DockGlimpse"
rm "$APP/Contents/MacOS/DockGlimpse-arm64" "$APP/Contents/MacOS/DockGlimpse-x86_64"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "built: ./$APP"
