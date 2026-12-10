#!/bin/bash
# Xcode Cloud 官方克隆后钩子（ios/ci_scripts/ci_post_clone.sh）：
# 每次 Xcode Cloud 完成 git clone 后、执行 xcodebuild 前自动运行，
# 负责拉取未入库的 librime-static.xcframework、准备雾凇词库与预编译 .bin，并同步 VERSION。
set -euo pipefail

# Xcode Cloud 会注入 CI_PRIMARY_REPOSITORY_PATH；本地自测时按脚本位置反推仓库根目录
ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}"
IOS="$ROOT/ios"
LIBRIME_PACK="1.17.0-pack.10.0.0"
LIBRIME_URL="https://github.com/ghostflyby/librime-xcframework/releases/download/$LIBRIME_PACK/librime-static.xcframework.zip"

echo "==> [Xcode Cloud] 准备 iOS 依赖 (ROOT=${ROOT})"
mkdir -p "$ROOT/build/dl" "$IOS/Frameworks" "$IOS/Resources/SharedSupport"

# 1. 下载并解压预编译的 librime-static.xcframework
if [ ! -d "$IOS/Frameworks/librime-static.xcframework" ]; then
  FW_ZIP="$ROOT/build/dl/librime-static.xcframework.zip"
  echo "==> 下载 librime-static.xcframework ($LIBRIME_PACK)..."
  curl -fL --retry 3 --retry-delay 2 -o "$FW_ZIP" "$LIBRIME_URL"
  unzip -q -o "$FW_ZIP" -d "$IOS/Frameworks"
fi

# 2. 准备雾凇词库与一炁补丁
echo "==> 准备雾凇词库..."
"$ROOT/scripts/rime_data.sh" >/dev/null
rm -rf "$IOS/Resources/SharedSupport"
mkdir -p "$IOS/Resources/SharedSupport"
rsync -a --exclude 'squirrel.yaml' --exclude 'weasel.yaml' --exclude 'LICENSE' \
  "$ROOT/build/rime-data/" "$IOS/Resources/SharedSupport/"

# 3. 预编译词库 .bin（让 iPhone 首次启用键盘免等待；若安装 librime 失败则自动降级为首次启动现场编译）
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if command -v brew >/dev/null 2>&1; then
  BREW_PREFIX="$(brew --prefix)"
  if [ ! -d "$BREW_PREFIX/opt/librime" ]; then
    echo "==> 安装 Homebrew librime 以预编译词库 .bin..."
    HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install librime || true
  fi
  if [ -d "$BREW_PREFIX/opt/librime" ]; then
    PRE="$ROOT/build/ios/prebuild"
    rm -rf "$PRE" && mkdir -p "$PRE"
    clang -O1 -I"$BREW_PREFIX/opt/librime/include" -L"$BREW_PREFIX/opt/librime/lib" \
      -Wl,-rpath,"$BREW_PREFIX/opt/librime/lib" -lrime \
      "$ROOT/tests/rime/harness.c" -o "$ROOT/build/rime_harness"
    echo | "$ROOT/build/rime_harness" "$ROOT/build/rime-data" "$PRE" "$PRE/build" deploy >/dev/null 2>&1 || true
    if [ -d "$PRE/build" ]; then
      mkdir -p "$IOS/Resources/SharedSupport/build"
      cp "$PRE"/build/* "$IOS/Resources/SharedSupport/build/" 2>/dev/null || true
      echo "==> 已预编译 $(ls -1 "$IOS/Resources/SharedSupport/build" | wc -l | tr -d ' ') 个词库产物"
    fi
  fi
fi

# 4. 将根目录 VERSION（去掉 -beta.x 预发布后缀）同步写入工程的 MARKETING_VERSION
RAW_VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
python3 - "$RAW_VERSION" "$IOS/YiQi.xcodeproj/project.pbxproj" <<'PY'
import pathlib, re, sys

m = re.match(r'^(\d+\.\d+\.\d+)', sys.argv[1])
if not m:
    sys.exit(f"无效版本号：{sys.argv[1]}")
marketing = m.group(1)
pbx = pathlib.Path(sys.argv[2])
text = pbx.read_text(encoding="utf-8")
updated = re.sub(r'MARKETING_VERSION = [^;]+;', f'MARKETING_VERSION = {marketing};', text)
if updated != text:
    pbx.write_text(updated, encoding="utf-8")
    print(f"==> 已同步 MARKETING_VERSION = {marketing}")
else:
    print(f"==> MARKETING_VERSION 已是 {marketing}")
PY

echo "==> [Xcode Cloud] ci_post_clone 完成！"
