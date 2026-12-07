#!/bin/bash
# Build XeneonToolbox.app — a self-contained .app bundle you can launch from
# Finder and grant Input Monitoring + Accessibility once.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="XeneonToolbox.app"
BIN_NAME="XeneonToolbox"
BUILD_DIR=".build/release"

# SwiftUI macros and XCTest need a full Xcode toolchain; the Command Line Tools
# alone fail to build. Use Xcode.app when xcode-select points at the CLT.
if [ -z "${DEVELOPER_DIR:-}" ] && [[ "$(xcode-select -p 2>/dev/null)" == *CommandLineTools* ]] \
   && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

echo "Building release…"
swift build -c release

echo "Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/$BIN_NAME" "$APP/Contents/MacOS/$BIN_NAME"
# Strip symbol/debug tables (~9MB of __LINKEDIT) — cuts the binary ~13MB→~5MB.
# Safe: Swift runtime metadata lives in __TEXT/__DATA, not the symbol table; the
# whole bundle is re-signed below.
strip -rSTx "$APP/Contents/MacOS/$BIN_NAME" 2>/dev/null || true
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Bundle the m1ddc helper (DDC backlight control) if available, so the
# "turn screen off / dim backlight" feature works without a separate install.
for M in /opt/homebrew/bin/m1ddc /usr/local/bin/m1ddc "$(command -v m1ddc 2>/dev/null)"; do
  [ -x "$M" ] && { cp "$M" "$APP/Contents/Resources/m1ddc"; break; }
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Xeneon Toolbox</string>
    <key>CFBundleDisplayName</key><string>Xeneon Toolbox</string>
    <key>CFBundleIdentifier</key><string>com.shadowhusky.xeneon-toolbox</string>
    <key>CFBundleExecutable</key><string>$BIN_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.19.0</string>
    <key>CFBundleVersion</key><string>22</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <!-- No Dock icon: the app lives on the Edge and in the menu bar. -->
    <key>LSUIElement</key><true/>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <!-- Allow plain-HTTP connections to user-configured local model servers
         (LM Studio / Ollama on localhost or a LAN IP). ATS otherwise blocks
         non-HTTPS to anything but localhost. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
    <key>NSLocalNetworkUsageDescription</key><string>Xeneon Toolbox connects to AI model servers (such as LM Studio or Ollama) running on your local network.</string>
    <key>NSAudioCaptureUsageDescription</key><string>Xeneon Toolbox listens to the sound your Mac is playing to set each app's volume and to write live captions. Audio never leaves your Mac.</string>
    <key>NSMicrophoneUsageDescription</key><string>Xeneon Toolbox uses the microphone for voice commands to the assistant.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>Xeneon Toolbox transcribes your voice on-device to send commands to the assistant.</string>
    <key>NSLocationUsageDescription</key><string>Xeneon Toolbox uses your approximate location to show local weather on the dashboard and ambient screen.</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>Xeneon Toolbox uses your approximate location to show local weather and nearby Wi-Fi network names.</string>
    <key>NSAppleEventsUsageDescription</key><string>Xeneon Toolbox controls Music/Spotify playback, system volume, and appearance, and reads your unread mail from Apple Mail, via Apple Events.</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>Xeneon Toolbox lists your paired Bluetooth devices so you can connect or disconnect them from the Control Centre.</string>
    <key>NSCalendarsUsageDescription</key><string>Xeneon Toolbox shows your next calendar event on the ambient screen.</string>
    <key>NSCalendarsFullAccessUsageDescription</key><string>Xeneon Toolbox shows your next calendar event on the ambient screen.</string>
</dict>
</plist>
PLIST

# Sign with a real identity so TCC (Input Monitoring / Accessibility) grants
# survive rebuilds. TCC matches the app by its designated requirement: with a
# certificate it is "bundle id + certificate", the same on every build. An
# ad-hoc signature (-) only has the cdhash, which changes on every build, so
# macOS treats each build as a new app and drops the grants.
#
# LOCAL_SIGN_IDENTITY picks the identity (name or SHA-1 from
# `security find-identity -v -p codesigning`); "-" forces ad-hoc. When unset,
# the first "Apple Development" identity is used, then "Developer ID Application".
# Release builds are re-signed by notarize-release.sh, so this only matters locally.
pick_identity() {
  local ids
  ids="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for KIND in "Apple Development" "Developer ID Application"; do
    # Use the SHA-1: several certificates often share the same name.
    local sha
    sha="$(printf '%s\n' "$ids" | awk -v k="\"$KIND" 'index($0, k) && !found++ { print $2 }')"
    [ -n "$sha" ] && { echo "$sha"; return; }
  done
}
IDENTITY="${LOCAL_SIGN_IDENTITY:-$(pick_identity)}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="-"
  echo "⚠️  No code-signing identity found: signing ad-hoc." >&2
  echo "⚠️  macOS will ask again for Input Monitoring + Accessibility after every build." >&2
  echo "⚠️  Fix: sign in to Xcode with an Apple ID (Settings → Accounts → Manage" >&2
  echo "⚠️  Certificates → Apple Development), or set LOCAL_SIGN_IDENTITY." >&2
elif [ "$IDENTITY" = "-" ]; then
  echo "⚠️  LOCAL_SIGN_IDENTITY=- : signing ad-hoc, TCC grants will not survive rebuilds." >&2
fi
# Sign inner code (the bundled m1ddc helper) before the outer bundle.
if [ -f "$APP/Contents/Resources/m1ddc" ]; then
  codesign --force --sign "$IDENTITY" "$APP/Contents/Resources/m1ddc"
fi
codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
AUTHORITY="$(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ && !found++ { print $2 }')"
echo "Signed with: ${AUTHORITY:-ad-hoc}"
echo "  $(codesign -d -r- "$APP" 2>&1 | grep 'designated =>' | sed 's/^# //')"

echo "Built $APP"
echo "Move it to /Applications, then grant Input Monitoring + Accessibility in"
echo "System Settings → Privacy & Security so the embedded touch driver can run."
