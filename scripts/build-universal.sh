#!/bin/sh
# 构建 arm64 + x86_64 的 MacXterm.app（ad-hoc 签名；正式 Developer ID 签名/公证需发布时另行处理）。
# 用法：scripts/build-universal.sh [--freerdp-prefix <含 bin/sdl-freerdp 或 opt/freerdp/bin 的前缀>]
# 若未提供 --freerdp-prefix，尝试用 `brew --prefix freerdp`。
set -eu

FREERDP_PREFIX=""
if [ "${1:-}" = "--freerdp-prefix" ] && [ -n "${2:-}" ]; then
  FREERDP_PREFIX="$2"
else
  if command -v brew >/dev/null 2>&1; then
    FREERDP_PREFIX="$(brew --prefix freerdp 2>/dev/null || true)"
  fi
fi

if [ -z "$FREERDP_PREFIX" ] || [ ! -d "$FREERDP_PREFIX" ]; then
  echo "无法找到 FreeRDP 前缀；请安装 Universal 版 FreeRDP 并用 --freerdp-prefix 指定" >&2
  exit 2
fi

# 先确认 FreeRDP 本身包含两种架构；本机 Homebrew 只提供 arm64_tahoe bottle，需另行构建/取得 x86_64 或 Universal 依赖。
# 候选名与顺序必须同 bundle-app.py 的 NAMES 一致，否则这里校验的二进制可能不是最终打包的那个。
FREERDP_BIN=""
for bin_dir in "$FREERDP_PREFIX/bin" "$FREERDP_PREFIX/opt/freerdp/bin"; do
  for name in sdl-freerdp3 sdl-freerdp xfreerdp3 xfreerdp; do
    candidate="$bin_dir/$name"
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      FREERDP_BIN="$candidate"
      break
    fi
  done
  if [ -n "$FREERDP_BIN" ]; then
    break
  fi
done
if [ -z "$FREERDP_BIN" ]; then
  echo "找不到 FreeRDP 客户端（sdl-freerdp3/sdl-freerdp/xfreerdp3/xfreerdp）：$FREERDP_PREFIX" >&2
  exit 2
fi
FREERDP_ARCHS="$(lipo -archs "$FREERDP_BIN" 2>/dev/null || true)"
case " $FREERDP_ARCHS " in
  *" arm64 "*) ;;
  *) echo "FreeRDP 缺少 arm64：${FREERDP_ARCHS}" >&2; exit 2 ;;
esac
case " $FREERDP_ARCHS " in
  *" x86_64 "*) ;;
  *) echo "FreeRDP 缺少 x86_64（当前：${FREERDP_ARCHS}）；请使用同时含 arm64/x86_64 的 FreeRDP 构建（例如在 Intel Mac/交叉编译环境中构建 FreeRDP 3.35.0 及依赖）" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SCRATCH_ARM="${UNIVERSAL_SCRATCH_ARM:-/tmp/mx-universal-arm64}"
SCRATCH_X86="${UNIVERSAL_SCRATCH_X86:-/tmp/mx-universal-x86_64}"
echo "构建 arm64…"
swift build --triple arm64-apple-macosx13.0 --scratch-path "$SCRATCH_ARM"
echo "构建 x86_64…"
swift build --triple x86_64-apple-macosx13.0 --scratch-path "$SCRATCH_X86"

ARM_BIN="$SCRATCH_ARM/out/Products/Debug/MacXterm"
X86_BIN="$SCRATCH_X86/out/Products/Debug/MacXterm"
FAT_DIR="build/universal"
mkdir -p "$FAT_DIR"
lipo -create "$ARM_BIN" "$X86_BIN" -output "$FAT_DIR/MacXterm"
# 资源包与架构无关，从 x86_64 构建产物复制到可执行文件旁供 bundle-app.py 收集。
for bundle in "$SCRATCH_X86"/out/Products/Debug/*.bundle; do
  [ -d "$bundle" ] && cp -R "$bundle" "$FAT_DIR/"
done
python3 scripts/bundle-app.py --freerdp-prefix "$FREERDP_PREFIX" --app build/MacXterm.app \
  --executable "$FAT_DIR/MacXterm" --no-build --force
python3 scripts/check-release.py build/MacXterm.app --require-universal
