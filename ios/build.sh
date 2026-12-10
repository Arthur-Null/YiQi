#!/bin/bash
# C1, C6: 构建 iOS 版「一炁输入法」（YiQi.app + YiQiKeyboard.appex），输出 dist/YiQi-iOS.ipa。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$ROOT/ios"
B="$ROOT/build/ios"
VERSION="$(cat "$ROOT/VERSION")"
LIBRIME_PACK="1.17.0-pack.10.0.0"
FW_ZIP="$ROOT/build/dl/librime-static.xcframework.zip"

MODE="${1:-all}"
case "$MODE" in
  all|--test-only|--package-only) ;;
  *) echo "用法：$0 [--test-only|--package-only]" >&2; exit 2 ;;
esac

# C1, C3, C5, C7, C9: 默认先真跑同步单元测试，失败时不继续打包。
if [ "$MODE" != --package-only ]; then
  TEST_B="$B/protocol"
  TEST_RUN="$TEST_B/run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  mkdir -p "$TEST_RUN"
  xcodegen generate --spec "$IOS/Tests/ProtocolTests.yml" --project "$TEST_B"
  xcrun simctl list devices available --json > "$TEST_RUN/devices.json"
  DEVICE="$(python3 - "$TEST_RUN/devices.json" "${YIQI_IOS_SIMULATOR_UDID:-}" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    devices = [d for group in json.load(f)["devices"].values() for d in group
               if d.get("isAvailable") and d["name"].startswith("iPhone")]
requested = sys.argv[2]
if requested:
    devices = [d for d in devices if d["udid"] == requested]
if not devices:
    sys.exit("没有匹配的可用 iPhone Simulator；请在 Xcode 安装 iOS 模拟器运行时。")
devices.sort(key=lambda d: d.get("state") != "Booted")
print(devices[0]["udid"])
PY
)"
  echo "iOS 测试设备：${DEVICE}；结果：${TEST_RUN}/results.xcresult"
  xcodebuild test -project "$TEST_B/YiQiProtocol.xcodeproj" -scheme YiQiProtocolTests \
    -destination "platform=iOS Simulator,id=$DEVICE" -parallel-testing-enabled NO \
    -derivedDataPath "$TEST_B/derived" -resultBundlePath "$TEST_RUN/results.xcresult" \
    CODE_SIGNING_ALLOWED=NO
  xcrun xcresulttool export attachments --path "$TEST_RUN/results.xcresult" \
    --output-path "$TEST_RUN/attachments"
  python3 - "$TEST_RUN/attachments" "$TEST_B/swift-frames.json" <<'PY'
import json, pathlib, shutil, sys
for path in pathlib.Path(sys.argv[1]).glob("*.json"):
    data = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(data, dict) and "clipFrame" in data and "dictFrame" in data:
        shutil.copyfile(path, sys.argv[2])
        break
else:
    sys.exit("测试结果缺少 Swift 密文附件，无法执行跨端回验。")
PY
  [ "$MODE" != --test-only ] || exit 0
fi

mkdir -p "$B" "$ROOT/build/dl" "$ROOT/dist" "$IOS/Resources/SharedSupport" "$IOS/Frameworks"

# 1. 下载预编译的 librime-static.xcframework（含 librime 1.17.0 + librime-lua + opencc）
if [ ! -d "$IOS/Frameworks/librime-static.xcframework" ]; then
  [ -f "$FW_ZIP" ] || curl -fL -o "$FW_ZIP" \
    "https://github.com/ghostflyby/librime-xcframework/releases/download/$LIBRIME_PACK/librime-static.xcframework.zip"
  unzip -q -o "$FW_ZIP" -d "$IOS/Frameworks"
fi

# 2. 准备雾凇词库、一炁补丁与预编译 .bin
"$ROOT/scripts/rime_data.sh" >/dev/null
rm -rf "$IOS/Resources/SharedSupport"
mkdir -p "$IOS/Resources/SharedSupport"
rsync -a --exclude 'squirrel.yaml' --exclude 'weasel.yaml' --exclude 'LICENSE' \
  "$ROOT/build/rime-data/" "$IOS/Resources/SharedSupport/"

if [ -d /opt/homebrew/opt/librime ]; then
  PRE="$B/prebuild"
  rm -rf "$PRE" && mkdir -p "$PRE"
  clang -O1 -I/opt/homebrew/opt/librime/include -L/opt/homebrew/opt/librime/lib -lrime \
    "$ROOT/tests/rime/harness.c" -o "$ROOT/build/rime_harness"
  echo | "$ROOT/build/rime_harness" "$ROOT/build/rime-data" "$PRE" "$PRE/build" deploy >/dev/null 2>&1 || true
  if [ -d "$PRE/build" ]; then
    mkdir -p "$IOS/Resources/SharedSupport/build"
    cp "$PRE"/build/* "$IOS/Resources/SharedSupport/build/" 2>/dev/null || true
  fi
fi

# C1: 版本号作为构建参数传入，不改写团队共享的 project.yml（去前导零与预发布后缀，符合 App Store Connect 规范）。
MARKETING_VERSION="$(python3 - "$VERSION" <<'PY'
import re, sys
m = re.match(r'^(\d+\.\d+\.\d+)', sys.argv[1].strip())
if not m:
    sys.exit(f"无效版本号：{sys.argv[1]}")
print(m.group(1))
PY
)"
BUILD_VERSION="$(python3 - "$MARKETING_VERSION" <<'PY'
import sys
print(int("".join(f"{int(x):02d}" for x in sys.argv[1].split("."))))
PY
)"

cd "$IOS"
xcodegen generate

# 5. 编译真机包并打包为 dist/YiQi-iOS.ipa（无签名，可通过 AltStore / SideStore / TrollStore / Xcode 安装）
xcodebuild -project YiQi.xcodeproj -scheme YiQi -configuration Release \
  -sdk iphoneos -derivedDataPath "$B/derived" \
  MARKETING_VERSION="$MARKETING_VERSION" CURRENT_PROJECT_VERSION="$BUILD_VERSION" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

APP="$B/derived/Build/Products/Release-iphoneos/YiQi.app"
rm -rf "$B/Payload" "$ROOT/dist/YiQi-iOS.ipa"
mkdir -p "$B/Payload"
cp -R "$APP" "$B/Payload/"
(cd "$B" && zip -qr "$ROOT/dist/YiQi-iOS.ipa" Payload)
echo "$ROOT/dist/YiQi-iOS.ipa"
