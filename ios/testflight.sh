#!/bin/bash
# C1, C6: 纯命令行构建、签名并上传一炁输入法 iOS 版到 TestFlight Internal Testing（无需打开 Xcode）。
#
# 首次配置（一次性）：
#   1. 在 App Store Connect → 用户和访问 → 集成 → App Store Connect API → 团队密钥 创建 App Manager 密钥
#   2. 下载 .p8 到 ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8
#   3. 在 ~/.appstoreconnect/.env 写入 KEY_ID=<id> 与 ISSUER_ID=<uuid>（也兼容 ISSUE_ID）
#
# 用法：
#   ./ios/testflight.sh [--dry-run] [--skip-tests] [--build <number>]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$ROOT/ios"
B="$ROOT/build/ios/testflight"
RAW_VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"

DRY_RUN=0
SKIP_TESTS=0
CUSTOM_BUILD=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    --build) CUSTOM_BUILD="${2:-}"; shift 2 ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

# 解析 App Store Connect API 密钥（兼容环境变量与 ~/.appstoreconnect/.env 或 yiqi.env，忽略 = 两侧空格与引号）
eval "$(python3 - <<'PY'
import os, pathlib, shlex, sys

vals = {}
for candidate in [
    pathlib.Path.home() / ".appstoreconnect" / ".env",
    pathlib.Path.home() / ".appstoreconnect" / "yiqi.env",
]:
    if candidate.is_file():
        for raw in candidate.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if k and v:
                vals.setdefault(k, v)

def pick(*names, default=""):
    for n in names:
        v = os.environ.get(n, "").strip()
        if v:
            return v
    for n in names:
        v = vals.get(n, "").strip()
        if v:
            return v
    return default

key_id = pick("ASC_KEY_ID", "KEY_ID")
issuer_id = pick("ASC_ISSUER_ID", "ISSUER_ID", "ISSUE_ID")
team_id = pick("ASC_TEAM_ID", "TEAM_ID", "DEVELOPMENT_TEAM", default="P2D24C8SS5")
key_path = pick("ASC_KEY_PATH", "KEY_PATH")
if not key_path and key_id:
    key_path = str(pathlib.Path.home() / ".appstoreconnect" / "private_keys" / f"AuthKey_{key_id}.p8")

missing = []
if not key_id:
    missing.append("KEY_ID")
if not issuer_id:
    missing.append("ISSUER_ID (or ISSUE_ID)")
if not key_path or not pathlib.Path(key_path).is_file():
    missing.append(f"AuthKey .p8 ({key_path or 'not set'})")
if missing:
    sys.exit("缺少 App Store Connect API 配置：" + ", ".join(missing))

for name, val in [
    ("ASC_KEY_ID", key_id),
    ("ASC_ISSUER_ID", issuer_id),
    ("ASC_TEAM_ID", team_id),
    ("ASC_KEY_PATH", key_path),
]:
    print(f"{name}={shlex.quote(val)}")
PY
)"

# MARKETING_VERSION 严格取 X.Y.Z（App Store Connect 不允许 -beta.1 后缀）；
# CURRENT_PROJECT_VERSION 默认用 YYYYMMDD.<UTC当天分钟数>（无前导零、严格递增、满足 ITMS-90059）。
MARKETING_VERSION="$(python3 - "$RAW_VERSION" <<'PY'
import re, sys
m = re.match(r'^(\d+\.\d+\.\d+)', sys.argv[1])
if not m:
    sys.exit(f"无效版本号：{sys.argv[1]}")
print(m.group(1))
PY
)"

if [ -n "$CUSTOM_BUILD" ]; then
  BUILD_VERSION="$CUSTOM_BUILD"
else
  BUILD_VERSION="$(python3 - <<'PY'
import datetime
now = datetime.datetime.now(datetime.timezone.utc)
print(f"{now:%Y%m%d}.{now.hour * 60 + now.minute}")
PY
)"
fi

echo "==> 准备上传 TestFlight Internal Testing：YiQi ${MARKETING_VERSION} (${BUILD_VERSION}), Team ${ASC_TEAM_ID}"

if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "==> 1/4 运行 iOS 同步单元测试..."
  "$IOS/build.sh" --test-only
fi

# 确保 librime xcframework 与词库资源齐备
if [ ! -d "$IOS/Frameworks/librime-static.xcframework" ]; then
  echo "缺少 ios/Frameworks/librime-static.xcframework，请先运行一次 ./ios/build.sh --package-only" >&2
  exit 1
fi
if [ ! -d "$IOS/Resources/SharedSupport/build" ]; then
  echo "==> 同步词库资源..."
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
fi

mkdir -p "$B"
ARCHIVE_PATH="$B/YiQi.xcarchive"
EXPORT_PATH="$B/export"
EXPORT_PLIST="$B/ExportOptions.plist"
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

echo "==> 2/4 生成工程并 Archive..."
(cd "$IOS" && xcodegen generate >/dev/null)

AUTH_ARGS=(
  -allowProvisioningUpdates
  -authenticationKeyPath "$ASC_KEY_PATH"
  -authenticationKeyID "$ASC_KEY_ID"
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"
)

xcodebuild archive \
  -project "$IOS/YiQi.xcodeproj" \
  -scheme YiQi \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$B/derived" \
  DEVELOPMENT_TEAM="$ASC_TEAM_ID" \
  CODE_SIGN_STYLE=Automatic \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_VERSION" \
  "${AUTH_ARGS[@]}"

cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>upload</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${ASC_TEAM_ID}</string>
  <key>testFlightInternalTestingOnly</key>
  <true/>
  <key>uploadSymbols</key>
  <true/>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
</dict>
</plist>
PLIST

if [ "$DRY_RUN" -eq 1 ]; then
  echo "==> 3/4 [--dry-run] 已完成 Archive 并生成 ExportOptions.plist，跳过上传。"
  echo "Archive: $ARCHIVE_PATH"
  exit 0
fi

echo "==> 3/4 上传到 TestFlight Internal Testing..."
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  "${AUTH_ARGS[@]}"

echo "==> 4/4 上传完成！YiQi ${MARKETING_VERSION} (${BUILD_VERSION}) 将在几分钟内出现在 TestFlight 内部测试中。"
