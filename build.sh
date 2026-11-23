#!/bin/bash
# Bygger "Mac as Gateway.app" og en DMG. Krever macOS med Xcode eller Command Line Tools.
#
#   ./build.sh [versjon] [byggnummer]
#
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-0.1.0}"
BUILD="${2:-1}"
NAME="Mac as Gateway"
EXE="MacAsGateway"
MIN_MACOS="13.0"
OUT="build"
APP="$OUT/$NAME.app"

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 1. Kompiler for Apple Silicon og Intel, og slå sammen til én universell binær
SDK=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
  echo "Kompilerer for $arch …"
  xcrun --sdk macosx swiftc -O -sdk "$SDK" \
    -target "$arch-apple-macos$MIN_MACOS" \
    -parse-as-library \
    -o "$OUT/$EXE-$arch" \
    App/Sources/*.swift
done
lipo -create -output "$APP/Contents/MacOS/$EXE" "$OUT/$EXE-arm64" "$OUT/$EXE-x86_64"

# 2. Info.plist med versjon
cp App/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD" \
  "$APP/Contents/Info.plist"

# 3. Scriptet som gjør selve jobben
install -m 755 scripts/vpn-gateway.sh "$APP/Contents/Resources/vpn-gateway.sh"

# 4. Ikon
ICONSET="$OUT/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" App/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) App/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# 5. Ad hoc-signering (ikke notarisert; se README for første oppstart)
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

# 6. DMG med snarvei til Programmer
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$OUT/MacAsGateway.dmg" >/dev/null

echo "Ferdig:"
echo "  $APP"
echo "  $OUT/MacAsGateway.dmg"
