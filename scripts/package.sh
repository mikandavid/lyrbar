#!/usr/bin/env bash
# Builds Lyrbar.app, and with --dmg also a disk image for a release.
#   scripts/package.sh [--dmg] [--native] [--disable-sandbox]
#
# --native   build for this Mac's processor only (faster; used by Homebrew)
# SIGN_IDENTITY  a "Developer ID Application" identity; ad hoc if unset
set -euo pipefail
cd "$(dirname "$0")/.."

DMG=0 NATIVE=0 SANDBOX=1
for option in "$@"; do
  case "$option" in
    --dmg) DMG=1 ;;
    --native) NATIVE=1 ;;
    --disable-sandbox) SANDBOX=0 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done

VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
ARGS=(-c release)
if [ "$NATIVE" = 0 ]; then ARGS+=(--arch arm64 --arch x86_64); fi
if [ "$SANDBOX" = 0 ]; then ARGS+=(--disable-sandbox); fi

swift build "${ARGS[@]}"
BINARY="$(swift build "${ARGS[@]}" --show-bin-path)/lyrbar"

APP=dist/Lyrbar.app
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/lyrbar"
cp Support/Lyrbar.icns "$APP/Contents/Resources/"
cp LICENSE "$APP/Contents/Resources/"
cp Support/Fonts/OFL.txt "$APP/Contents/Resources/FunnelDisplay-LICENSE.txt"
PLIST="$APP/Contents/Info.plist"
cp Support/Info.plist "$PLIST"
plutil -insert CFBundleIdentifier -string com.lyrbar.app "$PLIST"
plutil -insert CFBundleDisplayName -string Lyrbar "$PLIST"
plutil -insert CFBundleExecutable -string lyrbar "$PLIST"
plutil -insert CFBundleIconFile -string Lyrbar "$PLIST"
plutil -insert CFBundlePackageType -string APPL "$PLIST"
plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$PLIST"
plutil -insert CFBundleDevelopmentRegion -string en "$PLIST"
plutil -insert CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -insert CFBundleVersion -string "$BUILD" "$PLIST"
plutil -insert LSMinimumSystemVersion -string 13.0 "$PLIST"
plutil -insert LSUIElement -bool true "$PLIST"
plutil -insert LSApplicationCategoryType -string public.app-category.music "$PLIST"
plutil -insert NSHumanReadableCopyright -string "© 2026 David Mikan. MIT License." "$PLIST"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION, $(lipo -archs "$APP/Contents/MacOS/lyrbar"))"

if [ "$DMG" = 1 ]; then
  STAGE="$(mktemp -d)"
  trap 'rm -rf "$STAGE"' EXIT
  ditto "$APP" "$STAGE/Lyrbar.app"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -quiet -volname "Lyrbar" -srcfolder "$STAGE" -format UDZO "dist/Lyrbar-$VERSION.dmg"
  (cd dist && shasum -a 256 "Lyrbar-$VERSION.dmg" > "Lyrbar-$VERSION.dmg.sha256" && cat "Lyrbar-$VERSION.dmg.sha256")
fi
