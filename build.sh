#!/bin/zsh
# Build LiveDesk with Xcode (needed for the Shortcuts/Siri metadata).
#   ./build.sh            build into build/LiveDesk.app
#   ./build.sh --install  also replace ~/Applications/LiveDesk.app and relaunch it
set -e
cd "$(dirname "$0")"
xcodegen generate --quiet
mkdir -p build
if ! xcodebuild -project LiveDesk.xcodeproj -scheme LiveDesk -configuration Release \
     -derivedDataPath build/dd build > build/xcodebuild.log 2>&1; then
  grep -E "error:" build/xcodebuild.log | head -20
  echo "Build failed: see build/xcodebuild.log"
  exit 1
fi
rm -rf build/LiveDesk.app
cp -R build/dd/Build/Products/Release/LiveDesk.app build/LiveDesk.app
RES="build/LiveDesk.app/Contents/Resources"
xcrun swiftc -O -target arm64-apple-macos26.0 -o "$RES/tag_temporal" pipeline/tag_temporal.swift

# Wallpaper extension (ExtensionKit, "com.apple.wallpaper" extension point).
# Its entry point must be NSExtensionMain, which runs the AppExtension below.
EXT="build/LiveDesk.app/Contents/Extensions/LiveDeskWallpaper.appex"
mkdir -p "$EXT/Contents/MacOS"
cp Extension/Info.plist "$EXT/Contents/Info.plist"
xcrun swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos26.0 \
  -Xlinker -e -Xlinker _NSExtensionMain \
  -o "$EXT/Contents/MacOS/LiveDeskWallpaper" Extension/*.swift Shared/*.swift

# Sign with the local Apple Development certificate when there is one.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
[[ -z "$IDENTITY" ]] && IDENTITY="-"
codesign --force --sign "$IDENTITY" --timestamp=none "$RES/tag_temporal"
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements Extension/Wallpaper.entitlements "$EXT"
codesign --force --sign "$IDENTITY" --timestamp=none build/LiveDesk.app
echo "Built build/LiveDesk.app"
if [[ "$1" == "--install" ]]; then
  pkill -f "Applications/LiveDesk.app/Contents/MacOS/LiveDesk" || true
  sleep 1
  rm -rf ~/Applications/LiveDesk.app
  cp -R build/LiveDesk.app ~/Applications/LiveDesk.app
  # Register the installed app so its wallpaper extension is discovered right
  # away, and forget the build copies so they never stand in for it.
  LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  $LSR -u build/LiveDesk.app build/dd/Build/Products/Release/LiveDesk.app 2>/dev/null || true
  $LSR -f -R ~/Applications/LiveDesk.app
  pluginkit -a ~/Applications/LiveDesk.app/Contents/Extensions/LiveDeskWallpaper.appex || true
  open -g ~/Applications/LiveDesk.app
  echo "Installed and relaunched ~/Applications/LiveDesk.app"
fi
