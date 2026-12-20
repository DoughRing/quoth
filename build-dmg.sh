#!/bin/bash
# build-dmg.sh — build a pre-built, signed Quoth.app and package it as a DMG.
#
# Run this on a Mac with Xcode Command Line Tools (swiftc) and the Quoth
# signing cert (created by install.command / the signing setup).  End users then
# just open the DMG and drag Quoth to Applications — NO compiling, NO Xcode,
# NO Python/model downloads at install time (those are opt-in from the menu).
#
# Usage: bash build-dmg.sh [version]      (default: latest git tag, else 0.0.0)

set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo 0.0.0)}"
echo "Building Quoth v$VERSION"

BUILD=$(mktemp -d)
APP="$BUILD/Quoth.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 1. Compile the menu-bar app + the CoreAudio helper.
echo "  Compiling app…"
swiftc Quoth.swift       -o "$APP/Contents/MacOS/Quoth"             -O
swiftc quoth-audio.swift -o "$APP/Contents/Resources/quoth-audio"   -O

# 2. Bundle the helper scripts.  The app copies these to ~/.local/bin on first
#    launch (see deployBundledScripts in Quoth.swift).
for f in speak.sh normalize.py tts_server.py stt_server.py stt_clean.py install-local.sh; do
    cp "$f" "$APP/Contents/Resources/$f"
done
chmod +x "$APP/Contents/Resources/speak.sh" \
         "$APP/Contents/Resources/install-local.sh" \
         "$APP/Contents/Resources/quoth-audio"

# 3. Icon + Info.plist (stamped with the real version).
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Quoth</string>
    <key>CFBundleIdentifier</key><string>com.quoth.app</string>
    <key>CFBundleName</key><string>Quoth</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Quoth records your voice to transcribe dictation on this Mac.</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
PLIST

# 4. Sign with the reusable self-signed identity so the Accessibility grant
#    persists across updates (falls back to ad-hoc if the cert isn't present).
SIGN_KC="$HOME/Library/Keychains/quoth-signing.keychain-db"
SIGN_CN="Quoth Code Signing"
SIGN_ID="-"
if [ -f "$SIGN_KC" ] && security unlock-keychain -p quoth-local-signing "$SIGN_KC" 2>/dev/null \
   && security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_CN"; then
    SIGN_ID="$SIGN_CN"
fi
codesign --force --sign "$SIGN_ID" "$APP/Contents/Resources/quoth-audio" 2>/dev/null || true
codesign --force --sign "$SIGN_ID" --identifier com.quoth.app "$APP" 2>/dev/null || true
echo "  Signed with: $SIGN_ID"

# 5. Package the DMG: the app + an /Applications symlink for drag-to-install.
DMG="quoth-v$VERSION.dmg"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/Quoth.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "Quoth" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null

rm -rf "$BUILD" "$STAGE"
echo "✅ Built $DMG ($(du -h "$DMG" | cut -f1))"
echo "   Distribute this DMG; users drag Quoth to Applications and right-click → Open the first time."