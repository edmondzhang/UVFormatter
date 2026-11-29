#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_INPUT=""
OUTPUT_DIR="$ROOT_DIR/.build"
OUTPUT_DMG=""
SIGN_IDENTITY=""
SKIP_BUILD=0
BUILD_DATE="$(date +%Y%m%d)"
BUILD_ROUND=""

usage() {
  cat <<'EOF'
用法: scripts/package-dmg.sh [选项]

选项:
  --app <path>       使用已构建好的 UVFormatter.app，跳过重新编译
  --output <path>    指定输出 DMG 路径（默认: .build/UVFormatter-preview-YYYYMMDD.N.dmg）
  --round <number>   指定当天编译轮次（默认按输出目录已有同日 DMG 自动递增）
  --sign <identity>  指定签名证书名称（默认自动选用本机 Apple Development 证书，无则 ad-hoc）
  -h, --help         显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      APP_INPUT="$2"
      SKIP_BUILD=1
      shift 2
      ;;
    --output)
      OUTPUT_DMG="$2"
      shift 2
      ;;
    --round)
      BUILD_ROUND="$2"
      shift 2
      ;;
    --sign)
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

next_round_for_date() {
  local dir="$1"
  local date_str="$2"
  local max_round=0
  local file base num
  shopt -s nullglob
  for file in "$dir/UVFormatter-preview-${date_str}."*.dmg; do
    base="$(basename "$file" .dmg)"
    num="${base##*.}"
    if [[ "$num" =~ ^[0-9]+$ ]]; then
      local val=$((10#$num))
      if (( val > max_round )); then
        max_round="$val"
      fi
    fi
  done
  shopt -u nullglob
  printf '%d\n' $((max_round + 1))
}

if [[ -n "$OUTPUT_DMG" ]]; then
  OUTPUT_DIR="$(dirname "$OUTPUT_DMG")"
fi

if [[ -z "$BUILD_ROUND" ]]; then
  BUILD_ROUND="$(next_round_for_date "$OUTPUT_DIR" "$BUILD_DATE")"
fi
if ! [[ "$BUILD_ROUND" =~ ^[0-9]+$ ]] || (( 10#$BUILD_ROUND < 1 )); then
  echo "无效的编译轮次: $BUILD_ROUND" >&2
  exit 1
fi
BUILD_ROUND_INT=$((10#$BUILD_ROUND))
BUILD_LABEL="${BUILD_DATE}.${BUILD_ROUND_INT}"
BUNDLE_BUILD_VERSION="$BUILD_LABEL"

if [[ -z "$OUTPUT_DMG" ]]; then
  OUTPUT_DMG="$OUTPUT_DIR/UVFormatter-preview-${BUILD_LABEL}.dmg"
fi

if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Apple Development:/ { print $2; exit }' || true)"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="-"
  fi
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  DERIVED_PATH="$ROOT_DIR/.build/final-derived"
  xcodebuild -project UVFormatter.xcodeproj -scheme UVFormatter -configuration Release \
    -derivedDataPath "$DERIVED_PATH" -onlyUsePackageVersionsFromResolvedFile \
    CODE_SIGNING_ALLOWED=NO "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
    CURRENT_PROJECT_VERSION="$BUNDLE_BUILD_VERSION" build
  APP_INPUT="$DERIVED_PATH/Build/Products/Release/UVFormatter.app"
fi

if [[ ! -d "$APP_INPUT" ]]; then
  echo "找不到应用包: $APP_INPUT" >&2
  exit 1
fi

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/uvformatter-dmg.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT

STAGED_APP="$STAGING_DIR/UVFormatter.app"
ditto "$APP_INPUT" "$STAGED_APP"

sign_bundle() {
  local target="$1"
  if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --sign - "$target"
  else
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$target"
  fi
}

SPARKLE_DIR="$STAGED_APP/Contents/Frameworks/Sparkle.framework/Versions/B"
if [[ -d "$SPARKLE_DIR" ]]; then
  [[ -d "$SPARKLE_DIR/XPCServices/Downloader.xpc" ]] && sign_bundle "$SPARKLE_DIR/XPCServices/Downloader.xpc"
  [[ -d "$SPARKLE_DIR/XPCServices/Installer.xpc" ]] && sign_bundle "$SPARKLE_DIR/XPCServices/Installer.xpc"
  [[ -f "$SPARKLE_DIR/Autoupdate" ]] && sign_bundle "$SPARKLE_DIR/Autoupdate"
  [[ -d "$SPARKLE_DIR/Updater.app" ]] && sign_bundle "$SPARKLE_DIR/Updater.app"
  sign_bundle "$STAGED_APP/Contents/Frameworks/Sparkle.framework"
fi
sign_bundle "$STAGED_APP"

codesign --verify --deep --strict "$STAGED_APP"

ln -s /Applications "$STAGING_DIR/Applications"

cat > "$STAGING_DIR/试用安装说明.txt" <<EOF
UVFormatter 内部试用安装说明
================================

打包版本：${BUILD_LABEL}
本安装包为开发证书本地打包版本（未经 Apple 公证），仅用于内部/同事临时试用。

一、安装步骤
1. 将本窗口中的「UVFormatter.app」拖入右侧的「Applications」（应用程序）文件夹。
2. 请务必从「应用程序」中打开，不要直接从只读的 DMG 磁盘映像里运行。

二、首次打开被系统拦截怎么处理
因为本试用包尚未经过 Apple 官方公证，下载/接收（微信、钉钉、AirDrop、浏览器等）后会带有系统隔离标记，首次打开可能提示：
- “无法打开‘UVFormatter’，因为 Apple 无法检查其是否包含恶意软件”
- 或 “无法验证开发者” / “已损坏，无法打开”

请按以下任一方式放行：

【方式 1：系统设置图形界面放行（推荐）】
1. 在拦截弹窗中点击「完成」或「好」（切勿点“移到废纸篓”）。
2. 打开 macOS「系统设置」->「隐私与安全性」。
3. 向下滚动到「安全性」区域，看到“已阻止使用‘UVFormatter’”提示后，点击「仍要打开」。
4. 输入电脑开机密码确认，再次点击「打开」即可。

【方式 2：终端命令直接解除拦截（若方式 1 无效或提示已损坏）】
打开「终端」（Terminal），复制执行下面这行命令：
  xattr -dr com.apple.quarantine /Applications/UVFormatter.app
执行后再双击 /Applications/UVFormatter.app 即可正常打开。

三、开启「辅助功能」权限（必选）
1. 启动后屏幕顶部菜单栏会出现「{ }」图标，并弹出设置窗口。
2. 点击设置页中的「打开系统设置」-> 进入「隐私与安全性」->「辅助功能」。
3. 打开「UVFormatter」右侧开关（若之前安装过旧版，先点「-」移除旧条目再重新授权）。
4. 回到 UVFormatter 设置窗口点击「重新检查」，确认显示“辅助功能已授权。”。

四、基本用法
- 支持格式化：JSON、JSONC、JSON5、XML、MySQL（统一 2 空格缩进）。
- 在编辑器或聊天对话框（如钉钉、微信、ChatGPT 桌面端、Antigravity 等）中选中完整代码/语句，按全局快捷键（默认 ⌘⌥⇧F）即可原地格式化替换。
- 若选区处于只读区域（如已发送消息）或当前控件不支持直接替换，右上角浮窗会提供「复制结果」按钮。
- 可在菜单栏「{ }」->「设置…」中更换快捷键或用示例文本框试按测试。
- 说明：试用包未启用自动更新；本地解析诊断日志仅在本机保存解析异常及 JSONC/JSON5 输入（不联网上传），可在设置页关闭或清理。
EOF

mkdir -p "$(dirname "$OUTPUT_DMG")"
rm -f "$OUTPUT_DMG"
hdiutil create -volname "UVFormatter" -srcfolder "$STAGING_DIR" -ov -format UDZO "$OUTPUT_DMG" >/dev/null
hdiutil verify "$OUTPUT_DMG" >/dev/null

echo "DMG 已生成: $OUTPUT_DMG"
echo "版本标识: $BUILD_LABEL (CFBundleVersion=$BUNDLE_BUILD_VERSION)"
echo "签名身份: $SIGN_IDENTITY"
