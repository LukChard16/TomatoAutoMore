#!/usr/bin/env bash
# ============================================================
# TomatoAutoMore Linux 一键编译脚本（v1.2.0 实测通过）
#
# 核心经验（v1.2.0 实测，含翻车复盘）：
#   1. Ubuntu 自带 clang（主线 LLVM 18）编不出真 arm64e：
#      slice header 的 cpusubtype 会写成 0（arm64 冒充），
#      必须用 Theos 官方 Linux 工具链（LLVM 11.1 + arm64e 补丁）
#   2. Linux clang 不认识 Apple clang 的 -dynamiclib，要用 -shared
#   3. 架构用 --target=arm64-apple-ios / --target=arm64e-apple-ios
#   4. ldid -S 直接签 fat 包会把 arm64e 的 subtype 抹成 0，
#      必须先分别签名单架构再 lipo 合成（本脚本用工具链自带 ldid，
#      无此问题；用自编 ldid 时务必注意）
#
# 用法：
#   TC=/path/to/toolchain/linux/iphone \
#   SDK=/path/to/iPhoneOS16.5.sdk \
#   bash linux-build.sh [项目目录] [输出目录]
# ============================================================
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="${1:-$SCRIPT_DIR}"
OUT="${2:-$PROJ/out}"
VER="${VER:-v1.2.0}"

# --- 工具链探测 -------------------------------------------------
if [ -z "$TC" ]; then
  for c in \
    "$SCRIPT_DIR/toolchain/linux/iphone" \
    "$SCRIPT_DIR/../iOS16.5-build-kit/toolchain/linux/iphone" \
    "$HOME/theos/toolchain/linux/iphone" \
    "$THEOS/toolchain/linux/iphone"; do
    [ -x "$c/bin/clang" ] && TC="$c" && break
  done
fi
[ -n "$TC" ] && [ -x "$TC/bin/clang" ] || { echo "✗ 未找到工具链，请设置 TC=/path/to/toolchain/linux/iphone"; exit 1; }

# --- SDK 探测 ----------------------------------------------------
if [ -z "$SDK" ]; then
  for s in \
    "$SCRIPT_DIR/sdks/iPhoneOS16.5.sdk" \
    "$SCRIPT_DIR/../iOS16.5-build-kit/sdks/iPhoneOS16.5.sdk" \
    "$HOME/theos/sdks/iPhoneOS16.5.sdk" \
    "$THEOS/sdks/iPhoneOS16.5.sdk"; do
    [ -d "$s" ] && SDK="$s" && break
  done
fi
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "✗ 未找到 SDK，请设置 SDK=/path/to/iPhoneOS16.5.sdk"; exit 1; }

CLANG="$TC/bin/clang"
LDID="$TC/bin/ldid"
LIPO="$TC/bin/lipo"
[ -x "$LIPO" ] || LIPO="$(command -v lipo || true)"
[ -x "$LDID" ] || LDID="$(command -v ldid || true)"

SRCS="TomatoAutoMore_main.m ptftouch/PTFakeMetaTouch.m ptftouch/UITouch-KIFAdditions.m ptftouch/UIEvent+KIFAdditions.m ptftouch/IOHIDEvent+KIF.m"

[ -f "$PROJ/TomatoAutoMore_main.m" ] || { echo "✗ 项目目录无效: $PROJ"; exit 1; }
mkdir -p "$OUT"
cd "$PROJ"

echo "== 工具链: $($CLANG --version | head -1) =="
echo "== SDK: $SDK =="

WARN="-Wno-unused-variable -Wno-deprecated-declarations -Wno-arc-performSelector-leaks"

# --- 1. arm64 ----------------------------------------------------
echo "== 编译 arm64 =="
"$CLANG" --target=arm64-apple-ios -isysroot "$SDK" -mios-version-min=15.0 \
  -fobjc-arc -fobjc-abi-version=2 \
  -Wl,-undefined,dynamic_lookup \
  $WARN \
  -Iptftouch -include ptftouch/Compat.h \
  -framework Foundation -framework UIKit \
  -shared $SRCS -o "$OUT/${VER}_arm64.dylib"

# --- 2. arm64e ---------------------------------------------------
echo "== 编译 arm64e =="
if "$CLANG" --target=arm64e-apple-ios -isysroot "$SDK" -mios-version-min=15.0 \
  -fobjc-arc -fobjc-abi-version=2 \
  -Wl,-undefined,dynamic_lookup \
  $WARN \
  -Iptftouch -include ptftouch/Compat.h \
  -framework Foundation -framework UIKit \
  -shared $SRCS -o "$OUT/${VER}_arm64e.dylib" 2>/dev/null; then
  echo "  arm64e OK"
  # 验证是真 arm64e：slice header cpusubtype 必须为 2
  SUB=$(python3 -c "
import struct
sl = open('$OUT/${VER}_arm64e.dylib','rb').read()
print(struct.unpack('<I', sl[8:12])[0])" 2>/dev/null || echo "?")
  if [ "$SUB" = "2" ]; then
    echo "  ✓ 验证通过: 真 arm64e (cpusubtype=2)"
  else
    echo "  ⚠ 警告: cpusubtype=$SUB，疑似伪 arm64e（主线 LLVM 通病，请换 Theos 工具链）"
  fi
  # --- 3. fat 合成 -----------------------------------------------
  echo "== lipo 合成 fat =="
  "$LIPO" -create "$OUT/${VER}_arm64.dylib" "$OUT/${VER}_arm64e.dylib" -output "$OUT/${VER}.dylib"
else
  echo "  arm64e 失败，仅保留 arm64（arm64e 设备可运行 arm64 slice）"
  cp "$OUT/${VER}_arm64.dylib" "$OUT/${VER}.dylib"
fi

# --- 4. 签名 -----------------------------------------------------
if [ -x "$LDID" ]; then
  echo "== ldid 签名 =="
  "$LDID" -S "$OUT/${VER}.dylib"
else
  echo "⚠ 未找到 ldid，跳过签名（越狱注入平台化 app 需要 ad-hoc 签名）"
fi

echo "== 产物 =="
file "$OUT/${VER}.dylib"
echo "✓ 完成: $OUT/${VER}.dylib"
