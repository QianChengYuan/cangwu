# 苍梧（Cangwu）

基于仓颉（Cangjie）的声明式 GUI 框架（MVP 阶段）：**Win32** 与 **Linux/X11** 双平台，
光栅渲染内置 CPU 后端（可选 Skia），Windows 侧另有可选 UIA 无障碍桥。

- 声明式 UI：`Column/Row/Text/Button/TextInput/Checkbox/Slider`
- 双后端：内置 CPU 光栅（无外部依赖）、可选 Skia（`cw_skia.dll`，仅 Windows MVP）
- 无障碍：可选 UIA 桥（`cw_uia.dll`，仅 Windows），支持按钮 Invoke / 复选框 Toggle
- 单窗口、模态视图、DPI 感知、中文输入法（XIM/预编辑）
- 平台层统一走 C ABI（`native/include/cw/abi.h`），仓颉侧与平台解耦

## 平台与依赖

| 项 | Windows | Linux |
|---|---|---|
| 仓颉 SDK | 1.2.0（`cjc`/`cjpm` 在 PATH） | 1.2.0（`cjc`/`cjpm` 在 PATH） |
| 平台 | Windows x86_64 | Linux x86_64（X11；WSLg 可直跑） |
| C 工具链 | MinGW-w64 `gcc`（推荐，自动探测 `C:\msys64\ucrt64\bin\gcc.exe`）或 `clang`+`llvm-ar` | `gcc`/`cc`/`clang` + `ar` |
| 系统库 | 无（`gdi32`/`imm32` 随系统） | `libx11-dev`、`libfreetype-dev`（`sudo apt install libx11-dev libfreetype-dev`） |
| 字体 | 系统自带 | Fontconfig 目录下的任意 TTF/TTC；缺中文时可装 `fonts-wqy-microhei` |

首次 `cjpm build` 会由 `build.cj` 的 `pre-build` 钩子自动把当前平台的 `native/src/**/*.c` 编译成 `native/cffi/libcw.a`（发布包只带 C 源码）。之后再次构建会跳过；改了 C 代码删掉 `native/cffi/libcw.a` 与 `native/cffi/.built-*` 再构建即可。两个平台产物文件同名，切换平台时钩子会自动清掉对方的库、标记与目标文件，并在打包后用 `ar t` 校验成员只含本平台对象。

cjpm 会为参与构建的每个包执行它的 `build.cj`（工作目录是该包目录），所以从 `examples/**` 直接 `cjpm build` 也会触发根包的钩子，不必先回仓库根构建。构建脚本的 stdout 不进控制台，被重定向到 `<包>/build-script-cache/release/<包>/bin/script-log`——排查「钩子到底跑没跑」要读这个日志。

若链接报 `ld.lld: error: unknown file type: cw_x11.o`（或反过来在 Linux 上遇到 win32 对象），说明 `native/cffi` 里混着另一平台产物：删空 `native/cffi`（保留 `.gitkeep`）再 `cjpm build` 即可。

## 快速开始

### Linux

```bash
sudo apt install libx11-dev libfreetype-dev   # 首次
scripts/build.sh                              # 库 + examples/counter
cd examples/counter && ./target/release/bin/main
```

`build.sh` 会自动探测 `CANGJIE_HOME`（缺省 `~/cangjie/*/cangjie`），可用 `--lib-only`、`--example NAME` 调整目标。WSLg 下无需额外配置，`DISPLAY` 默认为 `:0`；纯服务器环境需自备 X（如 `Xvfb`）。WSLg 没有窗口标题栏，关闭窗口用 `Ctrl+Q`（或 `Ctrl+W`）；有标题栏的桌面直接用关闭按钮。

### Windows

```powershell
cjpm build
.\target\release\bin\main.exe
```

作为库使用：

```toml
[dependencies]
cangwu = { path = "<本仓库>" }
```

## 示例

| 示例 | 内容 |
|---|---|
| `examples/counter` | 按钮计数 + 输入框 + 复选框 + 滑块 + 模态视图 |
| `examples/list_demo` | `setView` 自定义视图 + 虚拟化列表（1000 项只画可见 12 行）|
| `examples/editor_demo` | 多行编辑区 `TextArea`（折行 + 可见行滚动 + 光标闪烁 + 撤销/剪贴板）|
| `examples/scroll_demo` | 通用滚动容器 `ScrollView`（按视口裁剪 + 滚动条 + 滚轮/偏移 API）|
| `examples/hello_counter` | 最小可运行入口（库化验证） |
| `examples/table_demo` | 表格组件示例 |

```bash
cd examples/counter && cjpm build && ./target/release/bin/main
cd examples/list_demo && cjpm build && ./target/release/bin/main
cd examples/editor_demo && cjpm build && ./target/release/bin/main
cd examples/scroll_demo && cjpm build && ./target/release/bin/main
cd examples/table_demo && cjpm build && ./target/release/bin/main
```

## 输入法与文本输入

- **默认不需要预输入**：中文等组合输入由输入法自己弹候选窗，上屏结果经 `TEXT` 事件交给界面，库使用者什么都不用做。
  Linux/X11 下默认用 `XIMPreeditNothing`（不占用预编辑回调），Win32 下由系统输入法窗口负责。
- 需要「输入框内联显示候选串」时再显式开启（Linux/X11 支持，Win32 只是接受调用不变行为）：

```cangjie
app.setImePreedit(true)    // 开启：平台层用 IME_PREEDIT 事件上报预编辑串，输入框内联绘制
app.setImePreedit(false)   // 关闭：恢复默认行为
```

  也可以在启动进程前设 `CW_IME_PREEDIT=1` 作为初始值。
- 输入框内容超出 3 行时，滚轮向前/向后翻，光标与本行文字只在框内可见区域内绘制，不会画到框外；光标被滚出视野时自动隐藏。

### 剪贴板与输入框编辑

```cangjie
app.copyToClipboard("文本")        // 写入系统剪贴板（X11 经 UI 线程设置 selection owner）
let t = app.clipboardString()      // 读取系统剪贴板（空剪贴板返回 ""）
```

输入框获得焦点后自带这些快捷键与交互：

| 操作 | 行为 |
|---|---|
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` | 复制 / 剪切 / 粘贴选中内容（无选区时 `Ctrl+C` 不起作用，`Ctrl+V` 插到光标处）|
| `Ctrl+Z` / `Ctrl+Y` | 撤销 / 重做（输入、删除、粘贴、Enter 换行都会记一步，栈上限 100）|
| `Shift+方向键` / `Home` / `End` | 扩展选区 / 跳到行首行尾 |
| 双击 | 选中双击处的词（中英混排按「≥0x80 连续段、字母数字下划线」切词）|
| 光标 | 获得焦点后 530 ms 闪烁，失焦立即隐藏 |

窗口最小客户区为 320×240 DIP（Win32 `WM_GETMINMAXINFO`、X11 `PMinSize`），更小的尺寸由窗口管理器拦下。

### 自定义视图与虚拟化列表

```cangjie
app.setListItems(items)   // 全量数据（Array<String>），只有可见行参与绘制
app.setListRows(12)       // 可见行数（行高固定 28 DIP）
app.setView(Some({ =>
    column([
        text("共 ${app.listItemCount()} 项"),
        listView(app.listItemsView(), app.listSelection(), app.listScrollIndex(), app.listRowCount(),
                 { i => app.setListSelection(i) })
    ])
}))
```

- 滚轮滚动、方向键 / PageUp·PageDown 移动选中行、Home/End 跳首尾、Enter 输出选中项，点击某行直接选中；
  选中行会自动保持在可见区间内（`setListSelection` 也遵循同样规则）。
- 绘制成本与数据量无关：`listVisibleRange()` 返回 `(首行, 末行, 总数)`，`listTextAt(i)` 取行文本。
- `listView` 的可见行高度由 `Element` 树固定，滚动只改首行下标，不重建整棵元素树。
- `app.setView(None)` 恢复内置演示页。

子节点超出视口的部分由**后端帧内裁剪**处理（`cw_frame_clip`）：Win32 走 `ExtTextOutW(ETO_CLIPPED)`，Linux 走 FreeType 光栅阶段的裁剪框，因此边界上的半行会被整齐裁断，不会画到容器外。

### 多行编辑区（TextArea）

```cangjie
app.setTextAreaText("第一行\n第二行")   // 初始内容
app.setView(Some({ => column([textArea("在这里输入……")]) }))

app.textAreaText()          // 当前全文
app.textAreaLineCount()     // 折行后的总行数
app.textAreaVisibleRange()  // (首行, 末行, 总行数)
app.insertTextArea("插入")  // 在光标处插入（工具栏/测试用）
app.undoTextArea()
app.setTextAreaRows(12)     // 可见行数（默认 10）
```

- 只绘制可见行：折行后的行数增长不影响绘制成本，右侧自动出现滚动条。
- 键盘：`Enter` 换行（不触发提交）、`↑↓` 保持列号移动、`PgUp·PgDn` 翻页、`Home·End` 行首尾、
  `Ctrl+A` 全选、`Shift+方向键` 扩展选区、`Ctrl+C/V/X` 剪贴板、`Ctrl+Z/Y` 撤销重做；光标 530ms 闪烁。
- 边界：一个窗口只支持一个多行区（与输入框同属 MVP 范围），双击不选词，不显示行号。

### 滚动容器（ScrollView）

```cangjie
app.setView(Some({ =>
    scrollView(children, 420.0, app.scrollOffset())   // 子元素、视口高（DIP）、首行偏移
}))

app.scrollContentHeight()   // 内容总高（DIP）
app.scrollViewportHeight()  // 视口高
app.scrollMax()             // 最大偏移 = max(0, 内容高 - 视口高)
app.setScrollOffset(120)    // 自动夹到 [0, scrollMax()]
```

- 子元素按 Column 规则纵向排列（间距 16 DIP），**超出视口的部分不绘制、也不可点**——裁剪矩形由内核
  写在 `LayoutNode.clipY0/clipY1` 上，渲染与 `hitTest` 共用同一份判定。
- 滚轮在视口内一次滚 40 DIP（`|delta| ≥ 3` 时 80），右侧 4 DIP 滚动条按内容比例显示。
- 状态由调用方持有（`app.scrollOffset()` 作为 `scroll` 参数传入），框架不隐藏滚动位置，便于做联动与持久化。
- 右侧滚动条**可拖动**（按住滑块上下拖；点轨道跳转），滚轮与键盘同样有效；条高按 内容高/视口高 比例计算，最小 18 DIP。
- 边界：一个窗口一个滚动容器；不支持嵌套滚动、惯性滚动与横向滚动。

### 控件状态与文本输入增强

### 主题与布局内边距

绘制颜色收敛到 `Theme`（`cangwu.ui` 包），默认值与早先的硬编码一致，不设置时画面不变：

```cangjie
let t = app.currentTheme().copy()   // 深拷贝，避免直接改到在用实例
t.accent = 0xFF33AA88               // 强调色
app.setTheme(t)                     // 返回旧主题，便于临时切换后恢复
```

`Theme` 覆盖窗口渐变（`bgTop`/`bgBottom`）、装饰条、文字（`text`/`textStrong`/`muted`/`subtle`）、按钮（`buttonBg`/`buttonTop`/`buttonText`）、容器（`panelBg`/`listBg`/`popupBg`/`trackBg`/`border`）、输入（`fieldBg`/`checkBg`/`checkBorder`）、选中与焦点（`selection`/`highlight`/`focusRing`）、禁用三色（`disabledBg`/`disabledTop`/`disabledText`）与滑块旋钮 `knob`。

容器支持内边距与子项间距：

```cangjie
column([text("标题"), text("正文")], gap: 8.0, padding: 12.0)
row([text("左"), text("右")], gap: 6.0, padding: 4.0)
```

边界：`padding` 只作用于 `column`/`row` 的直接内容框；渐变按通道线性插值（与原公式最多 1/255 的取整差异）；`Theme` 只作用于 CPU 后端的绘制，Skia 后端暂未接入。

### 范围滑块与只读输入框

```cangjie
var qty = 30.0
column([
    rangeSlider("数量", qty, min: 0.0, max: 100.0, step: 5.0, { v => qty = v }),
    textInput("只读内容", readOnly: true)
])
```

- `rangeSlider(label, value, min, max, step, onChange, enabled!)`：值域滑块。拖动、点击轨道、方向键（←/→）都会按 `step` 吸附并夹到 `[min, max]`；禁用态整体变灰；无障碍值以百分比暴露。
- 自检与取值：`app.rangeSliderValue()`、`app.rangeSliderStep()`、`app.rangeSliderSnap(v)`。
- `textInput(..., readOnly: true)`：只读输入框仍可聚焦、选择与复制（`Ctrl+C`），但屏蔽输入、退格、`Ctrl+X/V/Z/Y` 与换行；`app.textInputIsReadOnly()` 可查询。

```cangjie
button("禁用按钮", { => ... }, enabled: false)          // 禁用态变灰、点击无效
checkbox("禁用勾选", false, { b => ... }, enabled: false)
select(["A", "B"], 0, false, { i => ... }, enabled: false)

textInput("", placeholder: "请输入", maxLength: 32)      // 占位提示 + 输入上限
textInput("", password: true)                            // 逐字符显示为 •

app.setTextInputText("hello")     // 直接改文本（光标置末尾）
app.insertTextInput("!")          // 像键入一样插入（走 maxLength 限长）
app.textInputText()               // 读当前文本

app.setListEmptyText("暂无数据")   // 空态文案
app.scrollToListRow(120)          // 程序化滚动到指定行（夹取边界）
app.listScrollIndex()             // 当前首行偏移
app.tableScrollIndex()
```

边界：禁用态只覆盖按钮/复选框/下拉框（输入类控件没有禁用语义）；`maxLength` 按字符数计（0 表示不限）；`password` 只影响绘制，文本仍以明文保存在内存中。

### 表格与下拉框

```cangjie
app.setTableData(["编号", "名称", "状态", "数量"], rows)   // rows: Array<Array<String>>
app.setTableVisibleRows(11)                                // 只绘制可见行 + 表头
let (first, last, total) = app.tableVisibleRange()
app.setTableSelection(250)                                 // 自动滚动到可见区间
app.tableCellAt(499, 2)                                    // 单元格取值（越界返回 ""）

app.setSelectOptions(["名称升序", "名称降序", "数量多到少"])
app.setSelectIndex(1)
app.selectValue()                                          // "名称降序"
```

- 表格（`table(headers, rows, selected, scroll, visibleRows, onSelect)`）与列表同构：数据全量保存、
  只有 `[first, first+visibleRows)` 参与绘制；表头固定、行高 26 DIP、奇偶行底色、右侧按比例滚动条、点击按行选中。
- 下拉框（`select(options, selected, expanded, onSelect)`）展开时候选列表**叠加绘制在所有节点之上**，
  点击选项或 `↑↓ + Enter` 选择，`Esc` 收起；候选宽度不足时按宽度截断。
- 无障碍：表格暴露「N 行，选中第 M 行」，下拉框暴露当前值。
- 边界：表格列宽均分（暂无手工列宽/排序/多选）；下拉框不滚动、不支持分组。

### 平台能力（Linux/X11）

### 无障碍：Linux 的 AT-SPI 桥

窗口树会通过 D-Bus 暴露成 AT-SPI 形态的对象，读屏器/无障碍工具可直接查询：

```bash
# 应用连到 AT-SPI 总线时名字形如 org.cangwu.a11y.p<pid>
gdbus call --session --dest org.cangwu.a11y \
  --object-path /org/a11y/atspi/accessible/root \
  --method org.a11y.atspi.Accessible.GetChildCount
```

- 对象路径：`/org/a11y/atspi/accessible/root`（根，子节点为窗口内所有控件）与 `/0`…`/N`。
- 接口：`org.a11y.atspi.Accessible`（子节点数、第 N 个子节点、名称、描述、角色名、角色、接口表、状态、父节点）、
  `org.a11y.atspi.Socket.Embed`（注册中心接管）、`org.a11y.atspi.Application.GetLocale`、`Introspectable`。
- 总线选择顺序：`AT_SPI_BUS_ADDRESS` → 向 `org.a11y.Bus` 询问 → 会话总线；调试时可用
  `CW_ATSPI_BUS=session` 强制会话总线（此时名字固定为 `org.cangwu.a11y`，便于 `gdbus` 调用）。
- 环境依赖：`libdbus-1-dev`（Ubuntu）。没有 D-Bus 时会静默降级为纯内存快照，`--a11y-test` 仍可断言。
- 事件：窗口树变化时会发出 `org.a11y.atspi.Event.Object.PropertyChange`（签名 `siiv(so)`），
  三类 detail：`focused`（键盘焦点进出，节点 `state` 第 1 位）、`accessible-value`（值变化）、`accessible-name`（名称变化）。
  真实注册中心通过 `org.a11y.atspi.Registry.RegisterEvent` 订阅；自测时设 `CW_ATSPI_EVENTS=1` 直接打开，
  用 `dbus-monitor "type=signal,interface=org.a11y.atspi.Event.Object"` 观察。
- 边界：不发送 selection/state-changed 等其余事件；角色名为近似映射；`accerciser`/Orca 需要真实的 at-spi 总线（冒烟里用 `dbus-run-session` 自建）。

- **触摸输入**：通过 XInput2 接收 `XI_TouchBegin/Update/End` 并合成为指针事件，触摸屏点按与拖动能直接驱动现有控件（指针本身仍走 core 事件，避免同一动作重复投递）。
- **多屏 DPI**：未设置 `Xft.dpi` 时按 RandR 各显示器的物理尺寸估算缩放（取最清晰的一块），显示器热插拔/改分辨率会重算并通知界面。
- **调试**：`CW_DEBUG_X11=1` 打印 `[cw-x11] extensions randr=.. xi2=.. scale=..` 与 RandR 缩放变化。


### 无障碍属性

`App.accessibilitySnapshot()` 返回最近一帧发布的节点摘要（名称 / 值 / 状态分列），双平台都可断言：

```text
[a11y] kind=3 name=输入框 value=已输入内容 state=0
[a11y] kind=4 name=启用示例开关 value= state=1
[a11y] kind=5 name=音量 value=50% state=0
[a11y] kind=6 name=列表 value=6 项，选中第 1 项 state=0
[a11y] kind=7 name=多行编辑区 value=第一行… state=0
[a11y] kind=8 name=滚动区域 value=偏移 0 / 上限 120 state=0
```

- **名称与值分开**：控件名（如「输入框」）走 UIA `Name`，当前值走 `ValuePattern`（只读），
  不再把值拼进名称——屏幕阅读器读「输入框，值 abc」比读「输入框：abc」更准确。
- 状态位（复选框勾选）走 `TogglePattern`；按钮 `InvokePattern` 不变。
- 类型映射：1 按钮 / 3 编辑框 / 4 复选框 / 5 滑块 / 6 列表 / 7 文档 / 8 窗格 / 0 文本。
- Linux 侧 AT-SPI 桥已具备（树查询 + 焦点/值/名称事件）；Windows 走 UIA，`state` 位定义两端一致（0x1 勾选、0x2 焦点，`UIA_HasKeyboardFocusPropertyId` 读第 1 位）。



## 可选组件（Windows）

| 组件 | 作用 | 获取 |
|---|---|---|
| `cw_skia.dll` | Skia 光栅后端（`CW_BACKEND=skia`）| `scripts\build.ps1` 构建后复制 |
| `cw_uia.dll` | UIA 无障碍桥（名称/角色/Invoke/Toggle）| 需要 MSVC + Windows SDK，`build.ps1` 自动尝试 |

DLL 缺失时框架自动回退 CPU 后端 / 无无障碍（Linux 侧 UIA 符号为空实现），不影响运行。

## 构建与验证脚本

| 脚本 | 用途 |
|---|---|
| `scripts\build.ps1` | Windows 开发构建：clang 编 C → `libcw.a` → `cjpm build` → 复制可选 DLL |
| `scripts\smoke.ps1` | Windows 冒烟回归（默认跳过，`-Backend cpu\|skia\|both` 启用）|
| `scripts/build.sh` | Linux 开发构建：检查依赖 → `cjpm build` → 构建示例 |
| `scripts/smoke.sh` | Linux 冒烟回归：C 级 ABI 自检 + 应用级首帧抓像素 + `WM_DELETE_WINDOW`/`Ctrl+Q` 两条退出路径（`--no-build` 复用产物）|
| `scripts\new-app.ps1 -Name MyApp` | 从 `templates\app` 生成新工程 |
| `scripts\bench.ps1` | 冷启动 / 内存基准 |

Linux 冒烟脚本会把截图与日志写到 `tmp_linux/`（已 gitignore），失败时打印应用日志。

## 单元测试

`src/tests/` 下有纯逻辑单元测试（不建窗口、不需要显示环境），用仓颉自带测试框架跑：

```bash
cjpm test
```

| 文件 | 覆盖 |
|---|---|
| `src/tests/theme_test.cj` | `lerpColor` 端点与越界夹取、中点逐通道平均、`Theme` 默认色值、`Theme.copy()` 独立性 |
| `src/tests/layout_test.cj` | `column`/`row` 的 padding 内缩、gap 间隔、嵌套容器、`measure` 含内边距、空容器测高 |
| `src/tests/scroll_test.cj` | `layoutTreeWithScroll` 的 `scrollOf` 注入、子项随偏移上移、裁剪矩形、内容高度（`sel`） |

子项统一用 `spacer(h)`（`measure` 返回 `(0, h)`），因此测试不会触发字体度量，Windows 上也不需要窗口系统。
`scripts/smoke.sh` 与 `scripts/smoke.ps1` 都把它作为第 0 层，`cjpm test` 失败即整体失败。

## 持续集成

`.github/workflows/ci.yml` 分四层，前两层不需要仓颉 SDK：

| 作业 | 内容 |
|---|---|
| `native-linux` | gcc 编译 X11/FreeType 原生层 → `ar` 打包 → `xvfb-run` 跑 `frame_test_x11`（C 级 ABI 自检）|
| `native-windows` | MSYS2/UCRT64 的 gcc 编译 Win32 原生层并校验归档成员 |
| `cangjie-linux` | `.github/actions/setup-cangjie` 下载 SDK → `scripts/build.sh` → `scripts/smoke.sh`（Xvfb 下应用级冒烟）|
| `cangjie-windows` | 同上 → `scripts/build.ps1` → `scripts/smoke.ps1 -Backend cpu` |

仓颉 SDK 由仓库内的合成 action `.github/actions/setup-cangjie/` 下载：内置官方下载源（objectKey 与版本一一对应）与 SHA-256 校验，解压后按 `envsetup.sh` / `envsetup.ps1` 探测 `CANGJIE_HOME`，并把 `bin`、`tools/bin`、运行时库目录写入后续步骤的 `PATH`。
需要镜像或内网源时用仓库变量覆盖：`CANGJIE_SDK_URL_LINUX` / `CANGJIE_SDK_SHA_LINUX`、`CANGJIE_SDK_URL_WINDOWS` / `CANGJIE_SDK_SHA_WINDOWS`。
Windows runner 是 session 0（无可见桌面、96 DPI），冒烟脚本为此做了三处容错：坐标按实际客户区宽度换算缩放（本地 125% 与 CI 100% 都能命中控件）、`[resize]` 断言只校验逻辑尺寸 800×600、没有 `cw_uia.dll` 时 UIA 相关断言标记为 `skip` 而不是失败。若仍不稳定，可改为 self-hosted runner 或只保留 `native-windows` 的编译检查。

构建脚本在 Windows 上优先用 clang，找不到时回退到 `PATH` 里的 mingw gcc；`llvm-ar` 从 `CANGJIE_HOME/third_party/llvm/bin` 解析，所以 CI 不需要额外配置 LLVM。

### 平台层验证工具（Linux）

`native/src/test/` 下有三个小工具，在没有 `xdotool`/`xwd` 的 WSLg 环境里校验平台层：

```bash
gcc -O2 -o tmp_linux/xcap  native/src/test/x11_capture.c -lX11
gcc -O2 -o tmp_linux/xsend native/src/test/x11_input.c   -lX11
./tmp_linux/xcap  cangwu tmp_linux/shot.ppm    # 按 WM_CLASS 抓窗口像素
python3 scripts/ppm2png.py tmp_linux/shot.ppm tmp_linux/shot.png
./tmp_linux/xsend cangwu demo                  # 点击「点我 +1」并键入 ab
./tmp_linux/xsend cangwu resize                # 改窗口尺寸（验证整帧重绘）
./tmp_linux/xsend cangwu close                 # 模拟 WM 关闭按钮（WM_DELETE_WINDOW）
./tmp_linux/xsend cangwu ctrlq                 # 纯键盘退出（等价 Ctrl+Q，WSLg 场景）
```

`frame_test_x11.c` 是不经过仓颉、直接链 `libcw.a` 的 ABI 自检（27 项断言：ABI 版本、单实例 BUSY、帧槽格式/步长、fill/text/measure、剪贴板、post_cmd、run 返回值、销毁后 CLOSED 等）：

```bash
gcc -O2 -Wall -I native/include -o tmp_linux/frame_test native/src/test/frame_test_x11.c \
  -L native/cffi -lcw -lX11 -lfreetype -lpthread -lm
./tmp_linux/frame_test        # 末行 frame_test_x11 PASSED，退出码 0
```

## 已知限制

- Linux 侧只适配 X11：Wayland 后端、XI2 多指手势、`Xft.dpi` 之外的按屏 DPI 尚未做
- Linux 侧无无障碍桥（UIA 为空实现），无 Skia 后端
- Linux 剪贴板读取在 owner 无响应时 800 ms 后静默降级（返回 `CW_ERR_TIMEOUT`）
- Linux XIM 预编辑按 `XIMPreeditCallbacks` 回调上报，但尚未用真实中文输入法手工验证
- 单窗口模型；多窗口需 ABI 数组化（未做）
- 无鼠标捕获：拖拽窗口外松开会一直保持按下态
- 无障碍只覆盖按钮 Invoke / 复选框 Toggle
- Skia 后端每帧整帧重绘（不支持脏区）

设计文档：[docs/cangwu-design.md](docs/cangwu-design.md)

## 许可证

MIT，见 [LICENSE](LICENSE)。
