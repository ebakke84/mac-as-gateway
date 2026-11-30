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

# Versjon og byggnummer må være tall med punktum (CFBundleShortVersionString/CFBundleVersion)
[[ $VERSION =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "Ugyldig versjon: $VERSION" >&2; exit 1; }
[[ $BUILD =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "Ugyldig byggnummer: $BUILD" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 1. Kompiler for Apple Silicon og Intel, og slå sammen til én universell binær
#    (find, så Swift-filer i undermapper også kommer med; bash 3.2 har ikke mapfile)
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find App/Sources -name '*.swift' | sort)
[[ ${#SOURCES[@]} -gt 0 ]] || { echo "Fant ingen Swift-filer i App/Sources" >&2; exit 1; }

SDK=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
  echo "Kompilerer for $arch …"
  xcrun --sdk macosx swiftc -O -sdk "$SDK" \
    -target "$arch-apple-macos$MIN_MACOS" \
    -parse-as-library \
    -o "$OUT/$EXE-$arch" \
    "${SOURCES[@]}"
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

# 5. Ad hoc-signering (ikke notarisert; se README for første oppstart).
#    Appen har bare én binær, og scriptet i Resources forsegles av app-signaturen,
#    så --deep trengs ikke. Får appen hjelpeverktøy senere, signeres de først.
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

# 6. DMG med snarvei til Programmer
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$NAME.app"   # bevarer rettigheter, symlenker og signatur
ln -s /Applications "$STAGE/Applications"
# hdiutil kan av og til feile med «Resource busy» (Spotlight) – prøv inntil 3 ganger
for attempt in 1 2 3; do
  if hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$OUT/MacAsGateway.dmg" >/dev/null; then
    break
  fi
  [[ $attempt -lt 3 ]] || { echo "hdiutil feilet tre ganger" >&2; exit 1; }
  echo "hdiutil feilet, prøver igjen om 5 sekunder …" >&2
  sleep 5
done

# 7. Rydd bort mellomfiler
rm -rf "$OUT/$EXE-arm64" "$OUT/$EXE-x86_64" "$ICONSET" "$STAGE"

echo "Ferdig:"
echo "  $APP"
echo "  $OUT/MacAsGateway.dmg"
