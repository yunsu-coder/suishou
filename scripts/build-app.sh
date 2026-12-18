#!/usr/bin/env bash
# 将 SPM 可执行文件打包为独立运行的【随手.app】（release 模式）
# 内含：图标生成（make-icon.swift → png → icns）、资源合并、ad-hoc 签名
set -e
cd "$(dirname "$0")/.."

# Only inputs to the packaged app matter. Ignore local screenshots, test fixtures and documentation.
source_hash() (
  set -o pipefail
  git ls-files -co --exclude-standard -z -- Package.swift Package.resolved Sources/MarkNote vendor/SwiftTerm scripts/build-app.sh scripts/make-icon.swift |
    while IFS= read -r -d '' path; do
      if [ -f "$path" ]; then printf '%s\0' "$path"; fi
    done | xargs -0 shasum -a 256 | shasum -a 256 | cut -d ' ' -f 1
)
SOURCE_HASH="$(source_hash)" || SOURCE_HASH=""
if [ "${1:-}" = "--fingerprint" ]; then
  [ -n "$SOURCE_HASH" ] || exit 1
  echo "$SOURCE_HASH"
  exit 0
fi

echo "==> swift build -c release"
swift build -c release

BIN=".build/release/MarkNote"
APP="build/随手.app"
if [ "${1:-}" = "--preview" ]; then
  mkdir -p build "$HOME/Applications"
  STAGE="$(mktemp -d build/.preview.XXXXXX)"
  APP="$STAGE/随手优化版.app"
  trap 'rm -rf "$STAGE"' EXIT
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cp "$BIN" "$APP/Contents/MacOS/MarkNote"

cat > "$APP/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>随手</string>
  <key>CFBundleDisplayName</key><string>随手</string>
  <key>CFBundleIdentifier</key><string>com.gzhysu.marknote</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleVersion</key><string>2.2</string>
  <key>CFBundleShortVersionString</key><string>2.2.0</string>
  <key>CFBundleExecutable</key><string>MarkNote</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Markdown 文档</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>CFBundleTypeExtensions</key>
      <array><string>md</string><string>markdown</string><string>mdown</string></array>
      <key>LSItemContentTypes</key>
      <array><string>net.daringfireball.markdown</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>纯文本</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array><string>txt</string></array>
      <key>LSItemContentTypes</key>
      <array><string>public.plain-text</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# ── App 图标 ──────────────────────────────────────────────
echo "==> 生成 AppIcon.icns"
if [ ! -f "build/AppIcon.icns" ] || [ "scripts/make-icon.swift" -nt "build/AppIcon.icns" ]; then
  swift scripts/make-icon.swift build/icon-1024.png >/dev/null
  ICONSET="build/icon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    d=$(($s * 2))
    sips -z $d $d build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o build/AppIcon.icns
fi
mkdir -p "$APP/Contents/Resources"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# ── 资源：SPM 的 Bundle.module 会先查 Bundle.main.resourceURL（即 Contents/Resources）。
#    只放标准资源目录；在 .app 根部额外放 bundle 会被 codesign 判为 unsealed contents。
SRC_BUNDLE=".build/release/MarkNote_MarkNote.bundle"
if [ -d "$SRC_BUNDLE" ]; then
  rm -rf "$APP/Contents/Resources/MarkNote_MarkNote.bundle"
  cp -R "$SRC_BUNDLE" "$APP/Contents/Resources/MarkNote_MarkNote.bundle"
fi
# 资源强制以仓库为准（SPM 增量可能产出陈旧 bundle 资源 —— 打包一致性兜底）。
for BUNDLE_DIR in "$APP/Contents/Resources/MarkNote_MarkNote.bundle/Resources"; do
  if [ -d "$BUNDLE_DIR" ]; then
    rm -rf "$BUNDLE_DIR"
    cp -R Sources/MarkNote/Resources "$BUNDLE_DIR"
  fi
done
rm -rf "$APP/Contents/Resources/Resources"
cp -R Sources/MarkNote/Resources "$APP/Contents/Resources/Resources" 2>/dev/null || true

# Public builds omit the local checkout path and never install over a running copy.
if [ "${1:-}" = "--package" ]; then
  codesign --force --deep --sign - "$APP"
  codesign --verify --deep --strict "$APP"
  exit 0
fi

# ── 构建信息（App 内「检查更新（本地仓库）」用：提交号 / 构建时间 / 仓库路径） ──
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then DIRTY=true; else DIRTY=false; fi
cat > "$APP/Contents/Resources/build-info.json" << INFO
{"gitSHA":"$GIT_SHA","sourceHash":"$SOURCE_HASH","builtAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","dirty":$DIRTY,"repoPath":"$(pwd)"}
INFO

# ── 签名（ad-hoc，本机直接运行） ──
if [ "${1:-}" = "--preview" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.gzhysu.marknote.preview" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName 随手优化版" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Delete :CFBundleDocumentTypes" "$APP/Contents/Info.plist"
  codesign --force --deep --sign - "$APP"
  codesign --verify --deep --strict "$APP"
  # Keep the previous bundle in place until the new copy is complete and signed.
  install_preview() {
    local target="$1" temp
    if [ -e "$target" ] || [ -L "$target" ]; then
      if [ -L "$target" ] || [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist" 2>/dev/null)" != com.gzhysu.marknote.preview ]; then
        echo "无法更新同名的其他应用：$target" >&2
        return 1
      fi
    fi
    temp="$(mktemp -d "$(dirname "$target")/.marknote.XXXXXX")"
    if ! ditto "$APP" "$temp/new.app" || ! codesign --verify --deep --strict "$temp/new.app"; then
      rm -rf "$temp"
      return 1
    fi
    if [ -e "$target" ]; then mv "$target" "$temp/previous.app"; fi
    if ! mv "$temp/new.app" "$target"; then
      if [ -d "$temp/previous.app" ]; then mv "$temp/previous.app" "$target"; fi
      return 1
    fi
    rm -rf "$temp"
    echo "==> $target"
  }
  install_preview "build/随手优化版.app"
  install_preview "$HOME/Applications/随手优化版.app"
  exit 0
fi
codesign --force --deep --sign - "$APP"

# ── 部署到 应用程序 目录（桌面外运行 → 不再触发"访问桌面"TCC 询问） ──
DEST="$HOME/Applications/随手.app"
rm -rf "$DEST"
mkdir -p "$HOME/Applications"
cp -R "$APP" "$DEST"
codesign --force --deep --sign - "$DEST"

# ── 重新注册 LaunchServices（每次重签名后绑定失效 → Finder 打开方式/双击生效） ──
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREG" -f "$DEST" >/dev/null 2>&1 || true

# ── 同步部署到系统 /Applications（防「同一 App 两份、Spotlight/启动台启动到旧版」） ──
# 背景：曾出现过 /Applications 里残留 9 月旧构建，用户在启动台点开的是旧版 →
# 插件主题（新格式主题包）加载失败，表现为"插件主题启动失效"。两边必须同源。
SYS_DEST="/Applications/随手.app"
if [ -w /Applications ]; then
  rm -rf "$SYS_DEST"
  cp -R "$APP" "$SYS_DEST"
  codesign --force --deep --sign - "$SYS_DEST"
  "$LSREG" -f "$SYS_DEST" >/dev/null 2>&1 || true
fi
# 强制「.md 默认打开 = 随手」（写入系统 LaunchServices 默认库，不依赖 LS 的 Owner 猜测）
defaults write com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers -array-add '<dict><key>LSHandlerContentType</key><string>net.daringfireball.markdown</string><key>LSHandlerRoleAll</key><string>com.gzhysu.marknote</string></dict>' 2>/dev/null || true

echo "==> 完成: $APP"
echo "    open \"$APP\"                       # 开发目录调试版"
echo "    open \"$DEST\"                       # 应用目录部署版（推荐，无 TCC 弹窗）"
if [ -w /Applications ]; then
  echo "    open \"$SYS_DEST\"                       # 系统应用目录（Spotlight / 启动台直达）"
fi
