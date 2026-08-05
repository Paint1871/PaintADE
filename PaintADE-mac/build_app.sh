#!/bin/bash
# Build PaintADE into a proper .app bundle (needed for microphone / speech
# recognition permissions, which require Info.plist usage descriptions).
#
# Usage: ./build_app.sh [release|debug]   (default: release)
# Then launch with: open PaintADE.app
set -euo pipefail

cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP_NAME="PaintADE"
BUNDLE_DIR="$APP_NAME.app"
CONTENTS="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
WALLPAPERS_DIR="$RESOURCES_DIR/Wallpapers"

echo "==> Building ($CONFIG)..."
swift build -c "$CONFIG"

BIN_PATH=".build/$CONFIG/$APP_NAME"
MCP_BIN_PATH=".build/$CONFIG/PaintADEMCP"
if [ ! -f "$BIN_PATH" ]; then
    echo "Binary not found at $BIN_PATH" >&2
    exit 1
fi
if [ ! -f "$MCP_BIN_PATH" ]; then
    echo "MCP helper binary not found at $MCP_BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling $BUNDLE_DIR..."
rm -rf "$BUNDLE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
mkdir -p "$WALLPAPERS_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
cp "Tools/paintade" "$RESOURCES_DIR/paintade"
chmod 755 "$RESOURCES_DIR/paintade"
cp "$MCP_BIN_PATH" "$RESOURCES_DIR/paintade-mcp"
chmod 755 "$RESOURCES_DIR/paintade-mcp"
cp "Assets/voice-agent-spritesheet.png" "$RESOURCES_DIR/voice-agent-spritesheet.png"
cp "Assets/voice-agent-holding-hands.png" "$RESOURCES_DIR/voice-agent-holding-hands.png"
cp "Assets/voice-agent-holding-spritesheet.png" "$RESOURCES_DIR/voice-agent-holding-spritesheet.png"
cp "Assets/paintade-settings-texture.png" "$RESOURCES_DIR/paintade-settings-texture.png"
cp Assets/Wallpapers/*.png "$WALLPAPERS_DIR/"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>PaintADE</string>
    <key>CFBundleIdentifier</key>
    <string>com.paintade.app</string>
    <key>CFBundleName</key>
    <string>PaintADE</string>
    <key>CFBundleDisplayName</key>
    <string>PaintADE</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <!-- KEEP REGISTERED: the paintade:// scheme stays claimed even though
         all stateful URL commands are refused (URLBridgePolicy). Removing
         the registration would let another local app squat the scheme and
         silently harvest what users/scripts send, and would turn old
         bookmarks into generic macOS failure dialogs instead of PaintADE's
         spoken explanation + audit trail. -->
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>com.paintade.app.command</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>paintade</string>
            </array>
        </dict>
    </array>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>PaintADE nutzt Spracherkennung, um Agenten per Stimme zu steuern.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>PaintADE nutzt das Mikrofon für Sprachbefehle.</string>
    <!-- Qwen TTS sometimes returns temporary http:// OSS URLs; we upgrade to
         https in code, but allow local-network/media fallbacks safely. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoadsInWebContent</key>
        <false/>
        <key>NSExceptionDomains</key>
        <dict>
            <key>aliyuncs.com</key>
            <dict>
                <key>NSIncludesSubdomains</key>
                <true/>
                <key>NSExceptionAllowsInsecureHTTPLoads</key>
                <true/>
                <key>NSExceptionRequiresForwardSecrecy</key>
                <false/>
            </dict>
        </dict>
    </dict>
</dict>
</plist>
PLIST

printf 'APPL????' > "$CONTENTS/PkgInfo"

echo "==> Ad-hoc code signing..."
codesign --force --deep --sign - "$BUNDLE_DIR" >/dev/null 2>&1 || echo "    (codesign skipped/failed — bundle still usable locally)"

echo "==> Validating Info.plist..."
plutil -lint "$CONTENTS/Info.plist"

echo ""
echo "Done: $(pwd)/$BUNDLE_DIR"
echo "Launch with: open $BUNDLE_DIR"
