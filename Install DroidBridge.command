#!/bin/bash
# Build a native application using the macOS SDK already on your Mac.
set -e
cd -- "$(dirname -- "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if [ "$(uname -s)" != "Darwin" ]; then
  echo "The desktop installer is for macOS."
  exit 1
fi
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || ! SWIFTC="$(/usr/bin/xcrun --sdk macosx --find swiftc 2>/dev/null)"; then
  echo "DroidBridge needs Apple's free Command Line Tools to build its .app once."
  echo "Run: xcode-select --install"
  echo "After installation finishes, double-click Install DroidBridge.command again."
  read -r -p "Press Return to close. " _
  exit 1
fi
# Use the SDK selected by Apple's tools, not an inherited iOS SDK or an
# assumed macOS deployment target. The app is compiled for this Mac.
if ! SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" || [ ! -d "$SDK" ]; then
  echo "The installed macOS SDK could not be found. The Apple Command Line Tools may need updating."
  /usr/bin/xcode-select -p || true
  echo "Run: xcode-select --install"
  read -r -p "Press Return to close. " _
  exit 1
fi
export SDKROOT="$SDK"
unset MACOSX_DEPLOYMENT_TARGET
ROOT="$PWD"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/desktop/Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/desktop/Info.plist")"
DEST_DIR="$HOME/Applications"
APP="$DEST_DIR/DroidBridge.app"
mkdir -p "$DEST_DIR"
if pgrep -x DroidBridge >/dev/null 2>&1; then
  echo "Quit the running DroidBridge.app before installing this version."
  read -r -p "Press Return to close. " _
  exit 1
fi
if [ -e "$APP" ]; then
  echo "An existing DroidBridge.app is installed. Quit it first."
  read -r -p "Install v$VERSION (build $BUILD_NUM) and retain the old app as a backup? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) echo "Cancelled."; exit 0;; esac
fi
BUILD="$(mktemp -d "$DEST_DIR/.DroidBridge-build.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
TEMP_APP="$BUILD/DroidBridge.app"
if ! "$ROOT/build.sh" "$TEMP_APP"; then
  echo "The build failed. Nothing was installed."
  read -r -p "Press Return to close. " _
  exit 1
fi
BACKUP=""
if [ -e "$APP" ]; then
  BACKUP="$DEST_DIR/DroidBridge-previous-$(date +%Y%m%d-%H%M%S).app"
  if [ -e "$BACKUP" ]; then BACKUP="$DEST_DIR/DroidBridge-previous-$(date +%Y%m%d-%H%M%S)-$$.app"; fi
  mv "$APP" "$BACKUP"
fi
if ! mv "$TEMP_APP" "$APP"; then
  if [ -n "$BACKUP" ] && [ ! -e "$APP" ]; then mv "$BACKUP" "$APP"; fi
  echo "Installation failed; existing application was retained."
  exit 1
fi
echo "Installed: $APP"
if [ -n "$BACKUP" ]; then echo "Previous app retained: $BACKUP"; fi
echo "Launching DroidBridge…"
open "$APP"
echo "From now on, launch DroidBridge.app from Applications in your home folder."
