#!/bin/bash
# Builds Arbiter.app with Command Line Tools only (no Xcode needed).
# Usage: Scripts/build-app.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product ArbiterApp

APP=dist/Arbiter.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/ArbiterApp "$APP/Contents/MacOS/Arbiter"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>Arbiter</string>
    <key>CFBundleDisplayName</key>       <string>Arbiter</string>
    <key>CFBundleIdentifier</key>        <string>com.kamenlevi.arbiter</string>
    <key>CFBundleVersion</key>           <string>0.2.0</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleExecutable</key>        <string>Arbiter</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>LSApplicationCategoryType</key> <string>public.app-category.board-games</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSPrincipalClass</key>          <string>ArbiterApplication</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"

echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
    rm -rf /Applications/Arbiter.app
    cp -R "$APP" /Applications/
    echo "Installed to /Applications/Arbiter.app"
fi
