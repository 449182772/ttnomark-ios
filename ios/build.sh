#!/usr/bin/env bash
#
# 在 macOS 上一键构建 TikTokNoMark
#
#   用法：
#     ./build.sh              → 产出未签名 IPA（给 Sideloadly 签名用）
#     ./build.sh TEAMID       → 带签名构建，产出可直装的 IPA（需要开发者账号）
#     ./build.sh --run        → 直接装到连着的 iPhone 上跑（Xcode 免费 ID 即可）
#
set -euo pipefail
cd "$(dirname "$0")"

PROJ="TikTokNoMark.xcodeproj"
TARGET="TikTokNoMark"
BUILD_DIR="$PWD/build"
APP="$BUILD_DIR/Release-iphoneos/$TARGET.app"
IPA="$PWD/$TARGET-unsigned.ipa"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "✘ 没找到 xcodebuild。先装 Xcode（App Store 免费），再跑："
  echo "  sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

echo "== Xcode =="
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version | sed 's/^/iOS SDK: /'

MODE="${1:-unsigned}"

if [ "$MODE" = "--run" ]; then
  echo ""
  echo "== 装到连着的 iPhone（Xcode 会用你的免费 Apple ID 签名，7 天过期）=="
  echo "   先确认：Xcode → Settings → Accounts 已登录 Apple ID"
  echo "   手机已连接并在「信任此电脑」点了信任"
  open "$PROJ"
  echo ""
  echo "   Xcode 打开后：选中 Target → Signing & Capabilities → Team 选你的 Apple ID"
  echo "   然后上方设备选你的 iPhone → 点 ▶️"
  exit 0
fi

if [ "$MODE" = "unsigned" ]; then
  echo ""
  echo "== 构建未签名 IPA =="
  xcodebuild \
    -project "$PROJ" \
    -target "$TARGET" \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    SYMROOT="$BUILD_DIR" \
    OBJROOT="$PWD/obj" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build
else
  echo ""
  echo "== 带签名构建（Team: $MODE）=="
  xcodebuild \
    -project "$PROJ" \
    -target "$TARGET" \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    SYMROOT="$BUILD_DIR" \
    OBJROOT="$PWD/obj" \
    DEVELOPMENT_TEAM="$MODE" \
    CODE_SIGN_STYLE=Automatic \
    -allowProvisioningUpdates \
    build
fi

if [ ! -d "$APP" ]; then
  echo "✘ 构建结束但没找到 $APP"
  find "$BUILD_DIR" -name "*.app" -maxdepth 3 || true
  exit 1
fi

echo ""
echo "== 打包 =="
rm -rf Payload "$IPA"
mkdir -p Payload
cp -R "$APP" Payload/
rm -rf "Payload/$TARGET.app/_CodeSignature" 2>/dev/null || true
zip -qry "$IPA" Payload
rm -rf Payload

echo "✔ $IPA"
ls -lh "$IPA"
shasum -a 256 "$IPA"
echo ""
echo "下一步：把这个 .ipa 拖进 Sideloadly（Windows/Mac 都行），"
echo "       填你的 Apple ID，选上手机，点 Start。"
