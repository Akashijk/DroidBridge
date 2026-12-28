#!/bin/bash
# Build and sign a standalone app bundle using the installed macOS SDK.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
APP="${1:-$ROOT/build/DroidBridge.app}"
case "$APP" in /*) ;; *) APP="$PWD/$APP";; esac
# Strip trailing slashes while preserving root "/".
while [ "$APP" != "/" ] && [ "${APP%/}" != "$APP" ]; do
  APP="${APP%/}"
done

if [ "$(uname -s)" != Darwin ]; then
  echo "DroidBridge builds require macOS." >&2
  exit 1
fi

EXPECTED_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ROOT/desktop/Info.plist")"
EXPECTED_EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$ROOT/desktop/Info.plist")"

# Validate destination path and prove ownership before replacing any existing item (REM-12).
validate_destination() {
  local target="$1"
  local base
  base="$(basename -- "$target")"

  if [ -z "$target" ] || [ "$target" = "/" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
    echo "Refusing unsafe build destination: $target" >&2
    exit 1
  fi
  case "$base" in
    *.app) ;;
    *)
      echo "Refusing build destination without .app bundle extension: $target" >&2
      exit 1
      ;;
  esac
  if [ -L "$target" ]; then
    echo "Refusing symlink build destination: $target" >&2
    exit 1
  fi
  if [ -e "$target" ]; then
    if [ ! -d "$target" ]; then
      echo "Refusing non-directory build destination: $target" >&2
      exit 1
    fi
    if [ ! -d "$target/Contents" ] || [ -L "$target/Contents" ]; then
      echo "Refusing to overwrite directory that is not a valid DroidBridge app bundle: $target" >&2
      exit 1
    fi
    if [ ! -f "$target/Contents/Info.plist" ] || [ -L "$target/Contents/Info.plist" ]; then
      echo "Refusing to overwrite bundle missing regular Contents/Info.plist: $target" >&2
      exit 1
    fi
    if [ ! -f "$target/Contents/MacOS/$EXPECTED_EXECUTABLE" ] || [ -L "$target/Contents/MacOS/$EXPECTED_EXECUTABLE" ]; then
      echo "Refusing to overwrite bundle missing DroidBridge executable: $target" >&2
      exit 1
    fi
    local existing_id existing_exec
    existing_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist" 2>/dev/null || true)"
    existing_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$target/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$existing_id" != "$EXPECTED_BUNDLE_ID" ] || [ "$existing_exec" != "$EXPECTED_EXECUTABLE" ]; then
      echo "Refusing to overwrite unrelated app bundle ($existing_id) at: $target" >&2
      exit 1
    fi
    # Reject any unexpected top-level entries beside Contents so populated folders cannot be wiped.
    local entry
    while IFS= read -r -d '' entry; do
      local name
      name="$(basename -- "$entry")"
      if [ "$name" != "Contents" ]; then
        echo "Refusing to overwrite directory containing unexpected top-level item '$name': $target" >&2
        exit 1
      fi
    done < <(find "$target" -mindepth 1 -maxdepth 1 -print0)
  fi
}

validate_destination "$APP"

APP_PARENT="$(dirname -- "$APP")"
if [ -L "$APP_PARENT" ]; then
  APP_PARENT_REAL="$(cd -- "$APP_PARENT" 2>/dev/null && pwd -P || true)"
  if [ -z "$APP_PARENT_REAL" ]; then
    echo "Refusing build destination under broken symlink parent: $APP_PARENT" >&2
    exit 1
  fi
fi

SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
SWIFTC="$(/usr/bin/xcrun --sdk macosx --find swiftc)"
export SDKROOT="$SDK"
unset MACOSX_DEPLOYMENT_TARGET
mkdir -p "$APP_PARENT"
BUILD="$(mktemp -d "$APP_PARENT/.DroidBridge-build.XXXXXX")"
BACKUP_DIR=""
BACKUP_APP=""
PUBLISHED=0

cleanup() {
  local rc=$?
  if [ "$PUBLISHED" -eq 0 ] && [ -n "$BACKUP_APP" ] && [ -e "$BACKUP_APP" ]; then
    if [ ! -e "$APP" ] && [ ! -L "$APP" ] && mv -n "$BACKUP_APP" "$APP" 2>/dev/null; then
      rmdir "$BACKUP_DIR" 2>/dev/null || true
    else
      echo "Previous DroidBridge bundle retained for recovery at: $BACKUP_APP" >&2
    fi
  elif [ "$PUBLISHED" -eq 1 ] && [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
    rm -rf "$BACKUP_DIR"
  fi
  rm -rf "$BUILD"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TEMP_APP="$BUILD/DroidBridge.app"
mkdir -p "$TEMP_APP/Contents/MacOS" "$TEMP_APP/Contents/Resources"
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/desktop/Info.plist")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/desktop/Info.plist")"
echo "Building DroidBridge $VERSION (universal, macOS $MIN_MACOS+)…"
echo "Swift compiler: $SWIFTC"
echo "macOS SDK: $SDK"
for arch in arm64 x86_64; do
  "$SWIFTC" -sdk "$SDK" -target "$arch-apple-macosx$MIN_MACOS" \
    -module-cache-path "$BUILD/ModuleCache/$arch" -swift-version 5 -O \
    -framework Cocoa -framework Quartz "$ROOT/desktop/DroidBridge.swift" "$ROOT/desktop/FinderServiceInstallation.swift" "$ROOT/desktop/FinderDestinationWindow.swift" "$ROOT/desktop/NativeAPI.swift" "$ROOT/desktop/ADBSyncClient.swift" "$ROOT/desktop/NativeEngine.swift" "$ROOT/desktop/NativeADBManager.swift" "$ROOT/desktop/NativeTransfer.swift" "$ROOT/desktop/NativeTransferCoordinator.swift" "$ROOT/desktop/NativeJournal.swift" "$ROOT/desktop/NativeRouter.swift" "$ROOT/desktop/NativeFilePane.swift" "$ROOT/desktop/NativeMainController.swift" "$ROOT/desktop/NativeDialogs.swift" \
    -o "$BUILD/DroidBridge-$arch"
done
/usr/bin/lipo -create "$BUILD/DroidBridge-arm64" "$BUILD/DroidBridge-x86_64" \
  -output "$TEMP_APP/Contents/MacOS/DroidBridge"
ARCHS="$(/usr/bin/lipo -archs "$TEMP_APP/Contents/MacOS/DroidBridge")"
case "$ARCHS" in "x86_64 arm64"|"arm64 x86_64") ;; *) echo "Unexpected architectures: $ARCHS" >&2; exit 1;; esac
# Store the signed Finder service as an archive so Launch Services discovers it
# only after an explicit user installation into ~/Library/Services.
SERVICE="$BUILD/DroidBridge.service"
mkdir -p "$SERVICE/Contents/MacOS"
for arch in arm64 x86_64; do
  "$SWIFTC" -sdk "$SDK" -target "$arch-apple-macosx$MIN_MACOS" \
    -module-cache-path "$BUILD/ModuleCache/$arch" -swift-version 5 -O \
    -framework Cocoa "$ROOT/desktop/FinderServices.swift" -o "$BUILD/FinderServices-$arch"
done
/usr/bin/lipo -create "$BUILD/FinderServices-arm64" "$BUILD/FinderServices-x86_64" \
  -output "$SERVICE/Contents/MacOS/DroidBridgeFinderServices"
cp -X "$ROOT/desktop/FinderServices.plist" "$SERVICE/Contents/Info.plist"
codesign --force --sign - "$SERVICE"
codesign --verify --deep --strict "$SERVICE"
/usr/bin/ditto -c -k --keepParent "$SERVICE" "$TEMP_APP/Contents/Resources/FinderServices.zip"
cp -X "$ROOT/desktop/Info.plist" "$TEMP_APP/Contents/Info.plist"
cp -X "$ROOT/desktop/DroidBridge.icns" "$ROOT/desktop/Assets.car" "$ROOT/desktop/InstallHomebrewAndADB.command" "$ROOT/desktop/Assets/mascot.png" "$ROOT/desktop/Assets/banner.png" "$TEMP_APP/Contents/Resources/"
chmod +x "$TEMP_APP/Contents/Resources/InstallHomebrewAndADB.command"
# Pure native Swift universal build: no bundled Python runtime required.
# The dash requests an ad-hoc signature; this never selects a keychain identity.
codesign --force --sign - "$TEMP_APP"
codesign --verify --deep --strict "$TEMP_APP"

# Re-verify destination ownership immediately before publication (REM-12).
validate_destination "$APP"

# Move verified previous bundle into a dedicated recoverable backup directory outside $BUILD.
if [ -e "$APP" ]; then
  BACKUP_DIR="$(mktemp -d "$APP_PARENT/.DroidBridge-backup.XXXXXX")"
  BACKUP_APP="$BACKUP_DIR/previous.app"
  mv -n "$APP" "$BACKUP_APP"
  if [ -e "$APP" ] || [ ! -d "$BACKUP_APP" ]; then
    echo "Could not safely stage previous bundle before publication." >&2
    exit 1
  fi
fi

if [ "${DROIDBRIDGE_TEST_FAIL_PUBLISH:-0}" = "1" ]; then
  echo "Injected publication failure for safety test." >&2
  exit 1
fi

if [ -e "$APP" ] || [ -L "$APP" ]; then
  echo "Destination appeared unexpectedly before publication: $APP" >&2
  exit 1
fi

if ! mv -n "$TEMP_APP" "$APP" || [ -e "$TEMP_APP" ] || [ ! -f "$APP/Contents/MacOS/$EXPECTED_EXECUTABLE" ]; then
  echo "Failed to publish built app bundle to: $APP" >&2
  exit 1
fi

PUBLISHED=1
echo "Built: $APP"
