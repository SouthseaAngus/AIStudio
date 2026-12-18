#!/bin/zsh
# Builds SketchCAD.app next to this script.
set -e
cd "$(dirname "$0")"
APP="SketchCAD.app"
swiftc -O -parse-as-library -swift-version 5 SketchCAD.swift -o SketchCAD.bin   # stops here on a compile error
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mv SketchCAD.bin "$APP/Contents/MacOS/SketchCAD"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SketchCAD</string>
  <key>CFBundleDisplayName</key><string>SketchCAD</string>
  <key>CFBundleIdentifier</key><string>com.angus.aistudio.sketchcad</string>
  <key>CFBundleExecutable</key><string>SketchCAD</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
    <key>NSAllowsArbitraryLoads</key><true/>
  </dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $(pwd)/$APP"
