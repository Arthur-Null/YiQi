#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/macos/signing.sh"
B="$ROOT/build/macos"
VERSION=$(cat "$ROOT/VERSION")

rm -rf "$B/scripts" "$B/root" "$B/yiqi.pkg" && mkdir -p "$B/root/Applications" "$B/root/Library/Application Support/YiQi"
"$ROOT/macos/inputmethod/build.sh" >/dev/null
# C1: 输入法本体先装到一炁自己的目录，由安装脚本复制到系统输入法目录，避免系统安装程序替换同名程序时另放位置
cp -R "$B/inputmethod/YiQiInput.app" "$B/root/Library/Application Support/YiQi/"

APP="$B/root/Applications/YiQi.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# ADR-003: Link the same extension-safe package used by iOS.
CORE="$ROOT/shared/YiQiCore"
swift build --package-path "$CORE" --scratch-path "$B/core" -c release
CORE_BIN="$(swift build --package-path "$CORE" --scratch-path "$B/core" -c release --show-bin-path)"
swiftc -O -warnings-as-errors -target arm64-apple-macos13 \
  -I "$CORE_BIN" -I "$CORE_BIN/Modules" -L "$CORE_BIN" -lYiQiCore \
  "$ROOT/macos/Installer/PackageVerifier.swift" -o "$APP/Contents/MacOS/YiQi" "$ROOT"/macos/Sources/*.swift
cp "$B/YiQi.icns" "$APP/Contents/Resources/YiQi.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>im.yiqi.app</string>
<key>CFBundleName</key><string>YiQi</string>
<key>CFBundleDisplayName</key><string>一炁输入法</string>
<key>CFBundleExecutable</key><string>YiQi</string>
<key>CFBundleIconFile</key><string>YiQi</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
TOOLS="$ROOT/macos/Installer"
mkdir -p "$B/scripts" "$APP/Contents/Helpers"
cp "$ROOT"/macos/pkg-scripts/{preinstall,postinstall} "$TOOLS/session.sh" "$B/scripts/"
FLAGS=(-O -parse-as-library -warnings-as-errors -target arm64-apple-macos13)
if [[ "$YIQI_SIGNING" = adhoc ]]; then FLAGS+=(-D ADHOC); fi
for tool in InputMethodInstaller TISHelper; do
  swiftc "${FLAGS[@]}" "$TOOLS/$tool.swift" -o "$B/scripts/$tool"
  sign_code "$B/scripts/$tool"
done
HELPER="$APP/Contents/Helpers/YiQiUpdateHelper"
swiftc "${FLAGS[@]}" -I "$CORE_BIN" -I "$CORE_BIN/Modules" -L "$CORE_BIN" -lYiQiCore \
  "$TOOLS/PackageVerifier.swift" "$TOOLS/UpdateHelper.swift" -o "$HELPER"
sign_code "$HELPER" --identifier im.yiqi.app.update-helper
sign_code "$APP"
chmod -R go-w "$B/root"

# C1: 两个程序都必须装到固定位置，不能被安装程序「搬到」别处已有的同名副本上
pkgbuild --analyze --root "$B/root" "$B/components.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$B/components.plist"
plutil -replace 1.BundleIsRelocatable -bool NO "$B/components.plist"
pkgbuild --quiet --root "$B/root" --component-plist "$B/components.plist" --install-location / \
  --identifier im.yiqi.app --version "$VERSION" --scripts "$B/scripts" "$B/yiqi.pkg"
mkdir -p "$ROOT/dist"
build_product "$ROOT/macos/Distribution.xml" "$B" "$B/YiQi-macOS.pkg"
mv "$B/YiQi-macOS.pkg" "$ROOT/dist/YiQi-macOS.pkg"
echo "$ROOT/dist/YiQi-macOS.pkg"
