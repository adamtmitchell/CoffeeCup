#!/bin/zsh
# Builds CoffeeCup.app with the Command Line Tools (no Xcode project needed).
# Usage: ./build.sh            -> build/CoffeeCup.app (universal: arm64 + x86_64)
#        ./build.sh install    -> also copies to /Applications and launches it
#        ./build.sh dist       -> also creates build/CoffeeCup.zip for a release
set -euo pipefail

cd "${0:a:h}"
APP="build/CoffeeCup.app"
BIN="$APP/Contents/MacOS/CoffeeCup"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for arch in arm64 x86_64; do
  swiftc -O \
    -target "$arch-apple-macos13.0" \
    -framework AppKit -framework IOKit -framework ServiceManagement -framework CoreWLAN -framework CoreLocation \
    -o "build/CoffeeCup-$arch" \
    Sources/*.swift
done
lipo -create -output "$BIN" build/CoffeeCup-arm64 build/CoffeeCup-x86_64
rm build/CoffeeCup-arm64 build/CoffeeCup-x86_64

cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sign with a stable certificate so macOS keeps permissions (Location, Keychain)
# across rebuilds and self-updates; an ad-hoc signature changes with every build.
# The updater only accepts updates signed with the same certificate.
SIGN_ID="${CODESIGN_IDENTITY:-AdamTM Code Signing}"
if security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
  codesign --force --sign "$SIGN_ID" "$APP"
else
  echo "warning: signing identity '$SIGN_ID' not found; signing ad hoc (permissions reset on update)" >&2
  codesign --force --sign - "$APP"
fi
echo "Built $APP ($(lipo -archs "$BIN"))"

case "${1:-}" in
  install)
    pkill -x CoffeeCup 2>/dev/null || true
    rm -rf /Applications/CoffeeCup.app
    cp -R "$APP" /Applications/
    open /Applications/CoffeeCup.app
    echo "Installed to /Applications and launched"
    ;;
  dist)
    ditto -c -k --keepParent "$APP" build/CoffeeCup.zip
    echo "Created build/CoffeeCup.zip"
    ;;
esac
