#!/bin/sh
# Builds the app next to this script: sandboxed, hardened runtime. The app's name, its executable and
# its version all come from Info.plist, so renaming the product is a change there only.
#
#   ./build.sh          the app, signed ad hoc (it opens on this Mac only)
#   ./build.sh dmg      the app, plus dist/<name> <version>.dmg
#   ./build.sh store    the app, plus dist/AppIcon.appiconset and a 1024 px icon for an Xcode project
#
# For a signed and notarized build, set these first:
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)"    your signing identity
#   BUNDLE_ID="com.yourname.soundblr"                         your own bundle ID, instead of local.soundblur
#   NOTARY_PROFILE="soundblr"                                 a notarytool keychain profile: notarizes the DMG
set -e
cd "$(dirname "$0")"
NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" Info.plist)
EXEC=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" Info.plist)
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
APP="$NAME.app"
SIGN_ID="${SIGN_ID:--}"

rm -rf build "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/AppIcon.iconset

swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/$EXEC"
cp Info.plist "$APP/Contents/Info.plist"
if [ -n "$BUNDLE_ID" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
fi
cp PrivacyInfo.xcprivacy "$APP/Contents/Resources/PrivacyInfo.xcprivacy"

swift make_icon.swift build/icon.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
  d=$((s * 2))
  sips -z $d $d build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

if [ "$SIGN_ID" = "-" ]; then
  codesign --force --options runtime --entitlements App.entitlements -s - "$APP"
else
  codesign --force --options runtime --timestamp --entitlements App.entitlements -s "$SIGN_ID" "$APP"
fi
echo "Built $(pwd)/$APP"

case "$1" in
dmg)
  DMG="dist/$NAME $VERSION.dmg"
  mkdir -p build/dmg dist
  ditto "$APP" "build/dmg/$APP"
  ln -s /Applications build/dmg/Applications
  rm -f "$DMG"
  hdiutil create -volname "$NAME" -srcfolder build/dmg -ov -format UDZO "$DMG" >/dev/null
  if [ "$SIGN_ID" != "-" ]; then codesign --force --timestamp -s "$SIGN_ID" "$DMG"; fi
  if [ -n "$NOTARY_PROFILE" ]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  fi
  echo "Made $(pwd)/$DMG"
  ;;
store)
  SET="dist/AppIcon.appiconset"
  rm -rf "$SET"
  mkdir -p "$SET"
  cp build/AppIcon.iconset/*.png "$SET/"
  cp build/icon.png dist/icon-1024.png
  cat > "$SET/Contents.json" <<'JSON'
{
  "images" : [
    { "idiom" : "mac", "size" : "16x16", "scale" : "1x", "filename" : "icon_16x16.png" },
    { "idiom" : "mac", "size" : "16x16", "scale" : "2x", "filename" : "icon_16x16@2x.png" },
    { "idiom" : "mac", "size" : "32x32", "scale" : "1x", "filename" : "icon_32x32.png" },
    { "idiom" : "mac", "size" : "32x32", "scale" : "2x", "filename" : "icon_32x32@2x.png" },
    { "idiom" : "mac", "size" : "128x128", "scale" : "1x", "filename" : "icon_128x128.png" },
    { "idiom" : "mac", "size" : "128x128", "scale" : "2x", "filename" : "icon_128x128@2x.png" },
    { "idiom" : "mac", "size" : "256x256", "scale" : "1x", "filename" : "icon_256x256.png" },
    { "idiom" : "mac", "size" : "256x256", "scale" : "2x", "filename" : "icon_256x256@2x.png" },
    { "idiom" : "mac", "size" : "512x512", "scale" : "1x", "filename" : "icon_512x512.png" },
    { "idiom" : "mac", "size" : "512x512", "scale" : "2x", "filename" : "icon_512x512@2x.png" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
  echo "Made $(pwd)/$SET and dist/icon-1024.png"
  ;;
esac
rm -rf build
