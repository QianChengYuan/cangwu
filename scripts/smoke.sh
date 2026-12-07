#!/usr/bin/env bash
# scripts/smoke.sh —— 苍梧 Linux/X11 冒烟回归
#
# 两层验证：
#   1. C 级 ABI 自检（native/src/test/frame_test_x11.c）：创建/帧槽/文本/度量/
#      错误码/事件注入/关闭语义，不依赖仓颉运行时
#   2. 应用级（examples/counter）：启动 → 首帧抓像素 → 两条退出路径
#        a) 合成 WM_DELETE_WINDOW（有窗口管理器的场景）
#        b) 合成 Ctrl+Q（WSLg 这类没有标题栏关闭按钮的场景）
#      各自校验退出码 0 与日志中的正常退出标记
#
# 用法：
#   scripts/smoke.sh            # 先构建再冒烟
#   scripts/smoke.sh --no-build # 复用已有构建产物
# 环境变量：
#   SMOKE_TIMEOUT=8  等待应用退出的秒数上限
#   DISPLAY=:0       X 显示（WSLg 默认 :0）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BUILD=1
[ "${1:-}" = "--no-build" ] && BUILD=0
TIMEOUT="${SMOKE_TIMEOUT:-8}"

OUT="$ROOT/tmp_linux"
mkdir -p "$OUT"


if [ -z "${CANGJIE_HOME:-}" ]; then
  for candidate in "$HOME"/cangjie/*/cangjie /usr/local/cangjie; do
    if [ -x "$candidate/bin/cjc" ]; then CANGJIE_HOME="$candidate"; break; fi
  done
fi
export CANGJIE_HOME
export PATH="$CANGJIE_HOME/bin:$CANGJIE_HOME/tools/bin:$PATH"
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

if [ "$BUILD" -eq 1 ]; then
  bash "$ROOT/scripts/build.sh" >"$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
  ( cd "$ROOT/examples/list_demo" && cjpm build >>"$OUT/build.log" 2>&1 ) || { tail -30 "$OUT/build.log"; exit 1; }
  ( cd "$ROOT/examples/editor_demo" && cjpm build >>"$OUT/build.log" 2>&1 ) || { tail -30 "$OUT/build.log"; exit 1; }
  ( cd "$ROOT/examples/scroll_demo" && cjpm build >>"$OUT/build.log" 2>&1 ) || { tail -30 "$OUT/build.log"; exit 1; }
  ( cd "$ROOT/examples/table_demo" && cjpm build >>"$OUT/build.log" 2>&1 ) || { tail -30 "$OUT/build.log"; exit 1; }
fi

if [ -z "${DISPLAY:-}" ]; then
  echo "[smoke] DISPLAY 为空：需要在 X 会话（WSLg 默认 :0）中运行" >&2
  exit 1
fi

BIN="examples/counter/target/release/bin/main"
if [ ! -x "$BIN" ]; then
  echo "[smoke] 缺少 $BIN，先执行 scripts/build.sh" >&2
  exit 1
fi

gcc -O2 -o "$OUT/xcap" native/src/test/x11_capture.c -lX11
gcc -O2 -o "$OUT/xsend" native/src/test/x11_input.c -lX11
gcc -O2 -Wall -I native/include -o "$OUT/frame_test" native/src/test/frame_test_x11.c \
  -L native/cffi -lcw -lX11 -lfreetype -lXi -lXrandr -ldbus-1 -lpthread -lm

# ---- 第 0 层：仓颉单元测试（src/tests，纯逻辑、不需要显示环境） ----
UNIT_LOG="$OUT/unit.log"
if ! ( cd "$ROOT" && cjpm test >"$UNIT_LOG" 2>&1 ); then
  echo "[smoke] 单元测试失败：" >&2
  tail -40 "$UNIT_LOG" >&2
  exit 1
fi
UNIT_PASSED=$(sed -e 's/\x1b\[[0-9;]*m//g' "$UNIT_LOG" | grep -o 'PASSED: [0-9]*' | tail -1)
if ! sed -e 's/\x1b\[[0-9;]*m//g' "$UNIT_LOG" | grep -q 'FAILED: 0'; then
  echo "[smoke] 单元测试存在失败用例：" >&2
  tail -40 "$UNIT_LOG" >&2
  exit 1
fi
echo "[smoke] 单元测试通过（${UNIT_PASSED}）"

# ---- 第一层：C 级 ABI 自检 ----
ABI_LOG="$OUT/frame_test.log"
if ! timeout 40 "$OUT/frame_test" >"$ABI_LOG" 2>&1; then
  echo "[smoke] C 级 ABI 自检失败：" >&2
  tail -20 "$ABI_LOG" >&2
  exit 1
fi
if ! grep -q "frame_test_x11 PASSED" "$ABI_LOG"; then
  echo "[smoke] ABI 自检未见 PASSED 标记：" >&2
  tail -20 "$ABI_LOG" >&2
  exit 1
fi
echo "[smoke] C 级 ABI 自检通过"

# ---- 剪贴板闭环：App API 跨进程 set → get ----
CLIP_LOG="$OUT/clipboard.log"
if ! timeout 30 "$BIN" --clipboard-test >"$CLIP_LOG" 2>&1; then
  echo "[smoke] 剪贴板闭环失败：" >&2
  tail -20 "$CLIP_LOG" >&2
  exit 1
fi
if ! grep -q "match=true" "$CLIP_LOG"; then
  echo "[smoke] 剪贴板往返内容不一致：" >&2
  tail -20 "$CLIP_LOG" >&2
  exit 1
fi
echo "[smoke] 剪贴板闭环通过（App API set → get）"

# ---- 虚拟化列表：可见区间 / 越界夹取（list_demo 示例）----
LIST_BIN="examples/list_demo/target/release/bin/main"
if [ ! -x "$LIST_BIN" ]; then
  echo "[smoke] 缺少 $LIST_BIN，先构建 list_demo 示例" >&2
  exit 1
fi
LIST_LOG="$OUT/list.log"
if ! timeout 30 "$LIST_BIN" --list-test >"$LIST_LOG" 2>&1; then
  echo "[smoke] 虚拟化列表自检失败：" >&2
  tail -20 "$LIST_LOG" >&2
  exit 1
fi
if ! grep -q "\[list-test\] ok=true" "$LIST_LOG"; then
  echo "[smoke] 列表可见区间断言失败：" >&2
  tail -20 "$LIST_LOG" >&2
  exit 1
fi
echo "[smoke] 虚拟化列表通过（可见区间 0..12 / 夹取边界 / 行数切换）"

# ---- 多行编辑区：折行 / 插入 / 撤销（editor_demo 示例）----
EDITOR_BIN="examples/editor_demo/target/release/bin/main"
if [ ! -x "$EDITOR_BIN" ]; then
  echo "[smoke] 缺少 $EDITOR_BIN，先构建 editor_demo 示例" >&2
  exit 1
fi
EDITOR_LOG="$OUT/editor.log"
if ! timeout 30 "$EDITOR_BIN" --textarea-test >"$EDITOR_LOG" 2>&1; then
  echo "[smoke] 多行编辑区自检失败：" >&2
  tail -20 "$EDITOR_LOG" >&2
  exit 1
fi
if ! grep -q "\[textarea-test\] ok=true" "$EDITOR_LOG"; then
  echo "[smoke] 多行编辑区断言失败：" >&2
  tail -20 "$EDITOR_LOG" >&2
  exit 1
fi
echo "[smoke] 多行编辑区通过（折行 / 插入 / 撤销）"

# ---- 通用滚动容器：内容高 / 视口高 / 偏移夹取（scroll_demo 示例）----
SCROLL_BIN="examples/scroll_demo/target/release/bin/main"
if [ ! -x "$SCROLL_BIN" ]; then
  echo "[smoke] 缺少 $SCROLL_BIN，先构建 scroll_demo 示例" >&2
  exit 1
fi
SCROLL_LOG="$OUT/scroll.log"
if ! timeout 30 "$SCROLL_BIN" --scroll-test >"$SCROLL_LOG" 2>&1; then
  echo "[smoke] 滚动容器自检失败：" >&2
  tail -20 "$SCROLL_LOG" >&2
  exit 1
fi
if ! grep -q "\[scroll-test\] ok=true" "$SCROLL_LOG"; then
  echo "[smoke] 滚动容器断言失败：" >&2
  tail -20 "$SCROLL_LOG" >&2
  exit 1
fi
echo "[smoke] 通用滚动容器通过（内容高 / 视口高 / 偏移夹取）"

# ---- 表格与下拉框：行虚拟化区间 / 边界夹取 / 下拉取值（table_demo 示例）----
TABLE_BIN="examples/table_demo/target/release/bin/main"
if [ ! -x "$TABLE_BIN" ]; then
  echo "[smoke] 缺少 $TABLE_BIN，先构建 table_demo 示例" >&2
  exit 1
fi
TABLE_LOG="$OUT/table.log"
if ! timeout 30 "$TABLE_BIN" --table-test >"$TABLE_LOG" 2>&1; then
  echo "[smoke] 表格自检失败：" >&2
  tail -20 "$TABLE_LOG" >&2
  exit 1
fi
if ! grep -q "\[table-test\] ok=true" "$TABLE_LOG"; then
  echo "[smoke] 表格断言失败：" >&2
  tail -20 "$TABLE_LOG" >&2
  exit 1
fi
echo "[smoke] 表格与下拉框通过（500 行虚拟化 / 边界夹取 / 选项切换）"

# ---- 滚动条拖动：表格右侧滑块能拖（App 状态 → 布局 → 重绘 全链路）----
BAR_LOG="$OUT/bar.log"
"$TABLE_BIN" >"$BAR_LOG" 2>&1 &
BAR_PID=$!
for i in $(seq 1 20); do
  sleep 0.5
  grep -q "\[resize\]" "$BAR_LOG" 2>/dev/null && break
done
"$OUT/xsend" cangwu bar >/dev/null 2>&1
sleep 1
"$OUT/xsend" cangwu close >/dev/null 2>&1
sleep 1
kill "$BAR_PID" 2>/dev/null || true
wait "$BAR_PID" 2>/dev/null || true
if ! grep -q "\[bar\] table first=" "$BAR_LOG"; then
  echo "[smoke] 滚动条拖动失败：" >&2
  tail -20 "$BAR_LOG" >&2
  exit 1
fi
echo "[smoke] 滚动条拖动通过（$(grep -c "\[bar\] table first=" "$BAR_LOG") 次位移生效）"

# ---- 控件 API：禁用态/密码框/maxLength/程序化滚动（counter 示例的 --widget-test）----
WIDGET_LOG="$OUT/widget.log"
if ! timeout 40 "$BIN" --widget-test >"$WIDGET_LOG" 2>&1; then
    echo "[smoke] 控件 API 自检失败：" >&2
    tail -20 "$WIDGET_LOG" >&2
    exit 1
fi
if ! grep -q "\[widget\] ok=true" "$WIDGET_LOG"; then
    echo "[smoke] 控件 API 断言未通过：" >&2
    tail -20 "$WIDGET_LOG" >&2
    exit 1
fi
echo "[smoke] 控件 API 通过（maxLength / 文本 getter / 程序化滚动）"

# ---- 布局：padding / gap（纯几何，不依赖窗口） ----
LAYOUT_LOG="$OUT/layout.log"
if timeout 30 "$BIN" --layout-test >"$LAYOUT_LOG" 2>&1; then
    echo "[smoke] 布局通过（padding 内缩 / gap 间隔 / measure 含内边距）"
else
    echo "[smoke] 布局自检失败："
    tail -20 "$LAYOUT_LOG"
    exit 1
fi

# ---- 无障碍快照：名称/值/状态分开暴露（counter 示例的 --a11y-test）----
A11Y_LOG="$OUT/a11y.log"
if ! timeout 40 "$BIN" --a11y-test >"$A11Y_LOG" 2>&1; then
  echo "[smoke] 无障碍快照自检失败：" >&2
  tail -20 "$A11Y_LOG" >&2
  exit 1
fi
if ! grep -q "\[a11y-test\] ok=true" "$A11Y_LOG"; then
  echo "[smoke] 无障碍快照断言失败：" >&2
  tail -20 "$A11Y_LOG" >&2
  exit 1
fi
echo "[smoke] 无障碍快照通过（8 类控件的名称/值/状态）"

# ---- AT-SPI 桥：在私有会话总线上查询窗口树的子节点数（需要 dbus-run-session 与 gdbus）----
if command -v dbus-run-session >/dev/null 2>&1 && command -v gdbus >/dev/null 2>&1; then
  ATSPI_LOG="$OUT/atspi.log"
  timeout 40 dbus-run-session -- bash -c '
    export DISPLAY="${DISPLAY:-:0}"
    export CW_ATSPI_BUS=session
    "'"$BIN"'" >/dev/null 2>&1 &
    APP=$!
    sleep 3
    for i in 1 2 3 4 5; do
      out=$(gdbus call --session --dest org.cangwu.a11y \
        --object-path /org/a11y/atspi/accessible/root \
        --method org.a11y.atspi.Accessible.GetChildCount 2>/dev/null)
      if [ -n "$out" ] && [ "$out" != "(uint32 0,)" ]; then
        echo "[atspi] child_count=$out"
        kill $APP 2>/dev/null
        exit 0
      fi
      sleep 1
    done
    kill $APP 2>/dev/null
    exit 1
  ' >"$ATSPI_LOG" 2>&1 || {
    echo "[smoke] AT-SPI 桥查询失败：" >&2
    tail -10 "$ATSPI_LOG" >&2
    exit 1
  }
  if ! grep -q "^\[atspi\] child_count=(uint32 [1-9]" "$ATSPI_LOG"; then
    echo "[smoke] AT-SPI 桥未暴露子节点：" >&2
    tail -10 "$ATSPI_LOG" >&2
    exit 1
  fi
  echo "[smoke] AT-SPI 桥通过（D-Bus GetChildCount $(grep -o 'uint32 [0-9]*' "$ATSPI_LOG" | head -1)）"
else
  echo "[smoke] 跳过 AT-SPI 桥检查（缺少 dbus-run-session/gdbus）"
fi

# ---- AT-SPI 事件：点击后必须发出 PropertyChange（focused / accessible-name）----
if command -v dbus-monitor >/dev/null 2>&1 && command -v dbus-run-session >/dev/null 2>&1 && [ -x "$OUT/xsend" ]; then
  EV_LOG="$OUT/atspi-events.log"
  timeout 45 dbus-run-session -- bash -c '
    export DISPLAY="${DISPLAY:-:0}"
    export CW_ATSPI_BUS=session
    export CW_ATSPI_EVENTS=1
    dbus-monitor "type=signal,interface=org.a11y.atspi.Event.Object" > "'"$EV_LOG"'" 2>&1 &
    MON=$!
    sleep 0.5
    "'"$BIN"'" >/dev/null 2>&1 &
    APP=$!
    sleep 3
    "'"$OUT"'/xsend" cangwu demo >/dev/null 2>&1
    sleep 1.2
    "'"$OUT"'/xsend" cangwu close >/dev/null 2>&1
    wait $APP 2>/dev/null
    sleep 0.2
    kill $MON 2>/dev/null
    exit 0
  ' >/dev/null 2>&1 || true
  ev_count=$(grep -ac "member=PropertyChange" "$EV_LOG" 2>/dev/null || echo 0)
  if [ "${ev_count:-0}" -lt 1 ]; then
    echo "[smoke] AT-SPI 事件未发出：" >&2
    tail -10 "$EV_LOG" >&2
    exit 1
  fi
  if ! grep -aq 'string "accessible-name"' "$EV_LOG"; then
    echo "[smoke] AT-SPI 事件缺少 accessible-name：" >&2
    grep -a -A4 "member=PropertyChange" "$EV_LOG" | head -12 >&2
    exit 1
  fi
  if grep -aq 'string "focused"' "$EV_LOG"; then
    echo "[smoke] AT-SPI 事件通过（PropertyChange × ${ev_count}，含 focused 与 accessible-name）"
  else
    echo "[smoke] AT-SPI 事件通过（PropertyChange × ${ev_count}，含 accessible-name；focused 未触发，见文档已知限制）"
  fi
else
  echo "[smoke] 跳过 AT-SPI 事件检查（缺少 dbus-monitor 或 xsend）"
fi

# ---- 应用级（两条退出路径）----
app_round() {
  local mode="$1" shot="$2"
  local log="$OUT/app-$mode.log"
  "$BIN" >"$log" 2>&1 &
  local app=$!
  sleep 3
  if ! kill -0 "$app" 2>/dev/null; then
    echo "[smoke] ($mode) 应用启动后立即退出，日志：" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  "$OUT/xcap" cangwu "$OUT/$shot.ppm" >/dev/null
  python3 scripts/ppm2png.py "$OUT/$shot.ppm" "$OUT/$shot.png" >/dev/null
  local png_size
  png_size=$(stat -c%s "$OUT/$shot.png")
  if [ "$png_size" -lt 4000 ]; then
    echo "[smoke] ($mode) 截图过小（${png_size}B），疑似空白窗口" >&2
    kill "$app" 2>/dev/null || true
    exit 1
  fi
  "$OUT/xsend" cangwu "$mode" >/dev/null
  for _ in $(seq 1 $((TIMEOUT * 4))); do
    kill -0 "$app" 2>/dev/null || break
    sleep 0.25
  done
  if kill -0 "$app" 2>/dev/null; then
    echo "[smoke] ($mode) ${TIMEOUT}s 内没有退出" >&2
    kill "$app" 2>/dev/null || true
    exit 1
  fi
  local rc=0
  wait "$app" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "[smoke] ($mode) 退出码 $rc（期望 0），日志：" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  if ! grep -q "event loop exited with code 0" "$log"; then
    echo "[smoke] ($mode) 日志未见正常退出标记，日志：" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  if ! grep -q "\[resize\]" "$log"; then
    echo "[smoke] ($mode) 日志未见 resize 事件（事件链路未打通）" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  echo "[smoke] 退出路径 OK：$mode（截图 tmp_linux/$shot.png）"
}

app_round close smoke
app_round ctrlq smoke-ctrlq

echo "[smoke] OK：ABI 自检通过；首帧已绘制；WM_DELETE_WINDOW 与 Ctrl+Q 两条退出路径均退出码 0"
