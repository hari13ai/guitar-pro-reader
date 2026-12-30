#!/bin/bash
# One-click Mac build: compiles InstPro.app (Release, ad-hoc
# signed, no Apple Developer account needed) and zips it into dist/.
#
# Usage:
#   ./build_app.sh           build + zip
#   ./build_app.sh --open    build + zip + launch the app
set -euo pipefail

cd "$(dirname "$0")"

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "error: xcodebuild not found. Install Xcode from the App Store first." >&2
    echo "错误：未找到 xcodebuild，请先从 App Store 安装 Xcode。" >&2
    exit 1
fi

# Make sure the full Xcode toolchain is selected (not just CLT).
if ! xcodebuild -version >/dev/null 2>&1; then
    echo "error: Xcode toolchain not usable. Run:" >&2
    echo "  sudo xcode-select -s /Applications/Xcode.app" >&2
    exit 1
fi

DERIVED="build/DerivedData"
APP_PATH="$DERIVED/Build/Products/Release/InstPro.app"

echo "==> Building InstPro (Release, macOS, ad-hoc signing)..."
xcodebuild \
    -project GuitarProReader.xcodeproj \
    -scheme GuitarProReader \
    -configuration Release \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY=- \
    DEVELOPMENT_TEAM= \
    build

if [ ! -d "$APP_PATH" ]; then
    echo "error: build finished but $APP_PATH was not produced." >&2
    exit 1
fi

mkdir -p dist
DMG_PATH="dist/InstPro.dmg"
rm -f "$DMG_PATH"
echo "==> Packaging DMG to $DMG_PATH ..."
STAGING=$(mktemp -d)
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname InstPro -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH"
rm -rf "$STAGING"

echo ""
echo "Done / 完成:"
echo "  App: $(pwd)/$APP_PATH"
echo "  DMG: $(pwd)/$DMG_PATH"
echo ""
echo "The app is ad-hoc signed for local use. If macOS blocks the first"
echo "launch, right-click the app and choose Open, or run:"
echo "  xattr -dr com.apple.quarantine \"$APP_PATH\""
echo "本地 ad-hoc 签名；若首次启动被拦，右键点 App 选「打开」即可。"

if [ "${1:-}" = "--open" ]; then
    open "$APP_PATH"
fi
