#!/bin/bash
# Sourced by both builds. Pin the resolved mode in child builds.
set -euo pipefail
: "${YIQI_SIGNING:=auto}" "${YIQI_TEAM_ID:=P2D24C8SS5}" "${YIQI_NOTARIZE:=0}" "${YIQI_NOTARY_PROFILE:=yiqi-notary}"
[[ "$YIQI_TEAM_ID" =~ ^[A-Z0-9]{10}$ && "$YIQI_NOTARIZE" =~ ^[01]$ ]] || exit 2

identity() {
  security find-identity -v -p "$1" | awk -F '"' -v kind="Developer ID $2: " -v team=" ($YIQI_TEAM_ID)" '
    index($2, kind)==1 && substr($2,length($2)-length(team)+1)==team && !found { print $2; found=1 }'
}

case "$YIQI_SIGNING" in
  auto|required)
    APP_IDENTITY=$(identity codesigning Application)
    PKG_IDENTITY=$(identity basic Installer)
    if [[ -n "$APP_IDENTITY" && -n "$PKG_IDENTITY" ]]; then
      YIQI_SIGNING=required
    elif [[ "$YIQI_SIGNING" = required ]]; then
      echo "缺少 $YIQI_TEAM_ID 的 Developer ID Application 或 Installer 身份" >&2
      exit 1
    else
      echo "Developer ID 身份不齐，使用本地临时签名" >&2
      YIQI_SIGNING=adhoc
    fi ;;
  adhoc) ;;
  *) echo "YIQI_SIGNING: auto|adhoc|required" >&2; exit 2 ;;
esac
export YIQI_SIGNING YIQI_TEAM_ID
SIGNING_POLICY="devid-$YIQI_TEAM_ID"
if [[ "$YIQI_SIGNING" = adhoc ]]; then
  SIGNING_POLICY=adhoc
  [[ "$YIQI_NOTARIZE" = 0 ]] || { echo "公证需要正式签名" >&2; exit 1; }
fi

sign_code() {
  local path="$1"
  shift
  if [[ "$YIQI_SIGNING" = required ]]; then
    codesign --force --options runtime --timestamp --sign "$APP_IDENTITY" "$@" "$path"
  else
    codesign --force --sign - "$@" "$path"
  fi
  codesign --verify --strict --deep "$path"
}

build_product() {
  local distribution="$1" packages="$2" output="$3"
  if [[ "$YIQI_SIGNING" = required ]]; then
    productbuild --distribution "$distribution" --package-path "$packages" --timestamp --sign "$PKG_IDENTITY" "$output"
    pkgutil --check-signature "$output"
  else
    productbuild --distribution "$distribution" --package-path "$packages" "$output"
  fi
  if [[ "$YIQI_NOTARIZE" = 1 ]]; then
    xcrun notarytool submit "$output" --keychain-profile "$YIQI_NOTARY_PROFILE" --wait
    xcrun stapler staple "$output"
    xcrun stapler validate "$output"
  fi
}
