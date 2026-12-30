#!/usr/bin/env bash
# 用 linux-ios-dylib-build 技能交叉编译（arm64 + arm64e + ldid 签名）
# 产物文件名带版本号；只生成 fat dylib，不生成 deb。
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"
VER="$(grep -m1 '^Version:' "$ROOT/control" | awk '{print $2}')"
NAME="${1:-TomatoAutoMore_${VER}}"        # 产物文件名带版本号
SKILL="$HOME/.codebuddy/skills/linux-ios-dylib-build"

rm -f "$ROOT/out/TomatoAutoMore_"*.dylib

MIN_IOS=15.0 \
SRCS="TomatoAutoMore_main.m" \
FRAMEWORKS="Foundation UIKit CoreGraphics" \
  bash "$SKILL/scripts/build_ios_dylib.sh" "$ROOT" "$ROOT/out" "$NAME"

echo "== Mach-O 终检 =="
python3 "$SKILL/scripts/verify_macho.py" "$ROOT/out/$NAME.dylib" || true
