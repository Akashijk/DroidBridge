#!/bin/bash
# Produce and verify a local, ad-hoc-signed candidate. No publication.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/desktop/Info.plist")"
APP="$ROOT/build/DroidBridge.app"
DEST="$ROOT/dist"
mkdir -p "$DEST"
"$ROOT/build.sh"
STAGING="$(mktemp -d "$DEST/.package.XXXXXX")"
MOUNT="$STAGING/mounted"
cleanup() {
  if /sbin/mount | /usr/bin/grep -F " on $MOUNT (" >/dev/null; then
    /usr/bin/hdiutil detach "$MOUNT" || return
  fi
  rm -rf "$STAGING"
}
trap cleanup EXIT
NAME="DroidBridge-$VERSION-candidate-macos-universal.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$STAGING/$NAME"
mkdir "$STAGING/extracted"
/usr/bin/ditto -x -k "$STAGING/$NAME" "$STAGING/extracted"
EXTRACTED="$STAGING/extracted/DroidBridge.app"
/usr/bin/codesign --verify --deep --strict "$EXTRACTED"
/usr/bin/lipo -archs "$EXTRACTED/Contents/MacOS/DroidBridge"
case "$(/usr/bin/otool -L "$EXTRACTED/Contents/MacOS/DroidBridge")" in
  *WebKit*) echo "Unexpected WebKit dependency." >&2; exit 1 ;;
esac
test ! -e "$EXTRACTED/Contents/Resources/backend/web"
test ! -e "$EXTRACTED/Contents/Resources/runtime"
test ! -e "$EXTRACTED/Contents/Resources/backend"
# Validate the separately signed optional service without installing it.
mkdir "$STAGING/service"
/usr/bin/ditto -x -k "$EXTRACTED/Contents/Resources/FinderServices.zip" "$STAGING/service"
SERVICE="$STAGING/service/DroidBridge.service"
/usr/bin/codesign --verify --deep --strict "$SERVICE"
/usr/bin/lipo -verify_arch arm64 "$SERVICE/Contents/MacOS/DroidBridgeFinderServices"
/usr/bin/lipo -verify_arch x86_64 "$SERVICE/Contents/MacOS/DroidBridgeFinderServices"
DMG="DroidBridge-$VERSION-candidate-macos-universal.dmg"
mkdir "$STAGING/disk" "$MOUNT"
/usr/bin/ditto "$APP" "$STAGING/disk/DroidBridge.app"
ln -s /Applications "$STAGING/disk/Applications"
/usr/bin/hdiutil create -volname DroidBridge -srcfolder "$STAGING/disk" -fs HFS+ -format UDZO "$STAGING/$DMG"
/usr/bin/hdiutil verify "$STAGING/$DMG"
/usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$STAGING/$DMG"
test "$(readlink "$MOUNT/Applications")" = /Applications
/usr/bin/codesign --verify --deep --strict "$MOUNT/DroidBridge.app"
/usr/bin/hdiutil detach "$MOUNT"
(
  cd "$STAGING"
  shasum -a 256 "$NAME" > "$NAME.sha256"
  shasum -a 256 "$DMG" > "$DMG.sha256"
)
mv "$STAGING/$NAME" "$STAGING/$NAME.sha256" "$STAGING/$DMG" "$STAGING/$DMG.sha256" "$DEST/"
(cd "$DEST" && shasum -a 256 -c "$NAME.sha256" && shasum -a 256 -c "$DMG.sha256")
echo "Verified local candidates: $DEST/$NAME and $DEST/$DMG"
