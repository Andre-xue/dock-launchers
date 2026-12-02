#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT="$ROOT/build.noindex/DockLaunchers控制台.app"
xcrun clang -O2 -fobjc-arc -framework Cocoa -framework IOKit -framework QuartzCore -framework Quartz -framework CoreServices -framework QuickLookThumbnailing -framework Photos -framework Vision -framework PDFKit -framework NaturalLanguage -framework Carbon -framework LocalAuthentication -framework Security -framework Speech -framework AVFoundation -framework CoreMedia -framework AudioToolbox -framework ScreenCaptureKit -framework WebKit -arch arm64 -arch x86_64 -o /tmp/docklaunchers_center_ui "$ROOT/src/center_app.m" "$ROOT/src/DLUpdateEngine.m"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp /tmp/docklaunchers_center_ui "$OUT/Contents/MacOS/DockLaunchers"
# 通用分组启动器二进制：嵌入控制台，迁移时用它在新电脑上补建缺失的分组 App
echo "==> 编译分组模板二进制"
mkdir -p "$ROOT/build.noindex"
xcrun clang -O2 -fobjc-arc -framework Cocoa -framework Security -arch arm64 -arch x86_64 -o "$ROOT/build.noindex/group_ui" "$ROOT/src/launcher.m"
mkdir -p "$OUT/Contents/Resources/GroupTemplate"
cp "$ROOT/build.noindex/group_ui" "$OUT/Contents/Resources/GroupTemplate/ui"
cp "$ROOT/build.noindex/group_ui" "$OUT/Contents/Resources/groupui"
cp "$ROOT/resources/icons/控制台.icns" "$OUT/Contents/Resources/AppIcon2.icns"
mkdir -p "$OUT/Contents/Resources/Services"
cp -R "$ROOT/resources/services/"*.workflow "$OUT/Contents/Resources/Services/" 2>/dev/null || true
mkdir -p "$OUT/Contents/Resources/GroupIcons"
for ic in 工作组 聊天组 外网组 影音组 Ai组 Docker组 工具组; do
  cp "$ROOT/resources/icons/$ic.icns" "$OUT/Contents/Resources/GroupIcons/$ic.icns"
done
cp "$ROOT/resources/icons/控制台-menubar.png" "$OUT/Contents/Resources/menubar.png"
PLVER=${PLVER:-$(git -C "$ROOT" describe --tags --abbrev=0 2>/dev/null || true)}
PLVER=${PLVER#v}
PLVER=${PLVER:-1.77.1}
cat > "$OUT/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>DockLaunchers控制台</string>
<key>CFBundleDisplayName</key><string>DockLaunchers控制台</string>
<key>CFBundleIdentifier</key><string>com.docklaunchers.center</string>
<key>CFBundleExecutable</key><string>DockLaunchers</string>
<key>CFBundleIconFile</key><string>AppIcon2</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
  <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>com.docklaunchers.center</string><key>CFBundleURLSchemes</key><array><string>docklaunchers</string></array></dict></array>
<key>UTExportedTypeDeclarations</key><array><dict>
  <key>UTTypeIdentifier</key><string>com.docklaunchers.group</string>
  <key>UTTypeDescription</key><string>DockLaunchers 分组</string>
  <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>dockgroup</string></array></dict>
</dict></array>
<key>CFBundleDocumentTypes</key><array><dict>
  <key>CFBundleTypeName</key><string>DockLaunchers 分组</string>
  <key>CFBundleTypeRole</key><string>Viewer</string>
  <key>LSHandlerRank</key><string>Owner</string>
  <key>LSItemContentTypes</key><array><string>com.docklaunchers.group</string></array>
  <key>CFBundleTypeExtensions</key><array><string>dockgroup</string></array>
</dict></array>
<key>NSAccessibilityUsageDescription</key><string>用于保存和恢复窗口布局。</string>
<key>NSCameraUsageDescription</key>
  <string>录屏时显示前置摄像头画面。</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>把录音和录屏转写为文字。</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>录制屏幕时按需采集麦克风声音。</string>
<key>NSPhotoLibraryUsageDescription</key><string>用于读取照片图库中的照片和视频，仅在本机「文件管理」中展示，不上传、不修改。</string>
<key>NSServices</key>
<array>
  <dict>
    <key>NSMenuItem</key><dict><key>default</key><string>DockLaunchers：添加到文件暂存架</string></dict>
    <key>NSMessage</key><string>addToShelfService</string>
    <key>NSPortName</key><string>DockLaunchers控制台</string>
    <key>NSSendTypes</key><array><string>NSFilenamesPboardType</string><string>public.file-url</string></array>
    <key>NSSendFileTypes</key><array><string>public.item</string><string>public.folder</string><string>public.data</string></array>
  </dict>
</array>
</dict></plist>
PL
sed -i '' "s|<string>0.1</string>|<string>${PLVER}</string>|" "$OUT/Contents/Info.plist"
# Dock 启动器：单图标模式，点击展开全部分组图标（src/dockmode.m），同时拷入控制台 Resources 供迁移补建
echo "==> 编译 Dock 启动器"
xcrun clang -O2 -fobjc-arc -framework Cocoa -arch arm64 -arch x86_64 -o "$ROOT/build.noindex/dockmode" "$ROOT/src/dockmode.m"
WRAP="$ROOT/build.noindex/DockLaunchers.app"
rm -rf "$WRAP"
mkdir -p "$WRAP/Contents/MacOS" "$WRAP/Contents/Resources"
cp "$ROOT/build.noindex/dockmode" "$WRAP/Contents/MacOS/dockmode"
cp "$ROOT/resources/icons/控制台.icns" "$WRAP/Contents/Resources/AppIcon.icns"
cat > "$WRAP/Contents/Info.plist" <<'WL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>DockLaunchers</string>
<key>CFBundleDisplayName</key><string>DockLaunchers</string>
<key>CFBundleIdentifier</key><string>com.docklaunchers.launcher</string>
<key>CFBundleExecutable</key><string>dockmode</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>VER</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
WL
sed -i '' "s|<string>VER</string>|<string>${PLVER}</string>|" "$WRAP/Contents/Info.plist"
codesign --force --deep --sign - "$WRAP" >/dev/null 2>&1 || true
mkdir -p "$OUT/Contents/Resources/WrapperTemplate"
cp -R "$WRAP" "$OUT/Contents/Resources/WrapperTemplate/DockLaunchers.app"
SIGN_ID="DockLaunchers Local Code Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  codesign --force --deep --sign "$SIGN_ID" "$OUT" >/dev/null 2>&1 || codesign --force --deep --sign - "$OUT" >/dev/null 2>&1
else
  codesign --force --deep --sign - "$OUT" >/dev/null 2>&1
fi
echo "built $OUT"
