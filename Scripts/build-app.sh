#!/usr/bin/env bash
# Builds Perch.app into dist/. Usage: [PERCH_ARCHS="arm64 x86_64"] Scripts/build-app.sh [version]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-1.0.0}"
APP="dist/Perch.app"

# Both kinds of Mac by default. PERCH_ARCHS="arm64" (or "x86_64") builds just one,
# in half the time; Scripts/install.sh does that, since it only installs on this Mac.
read -ra ARCHS <<< "${PERCH_ARCHS:-arm64 x86_64}"
SLICES=()
for arch in "${ARCHS[@]}"; do
  echo "==> Building release binary ($arch)"
  swift build -c release --scratch-path ".build/$arch" \
    -Xswiftc -target -Xswiftc "$arch-apple-macos14.0" -Xcc -arch -Xcc "$arch"
  SLICES+=(".build/$arch/release/Perch")
done

BIN="dist/Perch-universal"
mkdir -p dist
lipo -create -output "$BIN" "${SLICES[@]}"
lipo -archs "$BIN"

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Perch"
rm -f "$BIN"

if [ ! -f Resources/Perch.icns ]; then
  echo "==> Generating icon"
  swift Scripts/makeicon.swift Resources >/dev/null
  iconutil -c icns Resources/Perch.iconset -o Resources/Perch.icns
fi
cp Resources/Perch.icns "$APP/Contents/Resources/Perch.icns"
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"

# A stable identity keeps macOS from treating each rebuild as a brand new app,
# which would reset the Accessibility grant every time. Scripts/setup-signing-identity.sh
# creates one; without it we fall back to ad-hoc.
# Preference order: an explicit override, then a real Developer ID (the only
# kind Apple will notarize), then the local self-signed identity, then ad-hoc.
# `|| true` matters: with `set -euo pipefail`, grep finding nothing returns 1
# and would abort the build on any machine without a Developer ID — which is
# every CI runner.
# Not `-v`: that lists only chain-trusted identities, which excludes a
# self-signed certificate and would silently drop us to ad-hoc signing.
DEVELOPER_ID="$(security find-identity -p codesigning 2>/dev/null \
  | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
IDENTITY="${PERCH_SIGN_IDENTITY:-${DEVELOPER_ID:-Perch Dev}}"

# Hardened runtime on every branch: without it, dyld honours
# DYLD_INSERT_LIBRARIES and code injected into Perch would inherit its
# Accessibility, Screen Recording and Calendar grants.
ENT="Resources/Perch.entitlements"
if [ -n "$DEVELOPER_ID" ] && [ "$IDENTITY" = "$DEVELOPER_ID" ]; then
  echo "==> Signing as '$IDENTITY' (hardened runtime, notarizable)"
  codesign --force --deep --options runtime --entitlements "$ENT" --timestamp --sign "$IDENTITY" "$APP"
elif security find-identity -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  echo "==> Signing as '$IDENTITY' (hardened runtime)"
  codesign --force --deep --options runtime --entitlements "$ENT" --sign "$IDENTITY" "$APP"
else
  echo "==> Signing (ad-hoc, hardened runtime; run Scripts/setup-signing-identity.sh for a stable identity)"
  codesign --force --deep --options runtime --entitlements "$ENT" --sign - "$APP"
fi
SIGNATURE="$(codesign -dv "$APP" 2>&1)"
case "$SIGNATURE" in *flags=*runtime*) ;; *) echo "error: hardened runtime missing" >&2; exit 1 ;; esac

echo "==> Built $APP ($VERSION)"
