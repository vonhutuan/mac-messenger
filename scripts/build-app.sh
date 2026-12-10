#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="MacMessenger"
BUILD_CONFIG="${BUILD_CONFIG:-release}"
MIN_MACOS="12.0"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
INSTALL_TO_APPS=false
UNIVERSAL=false
CREATE_ZIP=false
CREATE_DMG=false

for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL_TO_APPS=true
            ;;
        --debug)
            BUILD_CONFIG="debug"
            ;;
        --universal)
            UNIVERSAL=true
            ;;
        --zip)
            CREATE_ZIP=true
            ;;
        --dmg)
            CREATE_DMG=true
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            echo "Usage: $0 [--debug] [--universal] [--zip] [--dmg] [--install]" >&2
            exit 1
            ;;
    esac
done

SWIFT_OPT_FLAG="-O"
if [[ "$BUILD_CONFIG" == "debug" ]]; then
    SWIFT_OPT_FLAG="-Onone -g"
fi

mkdir -p "$ROOT_DIR/.build/$BUILD_CONFIG"
BIN_PATH="$ROOT_DIR/.build/$BUILD_CONFIG/$APP_NAME"

compile_arch() {
    local arch="$1"
    local out="$2"
    echo "==> Compiling $APP_NAME ($BUILD_CONFIG, $arch, macOS ${MIN_MACOS}+)..."
    # shellcheck disable=SC2086
    swiftc $SWIFT_OPT_FLAG \
        -parse-as-library \
        -target "${arch}-apple-macosx${MIN_MACOS}" \
        "$ROOT_DIR"/Sources/MacMessenger/*.swift \
        -framework AppKit \
        -framework WebKit \
        -framework UserNotifications \
        -framework AVFoundation \
        -framework Network \
        -o "$out"
}

if [[ "$UNIVERSAL" == "true" ]]; then
    ARM_BIN="$ROOT_DIR/.build/$BUILD_CONFIG/${APP_NAME}-arm64"
    X86_BIN="$ROOT_DIR/.build/$BUILD_CONFIG/${APP_NAME}-x86_64"
    compile_arch "arm64" "$ARM_BIN"
    compile_arch "x86_64" "$X86_BIN"
    echo "==> Creating universal binary with lipo..."
    lipo -create "$ARM_BIN" "$X86_BIN" -output "$BIN_PATH"
else
    ARCH="$(uname -m)"
    compile_arch "$ARCH" "$BIN_PATH"
fi

echo "==> Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Generate AppIcon.icns directly in Swift
swift "$ROOT_DIR/scripts/generate-icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> Signing bundle (ad-hoc)..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done: $APP_BUNDLE"

ARTIFACT_SUFFIX="universal"
if [[ "$UNIVERSAL" != "true" ]]; then
    ARTIFACT_SUFFIX="$(uname -m)"
fi

if [[ "$CREATE_ZIP" == "true" ]]; then
    ZIP_PATH="$DIST_DIR/${APP_NAME}-${ARTIFACT_SUFFIX}.zip"
    rm -f "$ZIP_PATH"
    echo "==> Creating archive $ZIP_PATH..."
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    echo "==> Archive ready: $ZIP_PATH"
fi

if [[ "$CREATE_DMG" == "true" ]]; then
    DMG_PATH="$DIST_DIR/${APP_NAME}-${ARTIFACT_SUFFIX}.dmg"
    DMG_STAGE="$ROOT_DIR/.build/dmg-stage"
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    cp -R "$APP_BUNDLE" "$DMG_STAGE/$APP_NAME.app"
    ln -s /Applications "$DMG_STAGE/Applications"
    echo "==> Creating disk image $DMG_PATH..."
    hdiutil create \
        -volname "$APP_NAME" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$DMG_PATH"
    rm -rf "$DMG_STAGE"
    echo "==> Disk image ready: $DMG_PATH"
fi

if [[ "$INSTALL_TO_APPS" == "true" ]]; then
    echo "==> Installing to /Applications/$APP_NAME.app..."
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_BUNDLE" "/Applications/$APP_NAME.app"
    echo "==> Installed to /Applications/$APP_NAME.app"
fi
