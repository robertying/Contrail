#!/bin/zsh
# Builds both apps and packages them for release:
#   dist/Contrail-macos-vX.Y.Z.zip     Contrail.app (Apple silicon), signed with Developer ID, notarized and stapled
#   dist/Contrail-windows-vX.Y.Z.zip   Contrail.exe (64-bit Windows)
# The version comes from macos/Info.plist and must match windows/Contrail.csproj.
#
# Notarization uses a notarytool keychain profile, "notary" unless NOTARY_PROFILE says otherwise
# (create one with `xcrun notarytool store-credentials`). The local build (macos/build.sh) is signed with
# the same Developer ID; the release copy is re-signed with a secure timestamp, as notarization requires.
set -e
DIR="${0:A:h}"
cd "$DIR"
BUNDLE_ID="io.ruiying.Contrail"
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" macos/Info.plist)
WIN_VERSION=$(sed -nE 's#.*<Version>([^<]+)</Version>.*#\1#p' windows/Contrail.csproj)
if [[ "$VERSION" != "$WIN_VERSION" ]]; then
  echo "Version mismatch: macos/Info.plist has $VERSION, windows/Contrail.csproj has $WIN_VERSION" >&2
  exit 1
fi

IDENTITY=$(security find-identity -v -p codesigning | sed -nE 's/.*"(Developer ID Application: [^"]+)".*/\1/p' | head -1)
[[ -n "$IDENTITY" ]] || { echo "No Developer ID Application certificate found in the keychain." >&2; exit 1; }

macos/build.sh --no-install
# Same rule lists and geo data in both packages.
KEEP_RULES=1 windows/build.sh

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
APP="$TMP/Contrail.app"
ditto macos/build/Contrail.app "$APP"

echo "Signing with $IDENTITY…"
for helper in sslocal v2ray-plugin xray; do
  codesign --force --options runtime --timestamp --identifier "$BUNDLE_ID.$helper" --sign "$IDENTITY" "$APP/Contents/MacOS/$helper"
done
codesign --force --options runtime --timestamp --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "Notarizing (usually a few minutes)…"
ditto -c -k --keepParent "$APP" "$TMP/upload.zip"
xcrun notarytool submit "$TMP/upload.zip" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$TMP/result.json"
ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$TMP/result.json")
STATUS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$TMP/result.json")
if [[ "$STATUS" != "Accepted" ]]; then
  echo "Notarization $STATUS (submission $ID). Apple's log:" >&2
  xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" >&2
  exit 1
fi
xcrun stapler staple "$APP"
spctl --assess --type execute -vv "$APP"

mkdir -p dist
MAC_ZIP="dist/Contrail-macos-v$VERSION.zip"
WIN_ZIP="dist/Contrail-windows-v$VERSION.zip"
rm -f "$MAC_ZIP" "$WIN_ZIP"
# ditto keeps the app bundle's code signatures, stapled ticket and metadata intact.
ditto -c -k --keepParent "$APP" "$MAC_ZIP"
(cd windows/build && zip -q -X "$DIR/$WIN_ZIP" Contrail.exe)

echo
for f in "$MAC_ZIP" "$WIN_ZIP"; do
  printf '%5.1f MB  %s  %s\n' "$(( $(stat -f%z "$f") / 1e6 ))" "$(shasum -a 256 "$f" | cut -d' ' -f1)" "$f"
done
