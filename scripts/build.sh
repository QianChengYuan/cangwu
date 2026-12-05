#!/usr/bin/env bash
# scripts/build.sh —— 苍梧 Linux/X11 开发构建
#
# 做三件事：
#   1. 定位仓颉 SDK（CANGJIE_HOME，缺省探测 ~/cangjie/*/cangjie）
#   2. 检查 X11/FreeType 开发包（pkg-config）
#   3. cjpm build 根包（pre-build 钩子会编译 Linux 原生层）+ 示例
#
# 用法：
#   scripts/build.sh                 # 构建库 + examples/counter
#   scripts/build.sh --lib-only      # 只构建库
#   scripts/build.sh --example NAME  # 指定示例（默认 counter）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LIB_ONLY=0
EXAMPLE="counter"
while [ $# -gt 0 ]; do
  case "$1" in
    --lib-only) LIB_ONLY=1; shift ;;
    --example) EXAMPLE="${2:?缺少示例名}"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

if [ -z "${CANGJIE_HOME:-}" ]; then
  for candidate in "$HOME"/cangjie/*/cangjie /usr/local/cangjie; do
    if [ -x "$candidate/bin/cjc" ]; then
      CANGJIE_HOME="$candidate"
      break
    fi
  done
fi
if [ -z "${CANGJIE_HOME:-}" ]; then
  echo "[build] 未找到仓颉 SDK：请设置 CANGJIE_HOME 指向 .../cangjie_1.2.0/cangjie" >&2
  exit 1
fi
export CANGJIE_HOME
export PATH="$CANGJIE_HOME/bin:$CANGJIE_HOME/tools/bin:$PATH"
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

missing=()
pkg-config --exists x11 || missing+=("libx11-dev")
pkg-config --exists freetype2 || missing+=("libfreetype-dev")
if [ ${#missing[@]} -gt 0 ]; then
  echo "[build] 缺少开发包：${missing[*]}" >&2
  echo "[build] Ubuntu/Debian: sudo apt install libx11-dev libfreetype-dev" >&2
  exit 1
fi

echo "[build] Cangjie SDK: $CANGJIE_HOME"
echo "[build] cjpm build（库）"
cjpm build

if [ "$LIB_ONLY" -eq 0 ]; then
  if [ ! -d "examples/$EXAMPLE" ]; then
    echo "[build] 示例不存在：examples/$EXAMPLE" >&2
    exit 1
  fi
  echo "[build] cjpm build（examples/$EXAMPLE）"
  ( cd "examples/$EXAMPLE" && cjpm build )
  echo "[build] 可执行文件：examples/$EXAMPLE/target/release/bin/main"
fi
