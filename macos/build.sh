#!/bin/zsh
# Builds Contrail.app for Apple silicon, signs it, and installs it to /Applications,
# quitting a running copy first.
#   macos/build.sh               build, install and open
#   macos/build.sh --no-install  build only (macos/build/Contrail.app)
set -e
DIR="${0:A:h}"
BUNDLE_ID="io.ruiying.Contrail"
APP="$DIR/build/Contrail.app"
DEST="/Applications/Contrail.app"
DEPS="$DIR/../deps"

"$DEPS/fetch.sh" macos

echo "Compiling…"
rm -rf "$APP" "$DIR/build/obj"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/acl" "$APP/Contents/Resources/geo"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  "$DIR"/Sources/*.swift -o "$APP/Contents/MacOS/Contrail"

# Helpers sit next to the app's executable, so they are signed and launched as part of the app.
cp "$DEPS/build/macos/sslocal" "$DEPS/build/macos/v2ray-plugin" "$DEPS/build/macos/xray" "$APP/Contents/MacOS/"
cp "$DEPS"/build/acl/*.acl "$APP/Contents/Resources/acl/"
cp "$DEPS"/build/geo/*.dat "$APP/Contents/Resources/geo/"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
cp "$DIR/Contrail.icns" "$APP/Contents/Resources/Contrail.icns"
# The build number is 100 plus the number of commits, so it only goes up, the same commit always gets the same
# one, and it stays above the build numbers of earlier releases.
BUILD=$((100 + $(git -C "$DIR/.." rev-list --count HEAD 2>/dev/null || echo 0)))
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleVersion $BUILD" \
  -c "Add :ShadowsocksRustVersion string $(cat "$DEPS/build/ss-version")" \
  -c "Add :V2RayPluginVersion string $(cat "$DEPS/build/v2ray-plugin-version")" \
  -c "Add :XrayVersion string $(cat "$DEPS/build/xray-version")" \
  "$APP/Contents/Info.plist"

# Sign with a stable identity so Keychain access survives rebuilds (an ad-hoc signature changes
# every build, and macOS then asks again for each saved password). Developer ID comes first, the same
# identity release builds use (package.sh), so switching between local and release builds doesn't
# trigger Keychain prompts either. Local builds skip the secure timestamp and notarization: those are
# only needed for release, and the timestamp would add a network round trip per binary.
CERTS=$(security find-identity -v -p codesigning)
IDENTITY=$(sed -nE 's/.*"(Developer ID Application: [^"]+)".*/\1/p' <<< "$CERTS" | head -1)
[[ -n "$IDENTITY" ]] || IDENTITY=$(sed -nE 's/.*"(Apple Development: [^"]+)".*/\1/p' <<< "$CERTS" | head -1)
[[ -n "$IDENTITY" ]] || IDENTITY="-"
for helper in sslocal v2ray-plugin xray; do
  codesign --force --options runtime --timestamp=none --identifier "$BUNDLE_ID.$helper" --sign "$IDENTITY" "$APP/Contents/MacOS/$helper"
done
codesign --force --options runtime --timestamp=none --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$APP"
if [[ "$IDENTITY" == "-" ]]; then
  echo "No Developer ID or Apple Development certificate found; ad-hoc signed (macOS will ask again for Keychain access after each rebuild)."
else
  echo "Signed with $IDENTITY"
fi

[[ "$1" == "--no-install" ]] && { echo "Built $APP"; exit 0; }

# Quit a running copy; it stops the engine and clears the system proxy on the way out.
if pgrep -xq Contrail; then
  echo "Quitting running Contrail…"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in {1..40}; do pgrep -xq Contrail || break; sleep 0.25; done
fi

rm -rf "$DEST"
cp -R "$APP" "$DEST"
open "$DEST"
echo "Installed $DEST"
echo "Log: ~/Library/Logs/Contrail/contrail.log"
