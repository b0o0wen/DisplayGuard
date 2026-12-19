#!/bin/bash
# Builds build/DisplayGuard.app from src/. Needs only Apple's command line tools (clang, codesign).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(sed -n 's/^#define DISPLAYGUARD_VERSION "\(.*\)"/\1/p' src/Install.h)
APP=build/DisplayGuard.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>DisplayGuard</string>
	<key>CFBundleExecutable</key>
	<string>DisplayGuard</string>
	<key>CFBundleIdentifier</key>
	<string>local.displayguard</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>DisplayGuard</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

# One executable, no third-party code. Warnings are errors so the build cannot drift.
clang -mmacosx-version-min=13.0 -fmodules -fobjc-arc -O2 -Wall -Wextra -Werror \
	-framework IOKit -framework CoreGraphics -framework AppKit -framework ApplicationServices -framework Foundation \
	src/*.m -o "$APP/Contents/MacOS/DisplayGuard"

# Ad-hoc signature: macOS only runs signed code on Apple Silicon, and the Accessibility permission
# is tied to the signature (a rebuilt app has to be granted it again).
codesign --force --sign - "$APP" 2>/dev/null
codesign --verify --strict "$APP"

echo "built $APP ($VERSION)"
