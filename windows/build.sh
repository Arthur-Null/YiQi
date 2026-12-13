#!/bin/bash
# C1, C6: 在 Linux / Docker 环境下交叉构建完整的 Windows 安装程序（dist/YiQi-Windows-Setup.exe）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(cat "$ROOT/VERSION")"
B="$ROOT/build/windows"
STAGE="$B/stage"
RUNTIME="${YIQI_WEASEL_RUNTIME:-$B/yiqi-runtime}"
python3 "$ROOT/windows/inputmethod/stage.py" "$RUNTIME" "$B/runtime-check"

rm -rf "$STAGE" && mkdir -p "$STAGE/data" "$ROOT/build/dl" "$ROOT/dist"

# 1. 准备雾凇词库与一炁补丁（含 weasel.yaml）
"$ROOT/scripts/rime_data.sh" >/dev/null
rsync -a --exclude 'squirrel.yaml' --exclude 'LICENSE' "$ROOT/build/rime-data/" "$STAGE/data/"

# 若有 librime，预编译词库 .bin
if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists rime; then
  PRE="$B/prebuild"
  rm -rf "$PRE" && mkdir -p "$PRE"
  cc -O1 $(pkg-config --cflags rime) "$ROOT/tests/rime/harness.c" $(pkg-config --libs rime) -o "$B/rime_harness"
  echo | "$B/rime_harness" "$ROOT/build/rime-data" "$PRE" "$PRE/build" deploy >/dev/null 2>&1 || true
  if [ -d "$PRE/build" ]; then
    mkdir -p "$STAGE/data/build"
    cp "$PRE"/build/* "$STAGE/data/build/" 2>/dev/null || true
  fi
fi

# C1, C6: 缺少定制产物直接失败，两个打包入口共用同一校验器。
python3 "$ROOT/windows/inputmethod/stage.py" "$RUNTIME" "$STAGE"

# 3. 交叉编译 Windows YiQi.exe
(
  cd "$ROOT/windows/app"
  YIQI_RESOURCE="$ROOT/windows/app/rsrc_windows_amd64.syso"
  if [ -e "$YIQI_RESOURCE" ]; then
    echo "Resource file already exists: $YIQI_RESOURCE" >&2
    exit 1
  fi
  python3 "$ROOT/windows/gen_syso.py" "$ROOT/windows/icons/YiQi.ico" "$ROOT/windows/app/yiqi.manifest" "$YIQI_RESOURCE"
  trap 'rm -f "$YIQI_RESOURCE"' EXIT
  GOOS=windows GOARCH=amd64 CGO_ENABLED=0 \
    go build -ldflags "-H=windowsgui -s -w -X main.version=$VERSION" -o "$STAGE/YiQi.exe" .
)

# C6: 共享设置页 desktop-ui（WebView2 加载，ADR-001），不含说明文档
mkdir -p "$STAGE/desktop-ui"
rsync -a --delete --exclude '*.md' "$ROOT/desktop-ui/" "$STAGE/desktop-ui/"
test -f "$STAGE/desktop-ui/index.html"

# 4. 使用 NSIS 打包安装程序
makensis -INPUTCHARSET UTF8 -V2 "-DSTAGE_DIR=$STAGE" "-DDIST_DIR=$ROOT/dist" "-DICON_FILE=$ROOT/windows/icons/YiQi.ico" "$ROOT/windows/installer/yiqi.nsi"
echo "$ROOT/dist/YiQi-Windows-Setup.exe"
