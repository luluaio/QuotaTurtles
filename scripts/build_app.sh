#!/usr/bin/env bash
# Assemble QuotaTurtles.app (and QuotaTurtles.saver) from `swift build -c release`.
# Run this on a Mac with Xcode Command Line Tools (full Xcode is not required).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "scripts/build_app.sh 需要在 macOS 上运行（要用 AppKit）。" >&2
  echo "在 Linux 上请执行: swift test" >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "找不到 swift。请先安装 Xcode Command Line Tools: xcode-select --install" >&2
  exit 1
fi

SIGN_IDENTITY="${QUOTATURTLES_SIGN_IDENTITY:-}"
SIGN_KEYCHAIN=()
if [[ "${ALLOW_ADHOC:-0}" == "1" ]]; then
  if [[ "${1:-}" == "--install" ]]; then
    echo "ad-hoc 签名仅用于临时构建，请使用固定签名安装。" >&2
    exit 1
  fi
  SIGN_IDENTITY="-"
elif [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "临时构建请使用 ALLOW_ADHOC=1。" >&2
  exit 1
elif [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "QuotaTurtles Local Dev" ]]; then
  KEYCHAIN="${QUOTATURTLES_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
  SIGN_IDENTITY="$("$ROOT/scripts/setup_signing_cert.sh" --identity)"
  SIGN_KEYCHAIN=(--keychain "$KEYCHAIN")
elif [[ -n "${QUOTATURTLES_KEYCHAIN:-}" ]]; then
  SIGN_KEYCHAIN=(--keychain "$QUOTATURTLES_KEYCHAIN")
fi

echo "正在编译 QuotaTurtles.saver…"
SAVER="$ROOT/dist/QuotaTurtles.saver"
rm -rf "$SAVER"
mkdir -p "$SAVER/Contents/MacOS" "$SAVER/Contents/Resources"
swiftc \
  -O \
  -module-name QuotaTurtlesScreenSaver \
  -emit-library \
  -Xlinker -bundle \
  -framework AppKit \
  -framework Foundation \
  -framework ScreenSaver \
  "$ROOT/Sources/QuotaTurtlesScreenSaver/QuotaTurtlesScreenSaverView.swift" \
  -o "$SAVER/Contents/MacOS/QuotaTurtles"
cp "$ROOT/packaging/ScreenSaverInfo.plist" "$SAVER/Contents/Info.plist"
printf 'BNDL????' > "$SAVER/Contents/PkgInfo"
chmod +x "$SAVER/Contents/MacOS/QuotaTurtles"
codesign --force --sign "$SIGN_IDENTITY" ${SIGN_KEYCHAIN[@]+"${SIGN_KEYCHAIN[@]}"} "$SAVER"
codesign --verify --strict "$SAVER"

echo "正在编译 release…"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/QuotaTurtles"
if [[ ! -x "$BIN" ]]; then
  echo "没有找到可执行文件: $BIN" >&2
  exit 1
fi

APP="$ROOT/dist/QuotaTurtles.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/QuotaTurtles"
cp "$ROOT/scripts/quotaturtles-event" "$APP/Contents/Resources/quotaturtles-event"
chmod +x "$APP/Contents/Resources/quotaturtles-event"
cp -R "$SAVER" "$APP/Contents/Resources/QuotaTurtles.saver"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$APP/Contents/MacOS/QuotaTurtles"

echo "正在为 QuotaTurtles.app 签名…"
codesign --force --sign "$SIGN_IDENTITY" ${SIGN_KEYCHAIN[@]+"${SIGN_KEYCHAIN[@]}"} "$APP"
codesign --verify --deep --strict "$APP"

echo "已生成 $APP 和 $SAVER"
codesign -dr - "$APP"

if [[ "${1:-}" == "--install" ]]; then
  DEST="/Applications/QuotaTurtles.app"
  if [[ -e "$DEST" ]]; then
    rm -rf "$DEST"
  fi
  cp -R "$APP" "$DEST"
  echo "已复制到 $DEST"

  SAVER_DIR="${HOME}/Library/Screen Savers"
  mkdir -p "$SAVER_DIR"
  rm -rf "$SAVER_DIR/QuotaTurtles.saver"
  cp -R "$SAVER" "$SAVER_DIR/QuotaTurtles.saver"
  echo "已安装屏保到 $SAVER_DIR/QuotaTurtles.saver"
  echo "首次打开若被 Gatekeeper 拦截，见 README 的「首次打开」。"
fi
