#!/usr/bin/env bash
# Build both macOS architectures into an isolated app bundle.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mode="${1:-}"
case "$mode" in
  --preview) signing=(-s -); suffix=-preview ;;
  --notarized)
    : "${QUOTATURTLES_SIGN_IDENTITY:?Set your Developer ID Application identity}"
    : "${QUOTATURTLES_NOTARY_PROFILE:?Set your notarytool keychain profile}"
    signing=(-s "$QUOTATURTLES_SIGN_IDENTITY" --options runtime --timestamp)
    suffix=""
    ;;
  *) echo "Usage: $0 --preview | --notarized" >&2; exit 2 ;;
esac
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' packaging/Info.plist)
mkdir -p dist
scratch=$(mktemp -d /tmp/quotaturtles-release.XXXXXXXX)
trap 'rm -rf "$scratch"' EXIT
app="$scratch/QuotaTurtles.app"
saver="$app/Contents/Resources/QuotaTurtles.saver"
mkdir -p "$app/Contents/MacOS" "$saver/Contents/MacOS"
cp packaging/Info.plist "$app/Contents/Info.plist"
cp packaging/ScreenSaverInfo.plist "$saver/Contents/Info.plist"
cp scripts/quotaturtles-event "$app/Contents/Resources/"
for arch in arm64 x86_64; do
  triple="$arch-apple-macosx14.0"
  build_args=(--scratch-path "$scratch/build-$arch" -c release --triple "$triple"
              -Xswiftc -file-prefix-map -Xswiftc "$root=QuotaTurtles"
              -Xswiftc -debug-prefix-map -Xswiftc "$root=QuotaTurtles")
  swift build "${build_args[@]}" --product QuotaTurtles
  bin=$(swift build "${build_args[@]}" --show-bin-path)
  cp "$bin/QuotaTurtles" "$scratch/app-$arch"
  swiftc -O -target "$triple" -file-prefix-map "$root=QuotaTurtles" \
    -module-name QuotaTurtlesScreenSaver -emit-library -Xlinker -bundle \
    -framework AppKit -framework Foundation -framework ScreenSaver \
    Sources/QuotaTurtlesScreenSaver/QuotaTurtlesScreenSaverView.swift -o "$scratch/saver-$arch"
  strip -S "$scratch/app-$arch" "$scratch/saver-$arch"
done
for kind in app saver; do
  if [[ "$kind" == app ]]; then bundle="$app"; else bundle="$saver"; fi
  lipo -create "$scratch/$kind-arm64" "$scratch/$kind-x86_64" -output "$bundle/Contents/MacOS/QuotaTurtles"
  lipo "$bundle/Contents/MacOS/QuotaTurtles" -verify_arch arm64 x86_64
done
codesign -f "${signing[@]}" "$saver"
codesign -f "${signing[@]}" "$app"
codesign --verify --deep --strict "$app"
archive="$scratch/release.zip"
ditto -c -k --norsrc --keepParent "$app" "$archive"
if [[ "$mode" == --notarized ]]; then
  codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null
  xcrun notarytool submit "$archive" --keychain-profile "$QUOTATURTLES_NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute "$app"
  rm "$archive"
  ditto -c -k --norsrc --keepParent "$app" "$archive"
fi
name="QuotaTurtles-$version-macOS-universal$suffix.zip"
mv "$archive" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
echo "dist/$name"
