#!/bin/bash
# Build Tach.app (release) into dist/
set -euo pipefail
cd "$(dirname "$0")/.."

# Build hard-fails on error. A stale binary is worse than no binary, so
# never fall through to assembling the .app on a failed build.
if ! swift build -c release; then
    echo "ERROR: build failed — dist/Tach.app was NOT updated." >&2
    exit 1
fi

APP=dist/Tach.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/tach "$APP/Contents/MacOS/tach"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>Tach</string>
    <key>CFBundleDisplayName</key>     <string>Tach</string>
    <key>CFBundleIdentifier</key>      <string>com.grant.tach</string>
    <key>CFBundleExecutable</key>      <string>tach</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>0.2.1</string>
    <key>CFBundleVersion</key>         <string>3</string>
    <key>LSMinimumSystemVersion</key>  <string>13.0</string>
    <key>LSUIElement</key>             <true/>
    <key>NSHighResolutionCapable</key> <true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" 2>/dev/null || true
echo "Built $APP"
