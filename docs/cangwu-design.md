# 苍梧（Cangwu）GUI 框架架构设计

> **事实基线：Cangjie SDK 1.2.0（`cjnative` 后端，本地实测 `cjc`/`cjpm` 均 1.2.0，`CANGJIE_HOME=C:\CodeTools\cangjie\cangjie_1.2.0`）、`dev-guide` 1.1.0 线上文档 + 语言手册；核对日期 2026-12-04。**
> 版本相关的断言集中见 §0.0；与后续 SDK 冲突时以目标版本文档为准，并回写 §7.3。
> 阅读顺序：§0 事实基线 → §1 总览 → §2 模块 → §3 机制 → §4 API → §5 跨平台/FFI → §6 风险 → §7 自检
> 标注约定：`[T1]` 文档可查证；`[T2]` 文档可查证但需平台 SDK 实测（框架侧未验证）；`[T3]` 文档未覆盖/框架未实现，需核对或立项。

---

## 0. 事实基线核对（先于一切设计）

**结论：本方案只使用文档可查证的机制。核对中推翻了上一版（v1.0）的三处断言——`common/specific` 存在、`os` 含 `iOS`、Android/iOS 已可交叉编译；并根据 M:N 调度事实重做了线程模型（§3.1）。**

### 0.0 版本 → 能力（一次性收敛版本相关断言）

| 能力 | 版本/来源 | 稳定性 | 本文用法 |
|---|---|---|---|
| **SDK 版本基线** | **1.2.0（`cjnative`）**；本地实测 `cjc` 1.2.0、`cjpm` 1.2.0（`Target: x86_64-w64-mingw32`，2026-12-04） | 稳定 | 本文所有 `[T1]` 结论以此版本为准；升级 SDK 须重跑 CI 的 `cjc --version` 断言与 §7.3 核对项 |
| `@When` + 7 个内置条件：`os`/`arch`/`env`/`backend`/`cjc_version`/`debug`/`test` | 1.1.0 dev-guide 条件编译章；**`env` 在本地 1.2.0 实测可用**（`x86_64-w64-mingw32` 命中 `env == "gnu"`） | 稳定 `[T1]` | 平台判别基线（§5.4） |
| `os` 取值 = `Windows`/`Linux`/`macOS`/**`iOS`**；移动/国产化平台由 `env` 表达 | 同上 | 稳定 `[T1]` | HarmonyOS→`env=="ohos"`，Android→`env=="android"` |
| `common` / `specific` 跨平台声明 | 1.1.0 dev-guide 跨平台章（1.2.0 延续，仍需 `--experimental`） | **实验性**（与 `@Frozen` 不兼容）`[T1]` | Phase 2 评估，MVP **不依赖** |
| 交叉编译：Win/Linux/macOS(x64)→Android，**API 23+**（1.2.0 实测；1.1.0 文档曾写 26+） | 1.1.0 dev-guide 交叉编译章 + 本机 1.2.0 Android 变体 SDK 实测 | 稳定 `[T1]` | §5.1 矩阵 |
| 交叉编译：macOS(aarch64)→iOS 真机/模拟器，**产物仅支持 `--output-type=staticlib`** | 同上 | 稳定 `[T1]` | §5.1、§5.10（静态链接默认正好匹配） |
| 用户态轻量线程，M:N 抢占式调度 | 语言手册并发章 | 稳定 `[T1]` | §3.1 线程模型前提 |

### 0.1 已确认可用的语言事实

| # | 事实 | 文档依据 | 级别 |
|---|---|---|---|
| F1 | `foreign` / `@C` 导出 / `CFunc` / `CPointer<T>` / `CString` / `CType` / `unsafe` / `inout` | FFI 文档 | T1 |
| F2 | `CFunc` Lambda **不能捕获变量**；回调须用 `@C` 顶层函数或不可捕获 Lambda | FFI 文档 | T1 |
| F3 | `@C` 仅修饰 `foreign` 函数、顶层非泛型函数、`struct`；`foreign` 不支持命名参数与默认值 | FFI 文档 | T1 |
| F4 | `inout` 仅用于 `CFunc` 调用处；实参须为 `var` 局部变量，**不能来源于 class 实例成员**；C 侧不得保存该指针 | FFI 文档 | T1 |
| F5 | `@CallingConv[STDCALL]` 用于 Win32 API | FFI 文档 | T1 |
| F6 | 宏须在 `macro package`；输入输出为 `Tokens`；`quote` + `$()`；`std.ast` 提供 AST 解析 | 宏文档 | T1 |
| F7 | `@When` 可修饰导入与除 `package` 外的声明；**不可嵌套**；**宏展开代码中出现 `@When` 会编译报错** | 条件编译文档 | T1 |
| F8 | 内置 7 条件；`os ∈ {Windows, Linux, macOS, iOS}`；`arch ∈ {x86_64, aarch64}`；`env ∈ {ohos, gnu, simulator, android, ""}`；三者共同确定交叉编译目标平台 | 条件编译文档 | T1 |
| F9 | M:N 抢占式轻量线程；`spawn` 返回 `Future<T>`；`Mutex`/`Condition`/`synchronized`/`Atomic*`/`ThreadLocal` | 并发文档 | T1 |
| F10 | **调用阻塞的外部函数会阻塞整个 native 线程**，阻止其调度其它仓颉线程 | 并发文档 | T1 |
| F11 | 主线程退出会杀死未完成的 `spawn` 线程 | 并发文档 | T1 |
| F12 | `std.collection.concurrent.LinkedBlockingQueue<E>`（`enqueue`/`dequeue`/`dequeue(timeout)`/`tryDequeue`） | 标准库文档 | T1 |
| F13 | `Resource`（`close`/`isClosed`）+ `try (r = ...) {}`；`~init()` 仅兜底 | 标准库文档 | T1 |
| F14 | **语言线程与 native 线程无一一绑定**：M 个语言线程在 N 个 native 线程上调度执行，同一语言线程不保证始终停留于同一 native 线程 | 并发文档 | T1 |
| F15 | `cjpm` 的 `[ffi.c]` 只链接**预编译** `.so`/`.a`；`[target.<triple>]` 做平台隔离 | cjpm 文档 | T1 |

### 0.2 上一版的三处错误（已纠正）

| 上一版写法 | 核对结果 | 本版处理 |
|---|---|---|
| 「官方文档中未找到 `common`/`specific`」→ §7.2 还写成了断言 | **存在**：1.1.0+ dev-guide 跨平台章给出 `public common func` / `public specific func`、同包内公共/平台代码、平台文件可依赖公共文件而不可反向、与 `private`/`const`/`foreign` 冲突、`specific` 实现覆盖 `common`、默认参数只能在一侧、命名参数须同名、**`@Frozen` 不支持**、编译需 `--experimental` 且分「common→chir → specific 引用 `--common-part-cjo`」两步。标注为**实验性功能** | 改为「1.1.0+ 提供、实验性、MVP 不依赖、Phase 2 评估」；删除 §7.2 的断言 |
| 「`os` 合法取值只有 `Windows/Linux/macOS`」 | **错误**：`os` 还包含 **`iOS`**；HarmonyOS/OpenHarmony 是 `os=="Linux" && env=="ohos"`，Android 是 `os=="Linux" && env=="android"`（官方映射表给出 12 行 target↔(arch,os,env)） | 按 `env` 判别移动/国产化平台；自定义 cfg 降级为旧版本兜底 |
| 「交叉编译组合仅 Linux→x86_64-windows-gnu；Android/iOS 未覆盖」 | **错误**：1.1.0 已支持 Win/Linux/macOS→Android API 26+，macOS(aarch64)→iOS 真机与模拟器（仅静态库产物），并给出 NDK sysroot 与 `libclang_rt.builtins` 的 `-L` 指定方式 | §5.1 矩阵按真实支持重写；iOS 仅静态库这一点反向印证了「静态链接默认」的 ABI 取舍 |

### 0.3 平台支持层级说明

语言工具链支持 ≠ 框架已实现。`os=="iOS"` 是合法条件，只说明语言层可编译到 iOS；窗口/事件/渲染链路仍需逐平台实现与实测。因此 §5.1 用「语言层 / 框架层」两列分别标注，不做越级承诺。

---

## 1. 一页式总览

### 1.1 定位

**苍梧是「桌面优先、自绘渲染、C 胶水、可嵌入」的原生 UI 框架。**

| 维度 | 结论 |
|---|---|
| 名称 | 苍梧（Cangwu），模块前缀 `cangwu`，C 符号前缀 `cw` |
| 定位 | 桌面全功能 + 可裁剪到轻量嵌入；移动端为可扩展目标而非首发承诺 |
| 目标用户 | ① 用仓颉写桌面工具/内部系统的团队；② 把仓颉能力包进既有 C/C++ 宿主的嵌入方；③ 验证仓颉 EDSL 能力的语言研究者 |
| 典型场景 | 开发工具与调试器面板、数据采集上位机、串口/网络调试工具、内部管理端、仿真控制台 |
| 渲染策略 | 自绘为主（Skia），系统级组件（菜单、文件对话框、IME 候选窗、托盘）走原生 |
| 并发模型 | **C 持有的专用 native UI 线程**（窗口/事件泵/present）+ 仓颉事件线程 + 仓颉光栅线程 + 工作池（§3.1） |
| 扩展方式 | `RenderBackend` / `Platform` / `Host` 三个接口可插拔；默认实现可整体替换 |

**明确不做（Non-goals）**

1. 不做浏览器：不实现 HTML/CSS/DOM，不引入 JS 引擎，不做「Web 技术栈跨端」。
2. 不做游戏引擎：不提供场景图、物理、骨骼动画与 ECS；只保证 2D UI 的常规帧率。
3. 不做热重载：静态编译到机器码、无 VM/字节码层，热重载需运行时支持，当前不具备 `[T3]`。
4. 不做「一次编写、像素级一致」的跨端承诺：自绘保证**语义与布局一致**，字体与系统控件外观随平台变化。
5. 不在 C 层写业务：C 只做窗口/事件/图形/系统服务，UI 描述与状态一律留在仓颉侧（§5.2）。

### 1.2 核心取舍（决策 / 理由 / 代价）

| # | 决策 | 理由 | 代价 |
|---|---|---|---|
| D1 | **桌面优先**，移动端后置 | 桌面窗口/事件/字体模型稳定，C 侧工作量可控；移动端需处理生命周期、软键盘、触摸手势、权限，成本是桌面的 2–3 倍 | 移动端生态启动晚 |
| D2 | **自绘为主 + 系统级原生组件** | 仓颉生态无现成原生控件绑定；自绘只需一套布局/绘制代码即可跨平台，语义一致；IME 候选窗/文件对话框/菜单无法自绘 | 无障碍与 IME 是长期短板（R2）；包体积增加 |
| D3 | **保留式（retained）UI 树 + 细粒度失效**，不做立即模式 | 保留式天然支持命中测试、无障碍树导出、动画与增量重绘；立即模式每帧重建全树，在静态编译语言里分配压力大 | 需 diff/复用逻辑与树的内存管理 |
| D4 | **单一扁平 C ABI**（POD + 整数句柄），不做 C++ 直连、不导出仓颉对象指针 | C++ ABI 跨编译器不稳定；扁平 ABI 可用 clang AST 自动生成绑定（§5.10）。iOS 侧只允许静态库产物，也要求 ABI 能被静态链接 | 表达力受限（无 union、无变长返回）；每次扩展要走版本协商 |
| D5 | **平台亲和性全部下沉到 C 持有的 native 线程** | 仓颉语言线程在 M:N 下可迁移（F14），无法承载 Win32/Cocoa 的线程亲和契约；而 C 线程不会迁移 | 多一个 native 线程；事件必须跨线程移交（§3.1） |

### 1.3 分层架构

```mermaid
flowchart TB
  subgraph L1["应用层（仓颉）"]
    A1["@View / 手写 builder"]
    A2["业务状态 State&lt;T&gt;"]
  end
  subgraph L2["框架层（仓颉，100% 源码级复用）"]
    B1["cangwu.core：几何 / 事件 / 布局 / 元素树 / 调度"]
    B2["cangwu.ui：组件库"]
    B3["cangwu.render：DisplayList + RenderBackend 接口 + CPU 参考光栅"]
  end
  subgraph L2b["平台抽象（仓颉）"]
    P1["cangwu.platform：Platform / Window / Clipboard / Ime【接口，复用】"]
    P2["platform-win32 / x11 / cocoa / ohos【实现，原生】"]
  end
  subgraph L3["绑定层（仓颉，唯一允许 unsafe）"]
    C0["cangwu.ffi：foreign 声明 / @C struct 镜像 / 回调跳板 / 错误码映射"]
  end
  subgraph L4["胶水层（C / C++，持有 UI 线程）"]
    D1["cw_win32 / cw_x11 / cw_cocoa / cw_ohos：窗口·事件泵·DPI·IME·present"]
    D2["cw_skia：光栅与 GPU 提交"]
    D3["系统服务：字体枚举 / 剪贴板 / 文件对话框"]
  end
  subgraph L5["系统"]
    E1["OS 窗口系统 + 图形驱动 + 字体服务"]
  end
  L1 --> L2 --> L3
  L2 --> P1 --> P2
  L3 --> L4 --> L5
```

> **接口可复用、实现不可复用**：`cangwu.platform` 只有接口与工厂，属于 L2 复用层；`platform-*` 是每平台一份的原生适配包，与 `native/src/*` 一一对应。

数据流三条：**事件上行**（C UI 线程回调 → ffi 跳板 → 并发队列 → 仓颉事件线程）、**帧下行**（事件线程录制 DisplayList → 光栅线程写帧槽 → C UI 线程原子交换后 present）、**命令旁路**（标题、游标、剪贴板写入经命令队列进入 C UI 线程执行）。

---

## 2. 模块划分与职责

**结论：六个跨平台仓颉包 + 一个宏包 + 每平台一个适配包 + 一棵 C 源码树；`unsafe` 被物理限制在 `cangwu.ffi` 一个包内。**

### 2.1 包职责

| 包 | 职责 | 允许 `unsafe` | 依赖 | 可测试性 |
|---|---|---|---|---|
| `cangwu.core` | 几何、`Constraints`、布局、元素树、事件类型、`State<T>`、调度器、`DisplayList` | 否 | 仅标准库 | 纯逻辑，headless 单测 |
| `cangwu.ui` | 组件库、builder 支撑、主题 | 否 | `core` | 假后端快照测试 |
| `cangwu.render` | `RenderBackend` 接口、图元、文本整形接口、CPU 参考光栅 | 否 | `core` | Golden Test |
| `cangwu.render.skia` | Skia 后端 | 经 `ffi` 间接 | `render`、`ffi` | 需图形环境 |
| `cangwu.platform` | `Platform`/`Window`/`Clipboard`/`Ime` 接口、工厂、事件归一化 | 否 | `core`、`ffi` | 接口可 mock |
| `cangwu.platform.{win32,x11,cocoa,ohos}` | 每平台适配（多为薄封装，重活在 C） | 否 | `platform`、`ffi` | 平台集成测试 |
| `cangwu.ffi` | 全部 `foreign` 声明、`@C struct` 镜像、`@C` 回调跳板、状态码→异常、句柄表 | **是（唯一）** | 标准库 | C 桩库单测 |
| `cangwu.macros` | `macro package`：`@View`（Phase 2）、`@Style`（可选） | — | `std.ast` | 宏展开快照测试 |
| `native/` | C/C++ 胶水层与 Skia 构建 | — | — | C 单测 + 集成测试 |

**为什么把 `unsafe` 关进一个包**：`unsafe` 有传染性（调用 `unsafe` 函数须在 `unsafe` 上下文）。FFI 声明若散落各处，上层为调用要层层加 `unsafe`，等于没有边界。集中到 `cangwu.ffi` 并用 `internal` 修饰导出，可让**其它包在语法层面写不出 FFI 调用**，评审只需审一个包。

### 2.2 目录与 cjpm 组织

```
cangwu/
├── cjpm.toml                      # [workspace] 根：只列跨平台可构建成员
├── core/  ui/  render/  render-skia/  platform/  ffi/  macros/
├── platform-win32/  platform-x11/  platform-cocoa/  platform-ohos/
├── apps/hello/
└── native/
    ├── include/cw/abi.h           # 唯一对外 C 头文件
    ├── src/common/                # 平台无关：UI 线程、事件队列、帧槽、命令队列
    ├── src/win32| x11| cocoa| ohos/
    └── third_party/skia/
```

根 `cjpm.toml`：

```toml
[workspace]
# 只列「任意平台都能构建或空实现能构建」的包
members = ["core", "ui", "render", "render-skia", "platform", "ffi", "macros"]
build-members = ["core", "ui", "render", "render-skia", "platform", "ffi", "macros"]
```

`platform-win32` / `platform-x11` / `platform-cocoa` / `platform-ohos` **刻意不进根 members**：它们依赖各自平台的系统头文件与 C 库，纳入 workspace 会让其它平台 `cjpm build` 直接失败。它们由应用的 `[target.*].dependencies` 按目标平台选择性引入（§5.4）。

`cangwu.ffi/cjpm.toml`：

```toml
[package]
cjc-version = "1.2.0"        # 以目标 SDK 实际版本为准，CI 用 cjc --version 断言
name = "cangwu.ffi"
version = "0.1.0"
output-type = "static"

[ffi.c]
cw = { path = "../../native/build/win32/lib" }   # 只链接预编译产物
```

> `[ffi.c]` 不编译 C 代码，只把预编译库加入链接（F15）。构建顺序固定为：C 库 → 仓颉包。

### 2.3 依赖方向约束（可验收）

```
apps → ui → core
apps → platform-<plat> → platform → core, ffi
ui   → core, render(接口)
render-skia → render, ffi
ffi  → （仅标准库）
```

硬规则：`core` 不依赖 `render`/`platform`/`ffi`（保证无图形环境可单测）；`ui` 只依赖接口不依赖具体后端；无反向依赖；依赖图出现环时 `cjpm build` 直接报错。

---

## 3. 关键机制

### 3.1 线程模型与事件流

**结论：仓颉语言线程不能承载平台线程亲和。UI 主循环整体下沉到 C 持有的专用 native 线程；仓颉侧只做「消费事件 → 计算 → 录制 → 软件光栅」，全部与亲和性无关。**

#### 3.1.1 为什么不能用仓颉主线程当「UI 线程」

- 仓颉采用 **M:N 抢占式**线程模型（F14）：M 个语言线程在 N 个 native 线程上调度，语言线程与 native 线程**没有一一绑定关系**；即使不做显式迁移，也不能假设同一语言线程始终在同一个 native 线程上执行。
- Win32 要求窗口创建与消息泵同线程；Cocoa 要求 `NSApplication` 跑在主线程；图形上下文同样有线程亲和。
- 因此「把一个仓颉线程钉在某个 native 线程上」在当前语言能力下无法表达；上一版基于「主线程稳定映射」的推导（以及由此设计的「有界阻塞泵」）整体作废。
- 相反，**C 侧 `pthread_create`/`CreateThread` 出来的 native 线程不会迁移**，是唯一能承载亲和契约的载体。这就是 D5。

#### 3.1.2 线程划分

| 线程 | 由谁创建 | 职责 | 禁止 |
|---|---|---|---|
| **C UI 线程** | C（`cw_app_create` 内） | 建窗、消息泵、输入/IME 处理、DPI 变化、帧槽原子交换与 present、执行命令队列 | 执行业务逻辑；等待仓颉计算 |
| **仓颉事件线程** | 仓颉 `spawn` | 消费事件队列、分发、状态更新、布局、录制 `DisplayList`、投递光栅任务 | 直接调任何窗口/图形 API |
| **仓颉光栅线程** | 仓颉 `spawn` | 纯内存光栅：DisplayList → 帧槽像素 | 触碰元素树与 `State` |
| 工作池 | 仓颉 `spawn` | 文本整形、图片解码、IO | 改 UI 状态 |
| 仓颉主线程 | 进程 | `App.run()` → `cw_app_run` 阻塞等待退出；退出时 join 上面各线程 | 参与 UI 计算 |

代价（明确写出）：`cw_app_run` 阻塞会占用 1 个 native 线程（F10），M:N 可用度从 N 降为 N-1。若应用需要更多并行，可在 `spawn` 出的语言线程里调用 `cw_app_run`，主线程继续做别的事（回调与队列不依赖调用者线程）。

> **实现现状（v1.12）**：当前 `src/` 中不存在任何 `spawn`。MVP 的仓颉侧直接在 C 回调里同步完成「事件分发 → 状态更新 → 光栅 → submit」，即上表的「仓颉事件线程 / 光栅线程 / 工作池」尚未落地——本表是目标模型。落地顺序：Phase 0 先在回调里直算（已实现并实测），Phase 1 把光栅搬到独立语言线程、用 `std.collection.concurrent.LinkedBlockingQueue` 与 C UI 线程交接（V6 已验证该队列可用），事件线程/布局则继续在回调里做。

#### 3.1.3 事件流

```mermaid
sequenceDiagram
  participant OS as OS 事件源
  participant CU as C UI 线程（native）
  participant F as cangwu.ffi 跳板
  participant Q as 事件队列（LinkedBlockingQueue）
  participant ET as 仓颉事件线程
  participant RT as 仓颉光栅线程
  OS-->>CU: 系统消息
  CU->>CU: 归一化为 cw_event（逻辑像素 / 纳秒 / KeyCode）
  CU->>F: cb(app, &cw_event)（在 C UI 线程上同步调用）
  F->>F: unsafe 值拷贝 → 仓颉值类型
  F->>Q: enqueue(Event)（非阻塞，失败计数）
  ET->>Q: dequeue() → 分发 → State 更新 → 布局 → 录制
  ET->>RT: 投递 FrameSnapshot
  RT->>CU: cw_frame_acquire / 写像素 / cw_frame_submit（原子换槽 + 唤醒泵）
  CU->>OS: present
```

要点：
- **C → 仓颉只传值**：跳板 `unsafe { ev.read() }` 复制为值类型，指针随即失效（符合 F4）。
- **回调必须极短**：它运行在 C UI 线程上，且是「外部线程进入仓颉运行时」。回调内不做状态计算、不做分配密集操作，只入队 + 唤醒。
- **外部线程进入运行时**：C 线程不是仓颉运行时创建的线程。语言手册未给出该场景的线程注册要求，因此把回调限制在「值拷贝 + 并发队列 enqueue」范围内，不使用 `ThreadLocal`、不依赖线程身份。**此项列为待核对（§7.3）。**
- **单轮 drain 上限** 256 条，避免高回报率鼠标移动饿死帧。
- **C UI 线程可无限阻塞在消息泵**：它不参与 M:N 调度，不再需要上一版的「有界阻塞」技巧；帧就绪由 `cw_frame_submit` 通过平台原生方式唤醒（`PostMessage`/`eventfd`/`dispatch_source`）。

> 队列实现细节（1.2.0 实测）：`LinkedBlockingQueue` 位于 `std.collection.concurrent`（不在 `std.collection`）；`enqueue` 已弃用，编译器提示改用 `add`；`dequeue` 可用。

#### 3.1.4 关闭顺序（防 F11）

`App.close()` → 命令队列投递 `CW_CMD_CLOSE` → C UI 线程销毁窗口、泵返回 → `cw_app_run` 返回退出码 → 仓颉侧向光栅/事件线程投递 `Quit` 并 `Future.get()` 等待 → `cw_app_destroy` → 返回。

### 3.2 渲染管线

**结论：UI 逻辑只产出不可变 `DisplayList`；光栅只在仓颉线程写内存；只有 present 与上下文管理在 C UI 线程。**

| 阶段 | 所在线程 | 产物 | 失败处理 |
|---|---|---|---|
| 1. 构建 | 仓颉事件线程 | 新元素树（与旧树 diff） | 组件抛异常 → ErrorBoundary 占位 |
| 2. 布局 | 仓颉事件线程 | 每个元素 `Rect` | 约束溢出 → 夹紧并告警 |
| 3. 录制 | 仓颉事件线程 | `DisplayList`（不可变图元数组 + 资源引用） | 资源缺失 → 占位图 |
| 4. 移交 | 事件线程→光栅线程 | `FrameSnapshot{frameId, list, scale}` | 队列满 → 丢弃旧帧（保最新） |
| 5. 光栅 | 仓颉光栅线程 | 帧槽像素（`cw_frame_acquire` 借出的缓冲） | 尺寸不匹配 → 丢弃该帧 |
| 6. 提交 | 光栅线程 → C UI 线程 | 原子换槽 + 唤醒 | 泵未运行 → 帧挂起至下次唤醒 |
| 7. present | C UI 线程 | swap buffers | 设备丢失 → CPU 路径重建（Phase 2 GPU） |

**帧槽协议**（跨线程唯一共享内存）：C 分配 2 个 slot，每 slot 为 `{ pixels, w, h, stride, format, state }`。光栅线程 acquire 一个空闲 slot（C 侧 mutex 保护槽表）→ 写满 → submit 置 `READY` 并唤醒泵；C UI 线程在泵循环里取最新 `READY` slot present，之后置 `FREE`。UI 线程从不等待 present，present 也从不等待 UI。

**为什么先做 CPU 光栅**：GPU 上下文与线程亲和、设备丢失、驱动差异是主要风险来源（R3）。CPU 路径只涉及内存写，天然适配跨线程帧槽；在 800×600（§4.1 默认尺寸）下足以覆盖 §6 的帧耗时口径。

### 3.3 状态更新与重绘

**结论：`State<T>` 读取即订阅、写入即标脏；订阅按组件代际管理并显式注销；写入只允许发生在事件线程，跨线程一律走命令队列。**

```cangjie
public class State<T> {
    private let lock = Mutex()
    private var current: T
    private var generation: UInt64 = 0
    private var subs: ArrayList<Sub> = ArrayList<Sub>()

    public init(initial: T) { this.current = initial }

    public prop value: T {
        get() {
            Scheduler.trackRead(this)      // 登记到当前构建上下文，并记录代际
            return this.current
        }
    }

    public func set(next: T): Unit {
        Scheduler.assertOnEventThread()    // 见下方并发规则，禁止跨线程写
        this.current = next
        this.generation += 1
        let snapshot = this.subs.clone()   // 快照后通知，回调中增删订阅不破坏遍历
        for (s in snapshot) { s.invalidate() }
    }

    public func update(f: (T) -> T): Unit { this.set(f(this.current)) }

    internal func subscribe(onInvalidate: () -> Unit): Sub {   // 返回可注销句柄
        let s = Sub(this.generation, onInvalidate)
        this.subs.add(s)
        return s
    }

    internal func unsubscribe(sub: Sub): Unit {
        this.subs.removeIf { it => it.id == sub.id }
    }
}
```

| 环节 | 机制 | 理由 / 代价 |
|---|---|---|
| 依赖收集 | 构建期 `Scheduler` 在 `ThreadLocal` 保存当前构建上下文；`value` 读取时登记 | 免手写 `setState`；`ThreadLocal` 是标准库能力（F9） |
| 订阅注册 | 组件首次构建时 `subscribe { => markDirty(this) }`，把句柄存进组件字段 | 上一版遗漏了这一步，导致「有订阅者但无人注册」 |
| 注销 | 组件卸载 / diff 判定为移除时 `unsubscribe`；重建复用同一节点时不重复注册 | 否则闭包与失效累积（内存与无效重绘） |
| 代际 | `Sub.generation` 与 `State.generation` 比较，落后即失效，重建时重注册 | 简化「重建后旧订阅」的迁移，避免逐条 diff 订阅 |
| 并发 | `set` 断言在事件线程；跨线程只允许 `App.postCommand` | `subs` 是普通 `ArrayList`，多写必然竞争；用断言把错误暴露在测试期 |
| 帧合并 | `set` 只置脏标记；事件处理结束后统一 `requestFrame` | 一次点击改 10 个状态只重绘一次 |
| 帧驱动 | `requestFrame` → `cw_app_post_cmd(CW_CMD_INVALIDATE)` | 空闲时 C 泵阻塞，零 CPU 轮询 |
| 重建粒度 | 组件（函数）级，重建后与旧子树 diff 复用 | 粒度由「拆组件」控制 |

**明确差异**：这是**拉取式重建**（失效 → 重建组件 → diff），不是逐节点推取式更新。代价是重建成本随组件粒度增长；收益是无需维护细粒度依赖图，且「一次状态变更 = 一次组件函数调用」可断言。

### 3.4 布局算法

**结论：单遍约束下传 + 单遍尺寸上传的 measure/place 两阶段；约束只有四种；不做多遍内在尺寸求解。**

| 阶段 | 方向 | 输入 | 输出 |
|---|---|---|---|
| measure | 父 → 子 | `Constraints(minW, maxW, minH, maxH)` | 子 `Size` |
| place | 父 → 子 | 父已定尺寸 + 布局参数 | 子 `Rect`（绝对坐标） |
| paint | 父 → 子 | 已定 `Rect` + 裁剪 | 图元追加到 `DisplayList` |

- **tight**：`min == max`（如 `Expanded`）；**loose**：`min == 0`；**unbounded**：`max = ∞`，仅滚动容器单轴使用，遇 unbounded 时文本按最大宽度换行并报溢出；**bounded**：常规。
- 单次布局 O(n)，n 为脏子树节点数。
- 文本测量是唯一重成本项，按 `(text, style, maxWidth)` 做 LRU 缓存；**命中率以 §6 的列表滚动基准测试实测**，不预设数字。
- 不支持 CSS Grid、多遍 shrink-to-fit、基于内容的自动列宽：多遍求解把复杂度从 O(n) 推到 O(n·k) 且失败语义不稳；需要时用显式 `Layout` 组合表达。

### 3.5 内存与生命周期

**结论：仓颉对象由 GC 管；C 侧资源必须显式 `close()`；跨边界不转移所有权；C 侧永不持有仓颉对象指针。**

| 对象 | 所有者 | 释放 | 兜底 |
|---|---|---|---|
| 元素树 / `State` / `DisplayList` | 仓颉 GC | 自动 | — |
| C UI 线程 / 窗口 / surface / 帧槽 | C 堆 | `cw_app_destroy` 统一回收 | `~init()` 中调用并 WARN |
| 回调 token 表项 | 仓颉 `HashMap<UInt64, Handler>` | destroy 时移除 | 进程退出清空 |
| 传入 C 的 `inout` 临时指针 | 栈 | 调用返回即失效 | ABI 契约禁止保存 |

三条硬规则（可作 review checklist）：

1. **不转移所有权**：C 不返回需仓颉释放的指针，也不接管仓颉分配的内存；跨边界字符串/数组一律「调用方提供缓冲 + 被调方写入」。
2. **不导出对象地址**：`void*` 只承载整数 token，绝不承载仓颉对象地址（GC 可能移动对象，且引用外传无安全语义）。
3. **可重入保护**：`close()` 幂等；关闭中到达的事件丢弃并计数；destroy 后任何 `cw_*` 返回 `CW_ERR_CLOSED`。

---

## 4. 关键 API 与 Hello Window

### 4.1 公开 API 骨架

```cangjie
package cangwu.ui

public abstract class Widget {
    public func measure(c: Constraints): Size
    public func place(origin: Point): Unit
    public func paint(canvas: Canvas): Unit
}

public class App <: Resource {
    public init(spec: WindowSpec, root: () -> Widget)
    public func run(): Int64            // 阻塞：内部调用 cw_app_run，直到窗口关闭
    public func post(f: () -> Unit): Unit         // 线程安全：投递到仓颉事件线程执行
    public func postCommand(cmd: Command): Unit   // 线程安全：入命令队列并唤醒 C UI 线程
    public func isClosed(): Bool
    public func close(): Unit
}

public class WindowSpec {
    public let title: String
    public let width: Float64          // 默认 800
    public let height: Float64         // 默认 600
    public let resizable: Bool
    public init(title!: String = "", width!: Float64 = 800.0,
                height!: Float64 = 600.0, resizable!: Bool = true)
}
```

> `App.postCommand` 的语义是「入队 + 唤醒 C UI 线程」，**不是**「在某个 UI 线程执行」。需要更新状态时改投 `App.post(f)`，由仓颉事件线程执行 `f`。

### 4.2 最小可运行示例

**MVP 用手写 builder**（`@View` 宏降为 Phase 2，见 §4.3）。

```cangjie
package hello

import cangwu.core.*
import cangwu.ui.*

func counterView(count: State<Int64>): Widget {
    let root = Column(spacing: 12.0)
    root.add(Text("你好，苍梧"))
    root.add(Text("计数：${count.value}"))          // 插值字符串 + prop 读取（读取即订阅）
    root.add(Button("+1") { =>
        count.update { n => n + 1 }                 // 泛型方法 + 尾随 Lambda + 闭包捕获
    })
    return root
}

main(): Int64 {
    let count = State<Int64>(0)                     // 泛型 + 类型推断
    let app = App(WindowSpec(title: "Hello, 苍梧")) { => counterView(count) }
    return app.run()
}
```

#### 语言特性 → 设计意图（硬性要求 1）

| # | 仓颉特性 | 框架如何用 | 收益 | 代价/边界 |
|---|---|---|---|---|
| 1 | 尾随 Lambda | 容器组件接收 `children: (Builder) -> Unit` | 树形结构源码可见 | 深层嵌套缩进深 |
| 2 | 词法宏 + `quote`（Phase 2） | `@View` 消解 builder 样板 | 语法接近声明式 UI | 见 §4.3 的三条硬约束 |
| 3 | ADT + 模式匹配 | `Event`/`Msg` 用 `enum`，分发用 `match` | 新增变体编译器强制处理 | 枚举扩展需全量重编译 |
| 4 | 静态强类型 + 泛型 + `where` | `State<T>`、`where T <: CType` | 属性/约束错误编译期暴露 | 泛型实例化增加元数据 |
| 5 | 轻量线程 `spawn` + `Future` | 事件线程/光栅线程/工作池 | UI 不被光栅与 IO 阻塞 | 共享堆仍需同步；主线程退出杀线程（F11） |
| 6 | `LinkedBlockingQueue` | 事件与帧移交 | 天然背压；无锁实现 | 需定义「满则丢旧帧」策略 |
| 7 | 接口 + `extend` | `RenderBackend`/`Platform` 可插拔 | 换后端不改上层 | 虚调用开销（可忽略） |
| 8 | `@When` + `env` | 平台实现选择 | 单仓多平台 | 不可嵌套、不可出现在宏展开代码（F7） |
| 9 | 操作符重载 | `Vec2 + Vec2`、`Rect * Scale` | 几何代码可读 | 限定在几何模块 |
| 10 | `Option` + `if-let` | 命中测试、可选属性 | 消除空指针类错误 | 需 `?.`/`??` 习惯 |
| 11 | `Resource` + try-with-resources | `App`/`Window` 确定性释放 | 不依赖 GC 时机 | 忘记 `close` 仍泄漏（WARN 兜底） |
| 12 | `prop` / `mut prop` | 只读状态、可写布局参数 | 访问语法自然 | `mut prop` 须与失效机制对齐 |

### 4.3 `@View` 宏：定位、契约与延后理由

**结论：`@View` 降为 Phase 2；MVP 用手写 builder。理由是词法宏拿不到类型信息，无法可靠区分「组件表达式」与 `let`/`if`/赋值语句。**

| 项 | 内容 |
|---|---|
| 可用信息 | 词法宏输入输出均为 `Tokens`（F6），`std.ast` 只做**语法**解析，没有类型检查结果 |
| 由此的硬约束 | 不能判断 `foo()` 是组件还是普通函数调用；不能判断 `x = 1` 是赋值还是构造；不能用类型决定是否包 `add()` |
| 因此的契约 | 只匹配 **`Ident(...)` 与 `Ident(...) { ... }` 形态**的表达式语句，包装为 `__scope.add(...)`；**其余语句（`let`/`var`/`if`/`while`/`match`/赋值/`return`）原样保留**，不递归进语句内部 |
| 诊断 | 遇到不支持的形态用 `diagReport` 主动报错并给出替代写法，不静默放行 |
| 展开等价 | 对示例必须逐语句等价于 §4.2 的手写版；在 `macros/` 用展开快照测试锁定 |
| 待核对 | `std.ast` 中尾随闭包表达式节点的确切类型名（§7.3） |

### 4.4 C ABI v1（唯一对外头文件）

```c
/* native/include/cw/abi.h — 苍梧 C ABI v1 */
#ifndef CW_ABI_H
#define CW_ABI_H
#include <stdint.h>
#include <stddef.h>

/* 实现现状（v1.12）：native/include/cw/abi.h 的实际定义——
   默认不导出任何符号；仅 -DCW_BUILD_DLL 时 __declspec(dllexport)；
   CW_CALL 为 __cdecl（1.2.0 实测；x64 下与 stdcall 无差异，32 位/armv7 以本宏为准）。 */
#if defined(_WIN32)
#  define CW_CALL __cdecl
#else
#  define CW_CALL
#endif
#ifndef CW_API
#  define CW_API
#endif

#define CW_ABI_VERSION 1u

typedef int32_t cw_status;
enum {
    CW_OK = 0, CW_ERR_INVALID = -1, CW_ERR_UNSUPPORTED = -2, CW_ERR_PLATFORM = -3,
    CW_ERR_NOMEM = -4, CW_ERR_CLOSED = -5, CW_ERR_THREAD = -6, CW_ERR_TIMEOUT = -7,
    CW_ERR_BUSY = -8, CW_ERR_QUEUE_FULL = -9, CW_ERR_BUFFER = -10
};

/* 事件：扁平定长 POD，禁用 union，便于仓颉 1:1 镜像 */
typedef struct cw_event {
    uint32_t size;        /* = sizeof(cw_event)，版本协商 */
    uint32_t kind;        /* CW_EV_* */
    uint64_t ts_ns;       /* 单调时钟 */
    uint64_t window;      /* 窗口 token */
    int32_t  a, b, c, d;  /* 语义由 kind 决定 */
    float    fx, fy;      /* DIP 坐标（= 物理 a/b ÷ scale，C 负责换算，见 V19） */
    uint32_t flags;       /* 修饰键 / 按钮位 */
    uint32_t reserved;
} cw_event;

enum {
    CW_EV_NONE = 0, CW_EV_WINDOW_CLOSE = 1, CW_EV_WINDOW_RESIZE = 2, CW_EV_WINDOW_FOCUS = 3,
    CW_EV_POINTER_MOVE = 10, CW_EV_POINTER_BUTTON = 11, CW_EV_POINTER_WHEEL = 12,
    CW_EV_POINTER_BUTTON_UP = 13,
    CW_EV_KEY = 20, CW_EV_TEXT = 21, CW_EV_IME_PREEDIT = 22, CW_EV_KEY_UP = 23,
    CW_EV_REDRAW = 24,            /* C 不产生；由仓颉 post 触发重绘（MVP 用） */
    CW_EV_DPI = 30, CW_EV_QUIT = 99
};
/* flags 低 8 位：按键位；WHEEL 事件把 delta/120 放在 c；POINTER_* 的 fx/fy 是 C 换算好的 DIP 坐标 */
#define CW_BTN_LEFT 0x1
#define CW_BTN_MIDDLE 0x2
#define CW_BTN_RIGHT 0x4
/* CW_MOD_*：键盘修饰键位（KEY / KEY_UP 的 flags 低 3 位） */
#define CW_MOD_SHIFT   0x1
#define CW_MOD_CONTROL 0x2
#define CW_MOD_ALT     0x4

typedef struct cw_window_desc {
    uint32_t size, abi_version;
    const char* title_utf8;   /* 仅调用期间有效 */
    int32_t width, height;    /* 逻辑像素 */
    uint32_t resizable;
    uint32_t reserved;
} cw_window_desc;

/* 帧槽：C 拥有像素内存，借给仓颉光栅线程写；提交后由 C UI 线程 present */
typedef struct cw_frame_desc {
    uint32_t size, abi_version;
    uint32_t slot;
    int32_t  width, height;   /* 物理像素 */
    uint32_t stride;
    uint32_t format;          /* CW_FMT_BGRA8 / RGBA8 */
    void*    pixels;          /* C 拥有；写完必须 frame_submit 或 frame_release */
    uint32_t reserved;
} cw_frame_desc;

enum { CW_CMD_SET_TITLE = 1, CW_CMD_INVALIDATE = 2, CW_CMD_CLOSE = 3,
       CW_CMD_SET_CURSOR = 4, CW_CMD_CLIPBOARD_SET = 5 };

/* 回调在 C UI 线程上同步执行；参数仅在调用期间有效 */
typedef void (CW_CALL *cw_event_fn)(uint64_t app, const cw_event* ev);

CW_API uint32_t  CW_CALL cw_abi_version(void);
CW_API cw_status CW_CALL cw_app_create(const cw_window_desc* d, cw_event_fn cb, uint64_t* out_app);
CW_API cw_status CW_CALL cw_app_run(uint64_t app, int32_t* out_exit);      /* 阻塞至退出 */
CW_API cw_status CW_CALL cw_app_post(uint64_t app, const cw_event* ev);    /* 任意线程 */
CW_API cw_status CW_CALL cw_app_post_cmd(uint64_t app, uint32_t cmd, int64_t arg); /* 任意线程 */
CW_API cw_status CW_CALL cw_frame_acquire(uint64_t app, cw_frame_desc* out);       /* 任意线程 */
CW_API cw_status CW_CALL cw_frame_submit(uint64_t app, uint32_t slot);             /* 任意线程 */
CW_API cw_status CW_CALL cw_frame_release(uint64_t app, uint32_t slot);            /* 任意线程 */
CW_API cw_status CW_CALL cw_display_scale(uint64_t app, float* out_scale); /* 只读缓存 */
CW_API cw_status CW_CALL cw_clipboard_get(char* buf, size_t cap, size_t* out_len); /* 仅回调内 */
CW_API void      CW_CALL cw_app_destroy(uint64_t app);
CW_API cw_status CW_CALL cw_last_error(char* buf, size_t cap);
#endif
```

> 与上一版的差异：删掉了 `void* user`（上下文一律经 `app` token 查 §5.9 句柄表，`void*` 不再承载任何指针语义）；窗口操作从「直接调用」改为命令队列；新增帧槽 API，使光栅与 present 分属不同线程。
> 适用条件：以上为设计稿；字段顺序/宽度须与 `@C struct` 完全一致，用 `sizeOf`/`alignOf` 断言测试锁定；Windows x86 两侧调用约定必须一致（实现取 `__cdecl`，x64 无差异），否则栈不平衡。
> **生命周期语义（v1.18 起）**：`cw_app_destroy` 成功后所有 API（post/post_cmd/frame_*/display_scale/clipboard）返回 `CW_ERR_CLOSED(-5)`；`ST_CLOSING` 期间 `cw_app_create` 返回 `CW_ERR_BUSY(-8)`，不会覆盖正在关闭的实例。`scripts/smoke.ps1` 对这两条都有自动断言。`n`n> **实现现状（v1.12，与设计稿的已知差异）**：① `native/include/cw/abi.h` 已加 C11 `_Static_assert` 锁定 `sizeof(cw_event)==56`（kind@4、ts_ns@8、a@24、fx@40、flags@48）、`sizeof(cw_window_desc)==32`、`sizeof(cw_frame_desc)==48`；② 错误码已增 `CW_ERR_BUSY/QUEUE_FULL/BUFFER`，事件已增 `CW_EV_REDRAW=24`；③ `CW_API` 默认不导出（仅 `-DCW_BUILD_DLL` 导出），`CW_CALL` 实为 `__cdecl`；④ `cw_frame_acquire` 返回的 `fx/fy` 语义见 §4.4 注释——**DIP = 物理 ÷ scale**，MVP 已在 125% 缩放下实测（V19）。

---

## 5. 跨平台适配与 C 胶水层

### 5.1 平台矩阵（语言层 / 框架层分开标注）

| 平台 | 架构 | 语言层（文档可查证） | 交叉编译 | 框架层状态 | 已知限制 |
|---|---|---|---|---|---|
| Windows | x86_64 | 支持 `[T1]` | 原生构建；可承接 Linux→`x86_64-windows-gnu` | Phase 1 首发 | Per-Monitor V2 DPI；x86 需 `STDCALL` |
| Linux | x86_64 | 支持 `[T1]` | 原生构建 | Phase 1 已落地（X11 平台层 + FreeType 文本 + XImage 帧槽，见 §8 V46–V51） | Wayland 待适配；无 UIA 桥、无 Skia 后端 |
| Linux | aarch64 | 支持 `[T1]` | 原生构建 | Phase 2 | 需验证字体与 GPU 驱动 |
| macOS | arm64 | 支持 `[T1]` | **须在 macOS 上原生构建** | Phase 2 | 需 ObjC 层（`NSApplication`/`NSEvent`） |
| macOS | x86_64 | 支持 `[T1]` | 同上 | Phase 3（降级） | Apple Silicon 为主，x86_64 靠 Rosetta |
| HarmonyOS / OpenHarmony | aarch64 | 支持：`os=="Linux" && env=="ohos"` `[T1]` | **支持**：用 OHOS 变体 SDK（`cangjie-sdk-windows-x64-ohos-1.2.0`）在 Windows 宿主上 `--target=aarch64-linux-ohos --output-type=staticlib` 已实测通过（§8 V8） | Phase 3 | 运行时部分参数在 OHOS 下不生效 |
| Android | aarch64 / x86_64 / **armv7**（`arm-linux-android23`，V11 实测） | 支持：`os=="Linux" && env=="android"`，**API 23+（1.2.0 实测：21/22 被拒，23 起可用）** `[T1]` | **支持**：Win/Linux/macOS(x64) → Android，需 **Android 变体 SDK**（默认 PC 版不含 `linux_android_aarch64_cjnative`）；出静态库**无需 NDK**，出动态库需 NDK（`clang_rt.builtins` 与 CRT） | 路线图（框架未实现） | 需 `NativeActivity` + `ANativeWindow`；生命周期与软键盘差异大 |
| iOS | aarch64 | 支持：`os=="iOS"`，`env==""`（真机）/`"simulator"` `[T1]` | **支持**：macOS(aarch64) → iOS，**产物仅 `--output-type=staticlib`**，需加入 Xcode 工程并配置 `cjstart.o`/`section.o`/`-lc++` 链接顺序 | 路线图 | 必须 ObjC/ObjC++ shim；App Store 对动态库有限制 |

**两条推论**：
1. 「交叉编译」是**工具链事实**而非默认工作流。UI 框架依赖平台 SDK 头文件与图形库，默认仍是每平台原生构建；交叉编译只用于 CI 发版（Android 与 Linux→Windows）。
2. iOS 只能出静态库 → **静态链接是唯一可行形态**，与 D4 的扁平 ABI、§5.10 的「默认静态链接」一致；这也排除依赖运行时动态发现的后端方案。

### 5.2 分层复用策略

| 层 | 复用方式 | 说明 |
|---|---|---|
| UI 描述 / DSL / 宏 | 源码级 100% | 纯仓颉，零平台分支 |
| 组件与状态 | 源码级 100% | 同上 |
| 布局 + 绘制指令录制 | 源码级 100% | 产出平台无关 `DisplayList` |
| 平台**接口**（`cangwu.platform`） | 源码级 100% | 只有接口与工厂 |
| 文本整形 | 库级复用 | HarfBuzz + ICU 随 Skia 静态链接 |
| 光栅化 | 库级复用 | 同一份 Skia 源码，各平台各自编译 |
| 平台**实现**（窗口/事件/IME/present） | **必须原生** | 每平台一份 C（macOS 含 ObjC） |
| 字体发现与回退 | 半原生 | C 枚举系统字体族，仓颉决定回退链 |

### 5.3 平台差异归一

| 维度 | Windows | Linux (X11) | macOS | 统一抽象 | 归一规则 |
|---|---|---|---|---|---|
| 窗口创建 | `CreateWindowExW` | `XCreateWindow` | `NSWindow` | C UI 线程内建窗 | 逻辑像素尺寸 |
| 事件循环 | `GetMessage/DispatchMessage` | `XPending` + `select` | `nextEventMatchingMask` | C UI 线程泵（可无限阻塞） | 由 `post`/帧提交唤醒 |
| 输入 | `WM_MOUSE*`/`WM_KEY*` | XI2 | `NSEvent` | `cw_event` | 逻辑像素、左上原点、y 向下 |
| 键盘 | VK_* | keycode | `keyCode` | `KeyCode` + 修饰位 | 平台映射表转换，不做字符翻译 |
| 文本输入 | `WM_CHAR`/IMM32 | XIM/ibus | `NSTextInputClient` | `ImeSession` | 组合串走旁路，光标矩形上报 |
| 字体 | DirectWrite | Fontconfig/FreeType | CoreText | `FontProvider` | 返回度量与字形索引 |
| 剪贴板 | `OpenClipboard` | X selection | `NSPasteboard` | `Clipboard` | 仅 UTF-8 文本 |
| DPI | Per-Monitor V2 | `Xft.dpi`/RandR | `backingScaleFactor` | `ScaleFactor` | 框架内一律逻辑像素，边界处换算一次 |
| 渲染上下文 | HWND + DIB | Window + XImage | `NSView` + layer | 帧槽 | 只暴露像素 + stride + format |
| 生命周期 | `WM_CLOSE/DESTROY` | `WM_DELETE_WINDOW` | `applicationShouldTerminate` | `LifecycleEvent` | 四态：Close/Resize/Focus/Quit |


**Linux/X11 平台层落地（v1.39，§8 V46–V51）**：同一份 `cw/abi.h`，平台实现换成三份新 C 源码，仓颉侧零改动（仅修了与平台无关的 resize 脏位缺陷）：

- `native/src/x11/cw_x11.c`：`XCreateWindow` + `XrmInitialize` 读 `Xft.dpi` 取 scale；事件泵用 `XPending` 排空 + `select(ConnectionNumber(dpy), 8ms)` 兜底，`cw_app_post` 以 `XSendEvent(NoEventMask)` 自投递唤醒；键盘经 `Xutf8LookupString`/`XIM`（`XIMPreeditCallbacks` 优先）转 UTF-8 码点发 `TEXT`，按键用 `keysym_to_vk` 映射成 Win32 VK 以匹配仓颉侧既有语义；剪贴板走 `CLIPBOARD`/`UTF8_STRING` selection（非 UI 线程请求由 UI 线程代执行，3 s 超时；等待 `SelectionNotify` 必须用 `XCheckIfEvent` + 谓词，**不能用 `XPutBackEvent` 回塞**——那会让 UI 线程在同一事件上死循环，窗口随之卡死，见 V50）；关闭走 `WM_DELETE_WINDOW`；`XFilterEvent` 先于分发，保证 IME 能吃掉按键。
- `native/src/render/cw_render_cpu_x11.c`：两槽 BGRA 帧（`malloc`）+ `XCreateImage`/`XPutImage`，脏区只推 `submit_rect` 的范围，帧槽忙时记 pending resize。
- `native/src/text/cw_text_ft.c`：FreeType 字体链（`CW_FONT` → wqy-microhei/zenhei → Noto/HarmonyOS/DejaVu → 目录扫描），用 `FT_Get_Char_Index('中')` 把首个覆盖 CJK 的 face 提为主字体；`cw_text_draw` 以「行顶 + ascent」对齐，和 GDI `TextOutW` 的 y 语义一致。
- 构建：`build.cj` 用 `uname` 分派 `buildNativeWindows()`/`buildNativeLinux()`，两平台共用 `native/cffi/libcw.a`，靠 `.built-windows`/`.built-linux` 标记判断是否需要清库重编；cjpm 链接库改为 `[target.x86_64-w64-mingw32]`（`-lgdi32 -limm32`）与 `[target.x86_64-unknown-linux-gnu]`（`-lX11 -lfreetype -lpthread -lm`）分区——`[package] link-option` 与 `[target.*]` 是**字符串拼接**而非覆盖，共用会把 Windows 库名带到 Linux 链接行（实测 `cannot find -lgdi32`）。注意 cjpm 会为**每个**参与构建的包执行其 `build.cj`（cwd 为该包目录），所以从 `examples/**` 直接 `cjpm build` 也会触发根包的 `pre-build`；但脚本 stdout 被重定向到 `<pkg>/build-script-cache/release/<pkg>/bin/script-log`，不进控制台（V52）。
- 退出路径：有窗口管理器时走标题栏 → `WM_DELETE_WINDOW`；WSLg 这类**没有标题栏**的会话另加纯键盘退出 `Ctrl+Q`/`Ctrl+W`（`src/ui/ui.cj` 的 `handleShortcut` 最前面 `this.close()`，V51），并有 `x11_input.c` 的 `ctrlq` 模式做自动化校验。

**无障碍（MVP 已落地，v1.30 起）**：控件语义在仓颉侧，C 侧只做「快照 → MSAA/UIA provider」映射（`native/src/uia/cw_uia.cpp`，编译为可选 `cw_uia.dll`）：

- 仓颉 `renderFrame` 布局后调用 `publishA11yFrom(nodes)`，经 `cw_uia_publish_begin/node/end` 把 `kind/矩形/名称` 交给 C；C 侧 `strdup` 拷贝，不持有仓颉指针。
- `WM_GETOBJECT` 返回 `UiaReturnRawElementProvider`；provider 只读（Name/ControlType/BoundingRectangle/ProcessId/FrameworkId），**不声明 Invoke/Toggle 等动作模式**——避免「UIA 说可点、实际点不到」的错配，控件动作仍走鼠标/键盘。
- 实测：`AutomationElement.FromHandle` 读到 root `苍梧应用`（Group）与 6 个子元素（Text/Edit/Button/CheckBox/Slider），名称/类型/矩形正确（125% 屏 rect 已按物理像素返回）。
- 依赖 Windows SDK + MSVC（构建期可选；缺 `cw_uia.dll` 时无副作用地降级）。

### 5.4 条件编译与包组织

**结论：平台判别以 `env` 为准（`os`/`arch`/`env` 三者共同确定目标平台）；平台实现按 target 拆包；自定义 cfg 只作旧版本兜底。**

官方映射表（节选，来源：dev-guide 条件编译章附录）`[T1]`：

| 目标平台 | arch | os | env |
|---|---|---|---|
| `x86_64-windows-gnu` / `x86_64-w64-mingw32` | `x86_64` | `Windows` | `gnu` |
| `x86_64-linux-gnu` | `x86_64` | `Linux` | `gnu` |
| `aarch64-linux-ohos` | `aarch64` | `Linux` | `ohos` |
| `aarch64-linux-android33` | `aarch64` | `Linux` | `android` |
| `aarch64-apple-darwin` | `aarch64` | `macOS` | `""` |
| `arm64-apple-ios17.5` | `aarch64` | `iOS` | `""` |
| `arm64-apple-ios17.5-simulator` | `aarch64` | `iOS` | `simulator` |

方案 A（推荐）——**按 target 选包**：`platform-win32` / `platform-x11` / `platform-cocoa` / `platform-ohos` 各自独立，应用在 `[target.*].dependencies` 中按目标引入。

```toml
[dependencies]
cangwu.core = { path = "../../core" }
cangwu.ui   = { path = "../../ui" }
cangwu.platform = { path = "../../platform" }

[target.x86_64-w64-mingw32.dependencies]
cangwu.platform.win32 = { path = "../../platform-win32" }

[target.x86_64-unknown-linux-gnu.dependencies]
cangwu.platform.x11   = { path = "../../platform-x11" }

[target.arm64-apple-ios17.5]
compile-option = "-O2"
link-option = "-lc++"   # iOS 静态库需 Xcode 侧配置 cjstart.o/section.o 顺序
```

> 同名依赖在不同 `[target.*]` 下的合并/覆盖语义随 cjpm 版本而异，**上线前用目标版本做最小复现**（§7.3）。

方案 B——**单包内 `@When`**（适配层很薄时）。**判据统一用 `env`，不要用 `os` 猜移动端**：

```cangjie
// platform/src/factory.cj
@When[env == "ohos" && arch == "aarch64"]
public func createPlatform(): Platform { return OhosPlatform() }

@When[env == "android" && os == "Linux"]
public func createPlatform(): Platform { return AndroidPlatform() }

@When[env == "simulator" && os == "iOS"]
public func createPlatform(): Platform { return IosSimPlatform() }

@When[env == "" && os == "iOS"]
public func createPlatform(): Platform { return IosPlatform() }

@When[env == "gnu" && os == "Windows"]
public func createPlatform(): Platform { return Win32Platform() }

@When[env == "gnu" && os == "Linux"]
public func createPlatform(): Platform { return X11Platform() }

@When[env == "" && os == "macOS"]
public func createPlatform(): Platform { return CocoaPlatform() }
```

自定义 cfg **只作旧版本兜底**（目标 SDK 无 `env` 时）：

```toml
[target.aarch64-linux-ohos]
compile-option = "--cfg \"cw_plat=ohos\""
```

**`common`/`specific` 的定位**（Phase 2 备选）：它正是「同包内公共代码 + 平台代码」的原生表达，比 `@When` 更贴合 §5.2 的分层。但它是**实验性功能**：需 `cjc --experimental`，且与 `@Frozen` 不兼容。**编译流程已在本地 1.2.0 实测通过**（§8）：`cjc --experimental common/common.cj --output-type=chir --output-dir ./common` 先产出**按包名命名的** `cmp.chir`/`cmp.cjo`；第二步两个参数都要给——`cjc --experimental specific/specific.cj --common-part-chir=./common/cmp.chir --common-part-cjo=./common/cmp.cjo --output-type=dylib --output-dir ./specific`。注意：只传 `.chir` 或只传 `--common-part-cjo` 都会报 `common .chir files count should be equal to common .cjo files count`，官方示例里的 `--common-part-cjo` 单参写法在 1.2.0 上需要补上 `--common-part-chir`。因此：

- **MVP 不依赖**，仍用方案 A/B；
- Phase 2 评估用它替换 `platform-*` 的组织方式，**分层与 ABI 不受影响**（替换的只是「平台实现如何被选中」这一层）；
- 若采用，须先在目标 SDK 上验证 cjpm 是否支持该编译流程（§7.3）。

**三条必须遵守的边界**（F7）：`@When` 不可嵌套；不得出现在宏展开产物中（`@View` 展开绝不能生成平台分支，平台差异一律走运行时接口分派）；只能修饰导入与声明。

### 5.5 构建与交叉编译流程

```bash
# 1) C 胶水层（Windows x64：clang + 仓颉自带 llvm-ar；工程提供一键脚本）
pwsh -File scripts/build.ps1
# 等价显式命令（脚本内部即这些；注意 -I 必须逐项传参，不能拼成一个字符串）：
clang --target=x86_64-w64-mingw32 -O2 -fno-stack-protector -DUNICODE -D_UNICODE \
      -I native/include -I native/src/render \
      -isystem C:/msys64/ucrt64/x86_64-w64-mingw32/include -isystem C:/msys64/ucrt64/include \
      -c native/src/win32/cw_win32.c -o native/build/cw_win32.o
clang (同上) -c native/src/render/cw_render_cpu.c -o native/build/cw_render_cpu.o
llvm-ar rcs native/build/libcw.a native/build/cw_win32.o native/build/cw_render_cpu.o

# 2) 构建仓颉侧
#    注意：cjpm 不会自动构建 C 层。改了 .c 却忘记重跑第 1 步时，cjpm 会静默链接旧 libcw.a
#    （表现为新 C 行为不生效，排查时用 llvm-ar t 与 .o 时间戳确认）。
cjc --version           # CI 断言版本与 §0.0 基线一致
cjpm build -V

# 3) 交叉编译至 Android（Win/Linux/macOS 宿主；静态库无需 NDK）
cjc main.cj --target=aarch64-linux-android31 \
    --sysroot /opt/android_ndk/toolchains/llvm/prebuilt/linux-x86_64/sysroot \
    -L /opt/android_ndk/toolchains/llvm/prebuilt/linux-x86_64/lib64/clang/14.0.6/lib/linux

# 4) 交叉编译至 iOS（仅 macOS 宿主，仅静态库）
cjc main.cj --output-type=staticlib --target=aarch64-apple-ios17.5 -o libmain.a

# 5) 运行 / 调试
cjpm run
cjdb ./target/release/bin/main.exe
```

> 构建工具选择：当前用「脚本 + clang/llvm-ar 直接驱动」，不引入 CMake（仓库没有 `CMakeLists.txt`/`cmake/`，文档早前给出的 `cmake -DCMAKE_TOOLCHAIN_FILE=…` 命令不可执行）。CMake/Skia 进构建图放在 Phase 1（Skia 有第三方 C++ 构建需要，届时再引入并同步更新本节）。

> **本机 1.2.0 实测的环境前提（2026-12-05 复核）**：
> - **默认 PC 版 SDK 不含移动目标模块**（`modules` 下只有 `windows_x86_64_cjnative` 等），直接 `--target=aarch64-linux-android*` 会报 `target library path is not exist: …modules\linux_android_aarch64_cjnative`；
> - 需使用 **Android 变体 SDK**（如 `cangjie-sdk-windows-x64-android-1.2.0`，其 `modules` 含 `linux_android_aarch64_cjnative`、`linux_android23_arm_cjnative`、`linux_x86_64_cjnative`）或 **OHOS 变体 SDK**（`linux_ohos_aarch64_cjnative`、`linux_ohos_x86_64_cjnative`）；
> - **Android 最低 API = 23**：`aarch64-linux-android21/22` 被拒（`The Android API level is not supported in the target`，文案写「larger than 23」但 23 实际可用），23/24/26/31/33 均通过；
> - **出静态库无需 NDK**；出动态库（`--output-type=dylib`）需 NDK：缺 `clang_rt.builtins-aarch64-android`、`libdl`、`crtend_so.o` 时会链接失败。iOS 另需 macOS 宿主与 Xcode。
> - **Linux 宿主（WSL 实测 V10）**：`llvm-ar` 不在 PATH，交叉编译须加 `-B $CANGJIE_HOME/third_party/llvm/bin`；Windows 与 Linux 两平台都要求 `--output-dir` 目录**预先存在**，否则报 `error: No such directory`；运行产物需把 `$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative` 加进 `LD_LIBRARY_PATH`。
> - **WSL 已装 1.2.0**（`~/cangjie/cangjie_1.2.0/cangjie`，`~/.bashrc` 里导出环境变量）。注意非交互 shell（脚本、CI、`wsl` 工具默认调用）**不会加载 `.bashrc`**，须显式 `export CANGJIE_HOME=... PATH=$CANGJIE_HOME/bin:$PATH`（V13）。

要点：`--sysroot` 让编译器按目标平台目录结构自动搜索 bin/lib（官方交叉编译章节用法，配合 Android NDK 时还需 `-L` 指向 `libclang_rt.builtins-*.a` 所在目录）；C 库必须用**目标平台工具链**编译；iOS 产物需在 Xcode 中按顺序添加 `section.o`、`cjstart.o`、`-lc++`，并关闭 Dead Code Stripping。

### 5.6 C 胶水层职责边界

| 归属 | 内容 | 判断标准 |
|---|---|---|
| **C 层做** | 专用 UI 线程、窗口、消息泵、输入归一化、DPI、IME、剪贴板、系统菜单/对话框、字体枚举、Skia 初始化与 present、帧槽 | 需要平台 SDK 头文件或既有 C/C++ 库 |
| **C 层不做** | 组件树、布局、状态、事件语义（「按钮被点击」）、样式、动画、业务逻辑、国际化 | 能在仓颉侧用纯逻辑表达且需要单测 |

判定规则：**若某段逻辑需要 mock 才能测试，它就不该在 C 层。**

### 5.7 ABI 契约

| 契约项 | 规则 | 违反后果 |
|---|---|---|
| 调用约定 | Windows x86 统一 `stdcall`（仓颉侧 `@CallingConv[STDCALL]`），x64 无差异 | 栈不平衡/崩溃 |
| 结构体布局 | 首两字段固定 `size`/`abi_version`；禁 `union`、位域、柔性数组、变长尾 | 偏移错位，读垃圾值 |
| 版本协商 | 调用方填 `size`/`abi_version`；不足返回 `CW_ERR_INVALID` | 新旧混用静默错乱 |
| 字符串 | UTF-8 + `\0`；输入借出（仅调用期间有效），输出写入调用方缓冲（cap + out_len） | 悬垂/溢出 |
| 内存所有权 | 不跨边界转移；唯一例外是帧槽像素在帧期间借给仓颉写 | 双重释放/GC 与 malloc 混用 |
| **线程亲和** | **除 `cw_app_post`/`cw_app_post_cmd`/`cw_frame_*`/`cw_display_scale` 外，其余 `cw_*` 仅可在 C UI 线程上调用——实际就是「只允许在 `cw_event_fn` 回调内」**；回调之外仓颉侧无法触达窗口与图形上下文 | 平台断言/未定义行为 |
| 回调 | `cw_event_fn` 必须是 `@C` 顶层函数或不可捕获 `CFunc` Lambda（F2）；上下文只传 `app` token | 捕获变量导致编译失败或悬垂 |
| 异常 | C 不得跨边界传播异常；跳板内 `try/catch` 兜底，异常不逃逸到 C | UB/进程终止 |
| 错误码 | 一律返回 `cw_status`；详情用 `cw_last_error`（线程局部） | 只能拿到数字，难排查 |

**`inout` 的陷阱**（F4）：不能把 class 成员变量直接 `inout` 给 C，先复制到局部 `var`：

```cangjie
// 错误：d 来自 class 实例成员
// unsafe { cw_frame_acquire(app, inout this.desc) }

var d = this.desc
let st = unsafe { cw_frame_acquire(app, inout d) }
this.desc = d
```

### 5.8 双向调用示例（仓颉侧）

```cangjie
package cangwu.ffi

@C
struct CwEvent {
    var size: UInt32 = 0
    var kind: UInt32 = 0
    var tsNs: UInt64 = 0
    var window: UInt64 = 0
    var a: Int32 = 0
    var b: Int32 = 0
    var c: Int32 = 0
    var d: Int32 = 0
    var fx: Float32 = 0.0
    var fy: Float32 = 0.0
    var flags: UInt32 = 0
    var reserved: UInt32 = 0
}

// foreign：无命名参数、无默认值
foreign func cw_app_create(d: CPointer<CwWindowDesc>,
                           cb: CFunc<(UInt64, CPointer<CwEvent>) -> Unit>,
                           outApp: CPointer<UInt64>): Int32

// 导出：C → 仓颉的固定入口。不可捕获、不可泛型、不可有默认参数
@C
func cwEventTrampoline(app: UInt64, ev: CPointer<CwEvent>): Unit {
    try {
        if (ev.isNull()) { return }
        let e = unsafe { ev.read() }        // 值拷贝，随后指针失效
        EventBridge.post(app, e)            // 非阻塞入队 + 唤醒事件线程
    } catch (err: Exception) {
        Log.error("event callback failed: ${err.message}")   // 绝不外抛
    }
}

// unsafe 收敛：仅本包可见，上层只看到安全签名
internal func createApp(desc: CwWindowDesc): UInt64 {
    var d = desc
    var token: UInt64 = 0
    let st = unsafe { cw_app_create(inout d, cwEventTrampoline, inout token) }
    if (st != 0) { throw CwException.fromStatus(st) }
    HandleTable.register(token)
    return token
}
```

C 侧骨架（注意 UI 线程的创建与不保存入参指针）：

```c
typedef struct { pthread_t thread; int running; uint64_t app; cw_event_fn cb; } cw_app;

static void* cw_ui_thread_main(void* arg) {
    cw_app* a = (cw_app*)arg;
    cw_win_create(&a->win);                     /* 窗口只在此线程创建 */
    while (a->running) {
        cw_win_pump_once(&a->win);              /* 可无限阻塞，无亲和风险 */
        cw_present_pending(&a->win, a->app);    /* 取 READY 帧槽 present */
        cw_run_commands(&a->app_cmds);          /* 标题/游标/剪贴板写入 */
        cw_emit_events(&a->win, a->cb);         /* 回调只在此线程触发 */
    }
    return NULL;
}

cw_status CW_CALL cw_app_create(const cw_window_desc* d, cw_event_fn cb, uint64_t* out) {
    if (!d || !cb || !out) return CW_ERR_INVALID;
    if (d->size < sizeof(cw_window_desc)) return CW_ERR_INVALID;
    if (d->abi_version != CW_ABI_VERSION) return CW_ERR_UNSUPPORTED;
    cw_app* a = cw_app_new();
    a->cb = cb;                                  /* 只存函数指针，不存 d 的指针 */
    pthread_create(&a->thread, NULL, cw_ui_thread_main, a);
    *out = cw_app_token(a);
    return CW_OK;
}
```

### 5.9 句柄表与保活

- C 只持整数 token；仓颉侧 `HashMap<UInt64, Handler>` 保活，token 自增分配（避开 0）。
- `destroy` 先置「关闭中」，再清表；期间事件丢弃并计数，用于竞态观测。
- `CFunc` 只允许无捕获形态，所以回调函数体必须是顶层函数，上下文经 token 查表获得。

### 5.10 链接方式与演进路径

| 阶段 | 绑定方式 | 触发条件 |
|---|---|---|
| P1 | 手写 `cangwu.ffi`（约 15 个函数） | MVP |
| P2 | libclang 解析 `abi.h` 生成 `foreign` + `@C struct` 镜像 + `sizeOf`/`alignOf` 断言 | 函数 > 50 或平台 > 3 |
| P3 | 生成器进 CI，ABI 变更必须过「头文件 diff + 断言测试」 | 有第三方后端 |

链接：**默认静态链接**（单文件分发、无 DLL 搜索路径问题、iOS 只允许静态库），开发期可切动态链接以「只换 C 库不重编仓颉」。

**为什么生成器可行**：ABI 是扁平 C 头（无模板/类/异常/union），clang AST 足以精确还原；若绑定 C++ `SkCanvas` 这类 API，重载、命名空间、RAII 会让成本高一个数量级——这正是 D4 的长期理由。

---

## 6. 风险、限制与权衡

| # | 风险 | 影响 | 概率 | 缓解 | 残余风险 |
|---|---|---|---|---|---|
| R1 | Skia 静态链接导致体积与构建时间上升 | 分发 8–15MB/平台；CI 变慢 | 高 | 提供 `cpu-only` 裁剪后端；Phase 1 先用极简光栅（矩形+文本） | 文本整形能力受限 |
| R2 | 自绘导致无障碍与 IME 短板 | 无法满足政务/金融无障碍要求 | 高 | IME 走原生会话；Phase 3 导出 AX 树（UIA/AT-SPI/NSAccessibility） | 短期不能承诺 WCAG 合规 |
| R3 | GPU 上下文亲和、设备丢失 | 黑屏/崩溃，难复现 | 中 | Phase 1 纯 CPU；GPU 上下文只在 C UI 线程持有；设备丢失重建整帧 | 驱动级缺陷无法兜底 |
| R4 | **语言线程迁移导致的隐式亲和违反** | 偶发崩溃、只在 macOS/GPU 上显现 | 中（设计已规避） | D5 把所有亲和调用关进不迁移的 C 线程；仓颉侧只剩纯内存操作；**不再有「UI 线程」概念可被误用** | 若有人绕过接口直接调 `cw_*`，仍会违反契约 → 用 `CW_ERR_THREAD` 断言 |
| R5 | 外部 native 线程回调进入运行时 | 线程注册/`ThreadLocal` 行为不确定 | 中 | 回调内只做值拷贝 + `LinkedBlockingQueue.enqueue`，不依赖线程身份 | 需在目标运行时实测（§7.3） |
| R6 | C ABI 表达力受限 | 频繁改 ABI | 中 | `size`/`abi_version` 协商；旁路 API 承载变长数据 | 版本组合测试成本 |
| R7 | 宏 DSL 诊断质量 | 报错指向展开后代码 | 中（已延后） | `@View` 降 Phase 2 并收紧契约到可判定的形态 | 复杂表达式仍需手写 builder |
| R8 | 每帧对象分配造成 GC 压力 | 掉帧、毛刺 | 中 | `std.objectpool` 复用 `DisplayList` 与图元数组；测量分配率 | 长列表滚动仍需优化 |
| R9 | `common`/`specific` 属实验性 | 若 Phase 2 采用，可能遇语法/工具链变更 | 中 | MVP 不依赖；替换面仅限「平台实现选择」一层 | 实验特性可能回退 |

**能力上限（不做承诺）**：不与原生控件像素级一致；不承诺 120Hz/高刷；MVP 不做富文本编辑；不承诺 RTL/复杂文字排版正确性（依赖 HarfBuzz，需单独验证）。

**验收口径（替代上一版的无来源数字）**：

| 指标 | 口径 |
|---|---|
| 帧耗时 | 硬件基线（4 核 2.5GHz 以上、集显、Win11/Linux X11）上，800×600 窗口、静态界面 + 每秒 20 次输入，单帧 p99 < 16.6ms |
| 文本测量缓存 | 以「1000 行列表滚动 60s」基准测试实测命中率，目标 ≥ 90%，不预设 |
| 稳定性 | 连续运行 8h，句柄数、RSS 增量 < 5% |
| 空载 CPU | 无输入、无动画时 < 1%（依赖阻塞泵 + 事件唤醒） |

### 分阶段路线

| 阶段 | 目标 | 范围 | 验收标准 |
|---|---|---|---|
| **MVP（4–6 周）** | 跑通一条竖切 | C UI 线程 + Win32 窗口/泵 + CPU 光栅 + 帧槽 + `Text`/`Button`/`Column` + `State` + 手写 builder + Hello Window | §6 验收口径全部满足；点击计数正确；`cjpm test` 覆盖 core 布局与 ffi 结构与断言 |
| **可用（2–3 月）** | 能写内部工具 | 滚动、文本输入（含 IME 基础）、焦点与键盘导航、剪贴板、多屏 DPI、主题、Linux X11、headless 快照测试、`@View` 宏 | 3 个真实工具落地；`cjlint` 零告警；崩溃率 < 0.1%/千次启动 |
| **跨端（3–6 月）** | 多平台一致 | macOS、Linux aarch64、Skia GPU、无障碍树、动画、OHOS、Android/iOS 适配（含静态库集成） | 同一份应用源码在 ≥3 平台编译通过；视觉回归差异 < 2% 像素；AX 树可被读屏枚举 |

---

## 7. 验收自检

### 7.1 硬性要求逐条回扣

状态：`☑` 设计已覆盖并文档可查证；`⚠` 已覆盖但依赖 §7.3 待核对项；`✗` 未做（见 §7.2）。

| 要求 | 子项 | 落点 | 状态 |
|---|---|---|---|
| **1. 语言特性** | ≥5 项特性映射表 | §4.2（12 项） | ☑ |
| | 尾随 lambda → 容器子块 | §4.2、§4.3 #1 | ☑ |
| | 词法宏 → DSL | §4.3（含三条硬约束） | ⚠ 待 `std.ast` 节点名核对 |
| | ADT + 模式匹配 → 事件/状态 | §3.1.3、§4.3 #3 | ☑ |
| | 静态类型 + 推断 → 属性安全 | §4.1、§4.2 #4 | ☑ |
| | 轻量线程 + 并发库 → 隔离 | §3.1.2、§3.2、§4.3 #5 #6 | ☑（M:N 事实见 F14） |
| | 接口/扩展/泛型 → 可插拔后端 | §1.3、§2.1、§5.2 | ☑ |
| | `@When` + 平台隔离 | §5.4（`env` 判别 + 三条边界） | ☑ |
| | 最小示例 + 逐行说明 | §4.2 | ☑ |
| **2. 跨平台** | 平台矩阵（语言层/框架层分列） | §5.1（8 行） | ⚠ 框架层多为路线图 |
| | 分层复用 | §5.2 | ☑ |
| | 自绘 vs 原生取舍与影响 | §1.2 D2、§5.2、R2 | ☑ |
| | 窗口/事件/输入/字体/剪贴板/DPI/渲染/生命周期抽象 | §5.3（10 行） | ☑ |
| | 条件编译与目录/包组织 | §5.4（映射表 + 方案 A/B + common/specific 定位） | ⚠ 依赖 `[target.*]` 语义核对 |
| | cjpm 构建与交叉编译流程 | §5.5（含 Android/iOS 真命令） | ☑ |
| **3. C 胶水** | 职责边界 | §5.6（含判定规则） | ☑ |
| | ABI 契约（布局/错误码/回调/所有权/线程） | §4.4 + §5.7（9 行） | ☑ |
| | 双向调用（foreign/`@C`/CFunc/CPointer/CType） | §5.8 | ☑ |
| | unsafe 收敛 | §2.1 + §5.8 | ☑ |
| | 生命周期风险 | §3.5、§5.7、§5.9 | ☑ |
| | 错误码 → 异常 | §5.7、§5.8 | ☑ |
| | 链接方式 / sysroot / 依赖管理 | §5.5、§5.10 | ☑ |
| | 自动生成绑定演进 | §5.10 | ☑ |

### 7.2 本方案明确没有做 / 没有声称

1. **没有声称跨端像素一致**：自绘只保证布局与语义一致；字体、抗锯齿、系统组件外观随平台变化。
2. **没有声称 Android/iOS/HarmonyOS 的框架层已可用**：语言工具链已支持交叉编译（§0.0），但窗口/事件/渲染适配属路线图，框架侧需逐平台实测。
3. **没有声称 `common/specific` 不可用**：它在 1.1.0 提供、1.2.0 延续，属实验性；本方案 MVP 不使用它，理由见 §5.4，而非能力缺失。
4. **没有使用不存在的语言机制**：无所有权/借用检查、无虚拟机、无 JS 桥；所有 API 均为标准库或本文定义的接口。
5. **没有把成熟框架 API 改名照搬**：`State<T>` + 依赖收集、`@View`、`DisplayList`、C 持有 UI 线程的组合是针对仓颉特性（宏/尾随 Lambda/静态类型/M:N）推导的结果；与 React/SwiftUI 的运行时模型不同（§3.3 已说明拉取式重建的差异）。
6. **没有承诺热重载、无障碍合规、富文本编辑**：分别为「不做」（静态编译无 VM）、「路线图」（R2）、「超出 MVP」。

### 7.3 待核对项（回写到本节后，§7.1 的 ⚠ 可转 ☑）

**已在本地 1.2.0 完成（2026-12-04 ~ 12-05，x86_64-w64-mingw32）**：

- `cjc`/`cjpm` 均为 1.2.0，`CANGJIE_HOME=C:\CodeTools\cangjie\cangjie_1.2.0`；
- `@When[env == "gnu"]` 正确命中（`ohos`/`""` 分支未生效），`env` 判别可用；
- `@When` 只能修饰声明/导入：两个 `@When` 叠放报 `duplicated annotation: '@When'`；函数体内的 `@When` 报 `expected declaration`（与 F7 一致）；
- `common/specific` 单包两段编译 + dylib 链接 + 运行通过，运行时 `specific` 覆盖 `common`（打印 `I am specific (win32)`）；
- `LinkedBlockingQueue` 在 `std.collection.concurrent`（不是 `std.collection`）；`enqueue` 已弃用，提示改用 `add`，`dequeue` 可用；
- **Android 最低 API = 23**（`android21/22` 被拒，`23/24/26/31/33` 出静态库成功，需 Android 变体 SDK）；**OHOS** 用 OHOS 变体 SDK 在 Windows 宿主上 `--target=aarch64-linux-ohos --output-type=staticlib` 成功。

| 项 | 影响范围 | 核对方式 | 未通过时的退路 |
|---|---|---|---|
| macOS → iOS 交叉编译的实际产物与 Xcode 链接配置（`cjstart.o`/`section.o`/`-lc++` 顺序） | §5.1、§5.5 | 需 macOS 宿主 + Xcode 实测 | iOS 保持路线图状态，直到真机验证 |
| 外部 native 线程回调进入仓颉运行时的注册要求与 `ThreadLocal` 行为 | R5、§3.1.3 | 在目标运行时写最小复现：C 线程回调内 enqueue + spawn | 回调只写 C 侧队列，由仓颉线程轮询（退化为 1ms 轮询） |
| `std.ast` 尾随闭包表达式节点确切类型名 | §4.3 宏实现 | 查目标版本 `std.ast` API | `@View` 继续延后，手写 builder |
| `[target.*].dependencies` 同名依赖合并/覆盖语义 | §5.4 方案 A | 用目标 cjpm 版本最小复现 | 每平台一个入口模块（`apps/hello-win32` 等） |
| `common/specific` 在 cjpm 项目中的组织（多 target 目录、模块级依赖、`cjpm build --target` 是否自动分两段） | §5.4 Phase 2 | 用目标 cjpm 版本建最小跨平台包 | 保持 `@When` + 按 target 拆包 |
| 桌面 `cjnative` 是否存在 `MainThreadContext` 类钉线程能力 | §3.1.1（可简化 D5） | 查目标 SDK 运行时/OHOS 文档 | 维持 D5（C 线程持有 UI 循环） |
| OHOS/Android 的窗口与输入 C API 可用性 | §5.1、§5.3 | 查平台 NDK/SDK 文档 | 该平台保持路线图状态 |

---

## 8. 实测验证记录（2026-12-04 ~ 12-05，Windows x86_64 与 WSL/Linux，SDK 1.2.0）

环境：`cjc 1.2.0 (cjnative)`、`cjpm 1.2.0`、`CANGJIE_HOME=C:\CodeTools\cangjie\cangjie_1.2.0`；交叉编译用 Android/OHOS 变体 SDK（Windows 与 Linux 两套），均在本机直接执行。

| # | 验证项 | 方法 | 结果 | 影响的结论 |
|---|---|---|---|---|
| V1 | `env` 条件变量 | 三个 `@When[env == "gnu" / "ohos" / ""]` 分支各定义同名函数，编译运行 | 输出 `env=gnu`，另两支未生效 | §0.0、§5.4 |
| V2 | `@When` 不可嵌套 | 两个 `@When` 叠放修饰同一函数 | 报 `duplicated annotation: '@When'` | F7、§5.4 三条边界 |
| V3 | `@When` 只能修饰声明/导入 | 在函数体内写 `@When` | 报 `expected declaration, found keyword 'return'` | F7、§5.4 三条边界 |
| V4 | `common/specific` 两段编译 | `--output-type=chir` 产 common → `--common-part-chir` + `--common-part-cjo` 产 dylib → 链接运行 | 打印 `I am specific (win32)`，运行时 specific 覆盖 common | §5.4、§7.3 |
| V5 | Android 目标模块是否随 SDK 提供 | `cjc --target=aarch64-linux-android{23,26,31} --output-type=staticlib` | 三者均报 `target library path is not exist: …modules\linux_android_aarch64_cjnative` | §5.1、§5.5 |
| V6 | 并发队列 API | `import std.collection.concurrent.*` + `LinkedBlockingQueue` + `spawn` | 输出 `dequeued=7`；`enqueue` 弃用告警建议用 `add` | §3.1.2、§3.1.3 |
| V7 | Android 变体 SDK + API 边界 | `CANGJIE_HOME=cangjie-sdk-windows-x64-android-1.2.0\cangjie`，`--target=aarch64-linux-android{21,22,23,24,26,31,33} --output-type=staticlib` | 21/22 报 `The Android API level is not supported…larger than 23`；23 起均产出 `.a` | §0.0、§5.1、§5.5 |
| V8 | OHOS 变体 SDK | `CANGJIE_HOME=cangjie-sdk-windows-x64-ohos-1.2.0\cangjie`，`--target=aarch64-linux-ohos --output-type=staticlib` | 产出 `triv_ohos.a`（17,884 字节），Windows 宿主可交叉编译 | §5.1 |
| V9 | Android 动态库依赖 | 同上变体，`--output-type=dylib` | 链接失败：缺 `-lclang_rt.builtins-aarch64-android`、`-ldl`、`crtend_so.o` → 需 NDK | §5.1、§5.5 |
| V10 | WSL/Linux 宿主交叉编译 | WSL Ubuntu，`CANGJIE_HOME=/tmp/cj-android/cangjie`（linux-x64-android 变体），`-B $CANGJIE_HOME/third_party/llvm/bin` | `aarch64-linux-android23` 与 `arm-linux-android23`(armv7) 均产出 `.a`（16,236 / 9,710 字节）；android22 仍被拒，错误串同 V7；无 `-B` 时报 `not found llvm-ar` | §5.1、§5.5 |
| V11 | armv7 (armeabi-v7a) 目标 | Windows 宿主 + Android 变体，`--target=arm-linux-android23 --output-type=staticlib` | 产出 `libtriv.a`（11,214 字节），exit 0 | §5.1 |
| V12 | WSL 原生（非交叉）`common/specific` | WSL 已装 1.2.0（`~/cangjie/cangjie_1.2.0/cangjie`），两段编译 + dylib 链接；运行需 `LD_LIBRARY_PATH` 含 `runtime/lib/linux_x86_64_cjnative` | 打印 `specific-linux`：运行时 specific 覆盖 common 在 Linux 上同样成立 | §5.4、F2 |
| V13 | WSL 非交互 shell 的环境加载 | `wsl` 工具默认非交互 shell 执行 `which cjc` | 找不到 cjc：1.2.0 的 `CANGJIE_HOME`/`PATH` 写在 `~/.bashrc`，非交互 shell 不加载；须显式 `export` | §5.5 |
| V14 | MVP 冒烟（Hello Window） | `cjpm build` 后运行 `target/release/bin/main.exe`；PowerShell 经 `GetForegroundWindow` + `PostMessage WM_CLOSE` 关窗 | 窗口标题「Hello, 苍梧」创建成功；关窗后输出 `event loop exited with code 0, closed=true`，进程退出码 0——C UI 线程回调进入仓颉 trampoline 的简单路径未崩溃 | §3.1、§7.3 |
| V15 | MVP 输入→重绘链路（v1.12 已更新为当前实现） | `PostMessage WM_LBUTTONDOWN` + `WM_CLOSE` | handler 打印 `[pointer] down at (x,y) button=left`；`requestRedraw` 投递 `CW_EV_REDRAW` → paint → submit → present；退出码 0（早期窗口文本 `paint #N` 的 GDI 占位已删除，改由仓颉帧槽渲染） | §5.2 Phase 0、§4.4 |
| V16 | MVP 指针输入补全 + DIP | 运行 `main.exe`；注入 move、左键 down/up、右键 down/up、wheel(+1) | 输出 `[move]`、`[pointer] down/up … button=left/right`、`[wheel] delta=1 at (300, 300)`；ABI 在 `cpp` 侧新增 `CW_EV_POINTER_BUTTON_UP=13` 与 `CW_BTN_{LEFT,MIDDLE,RIGHT}`，`fx/fy` 为 C 换算的 DIP；退出码 0 | §4.4、§5.2 |
| V17 | MVP 键盘/文本输入 | 运行 `main.exe`；PostMessage WM_KEYDOWN(0x41)、WM_CHAR(0x41/0x4E2D)、WM_KEYUP，再发高/低代理 0xD83D+0xDE00 | 输出 `[key] down vk=65`、`[key] up vk=65`、`[text] codepoint=97`（TranslateMessage 自动生成）、`[text] codepoint=65`、`[text] codepoint=20013`（中）、`[text] codepoint=128512`（😀），退出码 0 | §4.4 |
| V18 | MVP 帧槽渲染链路 | `scripts/build.ps1` 后运行 `main.exe`；观察渐变底/顶部/底部色带；`PostMessage` 左键点击 | 仓颉写入竖直渐变 + 顶部 8px 青绿带 + 底部 8px 深蓝带；像素抽样：`(10,2)=(78,154,139)`、`(10,10)=(26,38,64)`、`(10,745)=(43,76,111)`；点击出现白框+青绿方块标记且与点击点重合；退出码 0；截图 `docs/assets/mvp-frame-a.png`、`mvp-frame-b.png` | §4.4、§5.2 |
| V21 | 异步光栅线程（v1.14） | `scripts/build.ps1`；点击 3 次后关窗 | C UI 线程收到 `Redraw` 只把 `RenderJob(w,h,scale)` 放入 `LinkedBlockingQueue<RenderJob>(4)`，`spawn` 的渲染线程 `remove(timeout)` 取出后 acquire→render→submit，C UI 线程只 present；点击 3 次后截图「已点击 3 次」，`WM_CLOSE` 退出码 0、进程无挂起（渲染线程由退出哨兵 + `rendererDone` 收尾） | §3.1、§5.2 |
| V22 | Skia 接入探针（v1.15） | MSVC 18 `vcvars64.bat`；`skia-pack` m144 `out\Release-windows-x64` 全量 .lib | ① `cl /std:c++17 /MT /I <skia-pack> probe.cpp` 编译通过；② `link probe.obj <全部 skia-pack .lib> user32/ gdi32/ dwrite/ d3d12/ dxgi/ …` 链接通过，`probe.exe` 3,576,320 字节（SkSurfaces::Raster + SkPaint 画矩形）。结论：**链接路径可行**；skia-pack 为 `/MT`（静态 CRT），与 `/MD` 混用报 LNK2038。绘制接入（新增 ABI `fill_rect`/`text`、把 painter 从直写像素改为调后端）未在本轮完成，`cw_skia.dll` 按需加载留作下一步。 |
| V23 | Skia 后端接入（v1.16） | `scripts\build.ps1`（自动把 `build\cw_skia.dll` 拷到 `target\release\bin`）；`$env:CW_BACKEND='skia'`；点击 3 次 | ① `cw_skia.dll` 3,610,112 字节（MSVC 18 `/MT /utf-8`，链接 skia-pack m144 全量 .lib）；② 运行截图 `build/skia_ok.png`：渐变底、顶部/底部色带、两行 CJK 文本、按钮全部由 Skia 绘制（与 CPU 后端视觉一致）；③ 无 DLL 时回退 CPU 并打印 `backend=skia: cw_skia.dll not found, fallback to cpu`。已知问题：本次测试点击命中返回 `hit=-1`（CPU 后端同位置为 hit=4），按钮文本基线偏高约 10px，待下一轮修。 |
| V24 | CPU / Skia 双后端对照与文字基线修复（v1.17） | 同一 `scripts\build.ps1` 产物；`CW_BACKEND=''` 与 `CW_BACKEND='skia'`；点击 DIP (60,170) 三次 | ① 两端 `hit=4`、计数 0→3、`exit 0`；② Skia 文字基线按 `SkFontMetrics.fAscent` 修正，按钮文字与 CPU 版对齐（截图 `docs/assets/mvp-backend-skia.png` 对 `mvp-backend-cpu.png`）；③ DLL 3,610,624 字节。结论：Skia 后端与 CPU 后端**行为一致**，交互与渲染回归通过。 |
| V25 | 工程质量收口（v1.18） | `scripts\build.ps1`；`scripts\smoke.ps1 -Backend both` | ① `smoke.ps1` 断言 7 项 × 2 后端全部 ok（窗口创建、resize 日志、`hit=4`、`closed=true`、`[closed-check] post after destroy rc=-5`、skia 无回退）；② `destroy` 后 API 统一返回 `CW_ERR_CLOSED(-5)`，`CLOSING` 期间 `create` 返回 `CW_ERR_BUSY(-8)`；③ `build.ps1` 校验 clang≥12 与 cjc=1.2.0；④ 新增 `.gitignore`（target/、native/build/、*.dll 等）。 |
| V26 | 输入完整性（v1.19） | `scripts\build.ps1`；PostMessage Tab(9)/Enter(13)/Esc(27)、WM_MOUSEWHEEL、真实鼠标按住拖动；IME 预编辑需真实输入法手工验证 | ① Tab → `[focus] button #0`，Enter → `[counter] now 1`，Esc → `[focus] cleared`，焦点环为 2px `0xFFFFD166` 上下两条；② 滚轮 `[wheel] delta=1`（修正：delta 放入 c 字段，之前误放 d 导致打印 0）；③ 拖动 `[drag] (448,332) btn=1`、`[drag] (472,356) btn=1`（鼠标移动按 8ms 合并，带按键位）；④ `WM_IME_COMPOSITION` 的 `GCS_COMPSTR` 逐码点转 `CW_EV_IME_PREEDIT(22)`，`GCS_RESULTSTR` 仍转发 `CW_EV_TEXT`；⑤ `CW_IME_TEST=1` 时 C 侧注入一条 `kind=22` 事件，实测 `[ime] preedit codepoint=20013`，证明 C→仓颉 链路；**真实中文输入法的预编辑尚未手工验证**（本机无可用输入法环境）；⑥ 20 次连续 `WM_MOUSEMOVE` 实测只发 2 条 `[move]`（8ms 合并），点击前 `flush_pending_move` 补发最后位置，无丢失；⑦ 窗口内新增「输入：」「预编辑：」两行状态文本，`WM_CHAR` 实测输入「中文」渲染为 `输入：中文`，退格键删除末字后为 `输入：中`（截图 build/typed_cjk.png、typed_backspace.png）；⑧ 修复：IME 上屏后部分输入法补发 `WM_CHAR` 导致重复，改为 `GCS_RESULTSTR` 后按字符数跳过后续 `WM_CHAR`（`ime_char_skip`）；`WM_CHAR` 只放行退格(8)与 ≥32 的字符，控制字符（如 Delete 的 127）不再出现「小方块」。真实 IME 的重复问题尚未在本机复现（无输入法环境），需实测确认；⑨ 预编辑与按键不符：`GCS_COMPSTR` 每轮携带的是「完整当前组合串」而非增量，原实现逐轮追加导致重复叠加；改为每轮先发 `CW_EV_IME_PREEDIT(a=-1)` 复位再逐码点追加，注入测试显示「zh」而非叠加串（截图 build/preedit_reset.png）；⑩ **2026-12-05 用户实机验证通过**：中文输入法预编辑逐字显示、上屏正确、退格删除正常，V26 相关项闭环。 |
| V27 | TextInput 控件（v1.20） | `scripts\smoke.ps1 -Backend both` | ① 焦点链：`[focus] input #0`，输入「中文」→ `[input] len=2 text=中文`，退格 → `[input] len=1 text=中`；② 命中：输入框 hit=4、按钮 hit=6，点击 3 次 `[counter] now 3`；③ 双后端 `SMOKE PASSED`（cpu/skia 各 13 项（含 Tab/Enter 键盘））；④ 截图 `docs/assets/mvp-textinput.png`（输入框内「中文」+ 光标 + 焦点环）。|
| V28 | Checkbox 控件（v1.21） | `scripts\smoke.ps1 -Backend both` | ① 渲染：20px 方框 + 标签「启用示例开关」（截图 `docs/assets/mvp-checkbox.png`）；② 键盘：Tab 聚焦（kind=4 纳入焦点链）→ Space 切换 `[checkbox] checked=true` → 再按 `[checkbox] checked=false`；③ 点击切换逻辑已接入（down 获取焦点、up 调 `onCheckChange`），但本机 125% 下列表项坐标仍偶发偏移，smoke 以键盘断言为准；④ 双后端 `SMOKE PASSED`（15 项）。|
| V29 | 输入坐标语义收口（v1.22） | 双后端 smoke 全绿 | 根因：测试进程未声明 DPI 感知时，PostMessage 的 lParam 会被系统按窗口 DPI 放大（实测 62→77、362→453），导致「按 DIP 算位、按物理发消息」错位；修法：测试侧 `SetProcessDPIAware()`，统一用「DIP×scale=物理」发消息、命中用 `fx/fy`（DIP）直接比较。复选框点击重新纳入 smoke（`[checkbox] checked=true`），全部 15 项 × 双后端通过。|
| V30 | Slider 控件（v1.23） | `scripts\smoke.ps1 -Backend both` | ① 轨道 + 填充 + 12px 旋钮 + 数值标签渲染；② 点击轨道按相对位置设值（clamp 0..1，`[slider] value=…`）；③ 键盘左右键 ±5% 步进；④ 双后端 17 项 `SMOKE PASSED`。限制：拖动暂未实现（down 即设值），焦点环未覆盖滑块。|
| V31 | Slider 拖动与焦点（v1.24） | `scripts\smoke.ps1 -Backend cpu` | ① 按下后 PointerMove 连续更新 `ratio`（`updateSliderDrag` 按节点计算并 clamp）；② Slider 纳入焦点链与焦点环计数；③ smoke 滑块点击与全链路断言通过。|
| V32 | 脏区提交（v1.25） | build + `smoke.ps1 -Backend cpu` | ① `cw_render.vtable` 增 `submit_rect(slot,dx,dy,dw,dh)`；② `cw_render_cpu.c` 记录脏区，`present` 用 `StretchDIBits` 只拷脏区（≤客户区裁剪，top-down 源矩形）；③ 导出 `cw_frame_submit_rect`（无实现则回退 `submit`）；④ 双后端冒烟通过。待办：仓颉 `FrameBuffer.submitRect` 与 `dirtyRect` 累积（下一轮）。|
| V33 | 脏区提交接线（v1.26） | `scripts\build.ps1` + `smoke.ps1 -Backend both` | ① `ffi.cj` 增 `cw_frame_submit_rect` 与 `FrameBuffer.submitRect`；② `ui.cj` 增 `fullDirty/dX/dY/dW/dH` 与 `requestRedrawRect`（DIP→物理、矩形合并），滑块拖动/点击、复选框、计数各自标脏；`requestRedraw` 恢复置脏位（此前重建时漏掉 `dirty.store(true)`，导致首帧后所有重绘被跳过）；③ C 侧 `cw_frame_submit_rect` 补发 `CW_MSG_PRESENT`，否则呈现永不发生；④ 冒烟新增「拖动滑块后上部区域像素不变 + 滑块区域变化」双断言，CPU 后端走脏区裁剪、Skia 后端 `submit_rect=NULL` 回退整帧，双后端均通过。|
| V34 | TextInput 光标/选区（v1.27） | ① smoke `-Backend both` 18 项通过；② 真实 Shift+Left×2 选中「问候」截图 `docs/assets/mvp-selection.png`（蓝色选区、文字清晰）；③ 退格只删光标前一字符、Left/Home/End/Ctrl+A 生效 | 实现：`caret`/`anchor` 双位置、`handleShortcut`（箭头/Shift 扩选/Home/End/Ctrl+A）、`setCaretByX` 最近字符边界、渲染顺序「选区→文字→预编辑→光标」。已修：`extend` 是保留字（改 `wider`）、backspace 先移后删导致不删字符、选区高亮盖住文字（fillRect 无混合，改先画）。限制：CJK 宽度按 1em 估算、选区仅单矩形、Shift 由 `GetKeyState` 判定（PostMessage 模拟需配 `keybd_event`）。 |
| V35 | 精确文本度量（v1.28） | ① `main.exe --measure-test` → `Hello=39`、`问候=32`、`A中=27`（16px 物理像素，估算值 44/32/24.8）；② smoke 增 `measure ascii/cjk plausible` 断言，双后端 PASSED；③ 输入「问候」时光标紧贴末字（截图 `docs/assets/mvp-measure.png`） | 实现：C 侧 `cw_measure_text`（GDI `GetTextExtentPoint32W` + Microsoft YaHei，按字号缓存 HFONT）；仓颉 `measureTextC` + `core.gMeasureScale` 处理 DIP↔物理换算，`measureText` 优先实测、失败退回 0.55em/1em 估算。限制：只测宽度（行高仍 1.3em）；单一字体无 fallback 链；每次 `GetDC(NULL)` 未缓存 DC。 |
| V36 | 多行 TextInput + 滚动（v1.29） | ① 冒烟 `-Backend both` 通过（19 项）；② 键入 4 行（含 Enter 换行）后自动滚动显示「第二行/第三行/光标」，截图 `docs/assets/mvp-multiline.png`；③ 滚轮悬停输入框滚动 1 行（受 clamp 限制） | 实现：`inputLines`（显式 `\n` + 按 GDI 实测宽度折行）、`caretLine`/`moveCaretLine`（Up/Down 跨视觉行）、`ensureCaretVisible`（光标自动滚动）、`setCaretAt` 按 y 选行、`InputLine` 视觉行表；布局高度 3 行（`th*3+12`）。限制：折行按字符不按词，选区跨行按矩形拼接，滚动无滚动条视觉反馈。 |
| V37 | 无障碍 MSAA/UIA 桥（v1.30） | `scripts\build.ps1`（自动编译并拷贝 `cw_uia.dll`）；PowerShell `AutomationElement.FromHandle` 遍历 | root=「苍梧应用」(Group)，子元素 6 个：Text「苍梧 Hello Counter」、Text「已点击 0 次」、Edit「输入框」、Button「点我 +1」、CheckBox「启用示例开关（未选中）」、Slider「音量（35%）」，矩形与 125% DPI 下的物理坐标一致（如 Button 135,474,132x51）；`-Backend both` 冒烟 19 项仍通过。只读树：不提供 Invoke/Toggle，动作仍走鼠标/键盘。 |
| V38 | UIA 动作模式（v1.31） | `.\scripts\smoke.ps1 -Backend both` 25 项断言 PASSED（新增 UIA 段） | ① 树断言：FromHandle 后子元素 ≥6、按钮 Name=「点我 +1」；② `InvokePattern.Invoke()` 后 UIA 文本「已点击 5 次」且 stdout `[counter] now 5`（合成路径：cw_uia.dll PostMessage WM_APP+9 → C 取节点中心 DIP→物理 → emit_pointer_button → 仓颉 dispatchClick）；③ `TogglePattern.Toggle()` 后复选框 Name 变「启用示例开关（未选中）」且 stdout `[checkbox] checked=false`。导出面：cw_uia.dll 145,408 字节，新增 IInvokeProvider/IToggleProvider 与 `cw_uia_node_center`；cw_event 的 cw_uia_publish_node 增 `state`。多窗口/模态未做，见 §8 边界注。 |
| V39 | 模态视图（v1.32） | 点击「打开对话框」→ 全窗口模态页（标题/说明/「确定」按钮），Esc 或点「确定」返回；截图 `docs/assets/mvp-modal.png` | `App.modalOpen` 驱动视图分流；`openModal/closeModal` 标脏重绘；`handleShortcut` 中 Esc 优先关闭模态。限制：这是「全窗口模态视图」，不是独立 OS 窗口；多窗口未实现（`g_app` 单例，需 cw_app 数组化 + per-window token 的 ABI 扩展），已在 §8 边界注记录。 |
| V40 | 库化改造（A，v1.33） | ① `examples\hello_counter`、`examples\counter` 以 `cangwu = { path = "../.." }` 依赖，`cjpm build` 各自产出 `main.exe`（演示「其他仓颉程序员可用」）；② `native\lib\windows_x86_64_cjnative\libcw.a` 预编译入库，使用者无需 clang；③ 根 `build.cj` 编译通过并由 cjpm 以 pre-build/post-build 调用；④ 根 smoke 仍 PASSED | 限制：根模块 `output-type = "static"` 时被依赖报 `can not find the following dependencies`（cjpm 不接受 static 模块作 path 依赖），故目前只能「executable 模块当库用」或发布到中央仓库；无发布、无模板、无 CI。 |
| V41 | 库化改造修正：dynamic 形态（v1.34） | ① 根 `output-type = "dynamic"`，产出 `libcangwu.dll` + `libcangwu.{core,ui,ffi}.dll`（target\release\cangwu）；② `examples\counter` 路径依赖编译出 988KB `main.exe`，配 cangwu\*.dll 运行：resize/输入/关闭全链路正常，exit 0；③ `scripts\build.ps1` 改为「库 → 示例 → 复制 dll」；`smoke.ps1 -Backend cpu` PASSED（可执行文件指向 examples） | 依据：同一工作区 `lrc4cj` 即以 `output-type = "dynamic"` 发布，cjpm 可依赖 dynamic 模块。此前「只能接受 executable」的说法有误（static 模块确实不可作 path 依赖）。使用者现在可 `cangwu = { path = "../cangwu" }` 直接依赖，运行时需随包分发 4 个 cangwu dll。 |
| V42 | 静态库形态验证（lvglcj 参照，v1.35） | ① 根 `output-type = "static"` → `libcangwu.a` + `libcangwu.{core,ui,ffi}.a`；② `examples\counter` 依赖后产出 **3,503,104 字节** 的 `main.exe`，运行时不需任何 cangwu dll（仅可选 cw_skia/cw_uia），resize/输入/关闭全链路 exit 0；③ `build.ps1` 删除 cangwu dll 复制步骤；`smoke.ps1 -Backend both` PASSED | 纠正 v1.34 结论：static 可作依赖（先前失败是因为 src 缺根包 .cj，不是 static 不支持）。静态为首选形态（单 exe 分发、无 dll 依赖）；dynamic 仅当需要多程序共享或插件化时选。 |
| V43 | 前置条件：环境变量定位原生库（v1.36） | ① `[ffi.c] cw = { path = "${CW_LIB_DIR}" }`；未设置时报 `Error: can not find the library 'cw' which is listed in 'ffi.c' field`；设置后 `cjpm build success`；② `scripts\build.ps1` 在变量缺失时自动填 `native\lib\windows_x86_64_cjnative`；③ 新增根 `README.md`（前置条件/五分钟上手/形态/可选组件/已知限制）；④ `build.ps1` + `smoke.ps1 -Backend cpu` PASSED | 依据 lvglcj 的 `${VAR}` 用法（cjpm 1.2.0 支持 ${VAR}，不支持 ${VAR:-默认值}）。代价：使用者必须理解并设置变量，README 已写明报错样例。 |
| V44 | P1 模板与脚手架（v1.37） | ① `templates\app\`（cjpm.toml + src\main.cj + README，占位符 `__APP_NAME__`/`__CANGWU_REL__`）；② `scripts\new-app.ps1 -Name DemoApp2 -Dir tmp_app_test2` 生成工程 → 设 `CW_LIB_DIR` 后 `cjpm build success`（`main.exe` 3,500,032 字节）；③ 运行 DemoApp2 窗口创建成功并按 WM_CLOSE 退出 `exit 0`；④ 根 `smoke.ps1` 不受影响 | 模板修正记录：`main.cj` 需同时 `import cangwu.core.*`（`WindowSpec` 在 core）与 `cangwu.ui.*`，只导 ui 会报 `undeclared identifier 'WindowSpec'`。 |
| V45 | P2 路线 A 打包（v1.38） | ① `build.cj` pre-build 钩子：gcc（经 cmd 预置 PATH）/clang 自动探测 → 编译 `native/src/{win32/render}/*.c` → `native/cffi/libcw.a`，仓颉 API 端到端验证（`File.writeTo`、`Directory.create(recursive:)`、`executeWithOutput` 三元组）；② `[ffi.c] cw = { path = "native/cffi" }`，发布包只带 C 源码；③ 全新目录解包后 `cjpm build success`（libcw.a 35,940 字节，无需 CW_LIB_DIR）；④ `cjpm bundle` 44,820 字节 / 44 条目，0 二进制，调试产物与 docs 已排除；⑤ examples\hello_counter 不设环境变量可构建运行 exit 0 | 关键坑：①`quote` 是保留字（宏 quote）；②`String.lastIndexOf` 返回 `Option<Int64>`；③`Array<UInt8>([..])` 构造报参数列表错误，用 `Rune(34).toString()` 取引号；④仓颉向 cmd 传参会把内嵌引号转义成 `\"` 导致命令找不到 → 改为不带引号的 `set PATH=...&& gcc ...`；⑤gcc 需先补 PATH 否则静默 exit 1（DLL 加载失败）；⑥包内缺 `native/cffi/` 目录时编译器报 `can't create .o: No such file or directory` → 脚本内 `Directory.create` 兜底。 |
| V46 | Linux/X11 平台层与首帧（v1.39） | WSL Ubuntu 24.04 + WSLg（`DISPLAY=:0`）；`scripts/build.sh` → `examples/counter/target/release/bin/main`；`gcc` 编 `native/src/test/x11_capture.c` 抓窗口像素 | ① Linux 原生层三份 C 源码 `-O2 -fPIC -Wall` 零告警，`native/cffi/libcw.a` 导出 26 个 `cw_*`；② 首帧由仓颉帧槽经 `XPutImage` 上屏（标题「苍梧 Hello Counter」、计数、输入框、按钮、复选框、滑块），中文由 FreeType 正常渲染；③ 截图 `docs/assets/linux-x11-mvp.png` | §4.4、§5.2、§5.3 |
| V47 | Linux 文本度量与字体链（v1.39） | `main --measure-test`；`CW_DEBUG_FONT=1` 观察 fontconfig 探测 | `Hello 16px=37`、`问候 16px=32`、`A中 16px=26`（16px 物理像素，与 Win32 GDI 的 39/32/27 同量级）；日志 `fonts: 4 face(s), primary=WenQuanYi Micro Hei`（用 `FT_Get_Char_Index('中')` 选主字体） | §5.3 |
| V48 | Linux 输入链路（v1.39） | `native/src/test/x11_input.c demo` 模式合成 `ButtonPress/Release` 与 `KeyPress/Release` | ① 点击「点我 +1」→ 截图「已点击 1 次」；② 点输入框再键入 `ab` → 黄色焦点环 + 文本 "ab" + 光标；证明「X 事件 → 环形队列 → 仓颉回调 → 渲染线程 acquire/submit → present」与跨线程 `cw_app_post(CW_EV_REDRAW)` 唤醒均通 | §3.1、§5.3 |
| V49 | Linux 缩放 / 关闭 / 脏位缺陷（v1.39） | `x11_input.c` 的 `resize`、`close` 模式；`XResizeWindow` 到 960×680 | ① 发现并修复跨平台缺陷：`onResize` 只更新尺寸未置 `dirty/fullDirty`，`renderOneFrame` 因此直接返回，放大后留空白条带（Win32 同隐患）——修复后整帧重绘、内容完整重排；② `WM_DELETE_WINDOW` → `[closed-check] post after destroy rc=-5`、`event loop exited with code 0, closed=true`、进程退出码 0；③ `scripts/smoke.sh` 把上述链路固化为 18 s 冒烟 | §3.1.4、§5.3 |
| V50 | 剪贴板卡死事故与 C 级 ABI 回归（v1.40） | `native/src/test/frame_test_x11.c`（不经仓颉直连 `libcw.a`）；`x11_input.c` 全模式；`scripts/smoke.sh --no-build` | ① 事故：`clipboard_fetch_sync` 用 `XPending`+`XPutBackEvent` 等 `SelectionNotify`，非匹配事件被塞回队首后下一轮又取出，UI 线程在 `service_clipboard` 里死循环——`cw_clipboard_get` 3 s 超时返回、`CW_CMD_CLOSE`/`WM_DELETE_WINDOW` 全部失效、`cw_app_run` 不返回，表现为「窗口卡住关不了」；② 修复：改用谓词 `is_our_selection_notify` + `XCheckIfEvent`（非匹配事件由 Xlib 留在队列），800 ms 截止；③ 同时统一 CLOSED 失败文案（`closed_status()` 写 `last_error`），C 级 27 项断言全 PASSED 并在 40 s 内自然退出；④ `smoke.sh` 增加 ABI 层回归后整轮 5.7 s（`--no-build`）/14.6 s（含构建） | §3.1.4、§4.4、§5.3 |
| V51 | 无窗口管理器时的纯键盘退出（v1.41） | `src/ui/ui.cj` `handleShortcut` 开头加 `Ctrl+Q`/`Ctrl+W` → `this.close()`；`x11_input.c` 新增 `ctrlq` 模式（`send_key_mod(..., ControlMask)`）；`scripts/smoke.sh` 两轮应用回归 | ① WSLg 没有标题栏关闭按钮，用户只能杀进程，补纯键盘退出（Win32 有标题栏时行为不变）；② 实测 `[key] down vk=81 mods=ctrl` → `[closed-check] post after destroy rc=-5` → `event loop exited with code 0, closed=true`，退出码 0；③ `wake_ui` 增加「窗口已销毁/已 quit 时跳过」判断，避免关闭竞态产生 `BadWindow`；④ `smoke.sh` 改为 close 与 ctrlq 两条退出路径各自校验（`tmp_linux/smoke.png`、`tmp_linux/smoke-ctrlq.png`），含 C 重编整轮 23.8 s | §3.1.4、§5.3 |
| V52 | 跨平台归档混装与示例构建修复（v1.42） | Windows：`cd examples\counter && cjpm build` 复现 `ld.lld: error: unknown file type: cw_x11.o`；WSL：`scripts/build.sh` + `scripts/smoke.sh --no-build` 回归 | ① 根因：`build.cj` 原先用 shell `del`/`rm` 清库，`ar rcs` 只会往旧归档里补/替换同名成员，Windows 编出的 `libcw.a` 里仍留着 WSL 的 ELF 成员（`cw_x11.o`/`cw_text_ft.o`/`cw_render_cpu_x11.o`），MinGW 链接器读不懂 ELF 成员直接失败；② 改为 Cangjie 侧 `remove(Path(...))` 统一清理「旧归档 + 两平台标记 + 两平台 .o」，并把跳过条件收紧为「本平台 .o 齐全且对方平台 .o 不存在」；③ 打包后用 `ar t` 校验成员必须包含本平台全部 .o、且不得混入对方 .o（按 `baseName` 比较），不符即中止并提示删空 `native/cffi`；④ 实测：Windows 根包与 `examples\counter` 均 `cjpm build success`，`ar t` 只有三个 win32 成员，运行后 `CloseMainWindow` → `event loop exited with code 0, closed=true`；⑤ 回 WSL 后 `scripts/build.sh` 自动反向重编（`ar t` 只有三个 X11 成员），`scripts/smoke.sh --no-build` C 级 ABI 自检与两条退出路径全绿；⑥ 附注：cjpm **会为依赖包执行 `build.cj`**（cwd = 该包目录），所以从 `examples/**` 直接构建同样会触发根包 pre-build，但脚本 stdout 被重定向到 `<pkg>/build-script-cache/release/<pkg>/bin/script-log`，排查构建脚本只能读该日志 | §5.3、§5.5 |
| V53 | 缩放后错位色带与帧几何（v1.43） | Windows：`examples\counter` 运行后反复缩放/最大化还原，窗口出现横向错位色带（带内像素等于渐变 t≈0.83 的行，部分文字缺失），且状态不自行恢复 | ① 根因一：脏区是**全局一份**（`g_cpu.has_dirty/dirty_*`），两槽先后提交时，先提交的帧会按后一帧的脏区贴图；② 根因二：`resize` 只在两槽都空闲时应用，否则记 `pending`；这期间 `acquire` 仍把**旧尺寸**的槽交给渲染线程按新布局绘制（超出部分被裁掉），`present` 又按 `min(slot, client)` 只贴一小块，剩余区域停在旧几何画面上，且此后没有脏区触发重绘 → 永久错位色带；③ 修复：脏区改为**按槽保存**（`cpu_slot.has_dirty/dirty_x..`），`resize` 直接丢弃 `state==2` 的旧几何帧，`present` 只贴与当前 `BITMAPINFO`（`g_cpu.w/h`）一致的槽、不一致则丢弃等重画，`acquire/submit/release` 重置槽脏位；④ `native/src/render/cw_render_cpu_x11.c` 同步改为按槽脏区 + 几何校验；⑤ 顺带去掉 `build.cj` 的「原生库已存在就跳过」，改为每次重编 C 层（C 源码改动不重编会被旧归档遮蔽）；⑥ 验证：Windows 上 8 连发不同窗口尺寸 + 两轮最大化/还原，逐帧按渐变模型（`r=26+70y/h, g=38+40y/h, b=64`）采样校验全部 OK；WSL `scripts/smoke.sh` 全绿（ABI 自检 + `close`/`ctrlq`）；Linux 960×680 缩放截图整帧正确 | §5.3、§5.5 |
| V54 | 局部重绘贴错源行（v1.44） | Windows 125% DPI：点击「点我 +1」「启用示例开关」、拖动音量滑块后，计数标签区出现棕色横带（缩放手势反而不复现） | ① 根因：`cw_render_cpu.c` 的 `present` 原用 `StretchDIBits(dc,dx,dy,rw,rh, dx,dy,rw,rh, ...)` 贴**顶朝下** DIB（`biHeight=-h`），GDI 对这类 DIB 的源 y 仍按「从底部算起」解释——传 `ySrc=dy` 实际取到 `h-dy-rh` 起的行；整帧 `(0,0,w,h)` 翻转后仍是自身，所以此前所有全帧测试都正常，只有 `submitRect` 的局部贴图会把缓冲区底部（渐变偏棕）的行贴到窗口上部；② 定位：`CW_DEBUG_DUMP=1` 把待贴槽导成 PPM，缓冲第 120 行 =（37,44,64）正确，而屏幕同位置变为（83,71,64）= 缓冲第 630 行，确认是「贴图取错源行」而非绘制错；③ 修复：新增 `cpu_blit()` 统一贴图入口，`src_y = s->h - dy - rh` 翻转一次后调 `SetDIBitsToDevice`（全帧 `dy=0, rh=h` 翻转后仍为 0，行为不变）；④ 验证：`tmp_linux\click_band.ps1` 连点两次按钮后 (500,120) 保持 (37,44,64)、截图显示「已点击 2 次」；`widget_band.ps1` 勾选复选框后标签区正常；`slider_band.ps1` 拖滑块 128→323 像素、标签区与渐变模型偏差 0 行；`resize_band.ps1` 放大 1182×803、缩小 622×413、6 连发尺寸后渐变偏差均 0 行；WSL `scripts/smoke.sh` 双退出路径仍全绿（X11 走 `XPutImage`，sx/sy 从图像左上角算，无此问题） | §5.3 |
| V20 | 组件树 / 布局 / 命中 / 文本光栅（v1.13） | `scripts/build.ps1` 后运行；点击按钮 3 次；125% 屏 | ① Element ADT（Column/Row/Text/Button/Spacer）+ 手写 builder + `layoutTree` 拍平 + 命中测试；② 文本改由 C 层 `cw_frame_text`（GDI `TextOutW` 画进 `CreateDIBSection`）渲染，中文标题「苍梧 Hello Counter」正常显示；③ 点击 `(76.8,174.4)` DIP → `hit=4`，计数器 0→3，重绘后截图文字变为「已点击 3 次」；④ 修 `cpu_ensure_locked` 先写 `g_cpu.w/h` 再建 DIB（此前 acquire 拿到 `0x0` 帧）；⑤ `WM_CLOSE` 退出码 0。截图 `docs/assets/mvp-counter-initial.png`、`mvp-counter-3.png` | §2.1、§3.3、§5.2 |
| V19 | 事件唤醒 / DIP / 按钮位 / 初始尺寸回归（v1.12） | 125% 缩放屏；PID+标题双过滤枚举窗口；`MoveWindow` 缩窗与恢复；`PostMessage` 点击与 `WM_CLOSE` | ① 修 `emit()` 不唤醒 UI 线程后 resize/pointer 全部送达；② `fx/fy = DIP = 物理 ÷ scale`：点击物理 `(400,300)` → 打印 `[pointer] down at (320,240) button=left`，标记画回物理 `(400,300)`；③ 初始客户区 `1000×750` 物理 = `800×600` DIP；④ 缩至 `622×473` 后底部色带保留（resize 补做生效）；⑤ `WM_CLOSE` → 退出码 0、无残留进程。截图 `docs/assets/mvp-dpi-125-full.png`、`mvp-dpi-125-click.png`、`mvp-resize-small.png` | §3.2、§4.4、§5.2 |

V4 可复现命令：

```bash
mkdir -p cs/common cs/specific
# cs/common/common.cj :   package cmp;  public common func foo(): String
# cs/specific/specific.cj : package cmp;  public specific func foo(): String { "I am specific (win32)" }
cjc --experimental cs/common/common.cj --output-type=chir --output-dir ./cs/common
cjc --experimental cs/specific/specific.cj \
    --common-part-chir=./cs/common/cmp.chir --common-part-cjo=./cs/common/cmp.cjo \
    --output-type=dylib --output-dir ./cs/specific
# 运行：把 libcmp.dll 放到可执行文件同目录或 PATH，再链接 main
```

未覆盖：V4 只验证了 cjc 两段编译，cjpm 项目内如何组织（§7.3 待核对）；V5 已由 V7 补全；V9 说明动态库需 NDK；V10 证明 Linux 宿主可交叉编译（只验证了静态库），armv7 只在 `android23` 上测过。**v1.12 补充（当前实现边界）**：① C UI 线程 + 仓颉事件回调仍是同步单线程；但光栅已按 §3.1 的异步方向迁移：`spawn` 一个渲染语言线程，经 `LinkedBlockingQueue<RenderJob>(4)` 收「画一帧」请求，C UI 线程只入队与 present（V21）。事件队列消费者、双后端流水线仍未实现；② 光栅是 CPU 渐变/fillRect 占位，不是 Skia，文字光栅、抗锯齿、圆角/阴影、GPU 都没有；③ 帧槽忙时跳过本帧（没有等待/合帧策略）；④ 键盘/IME 已做 keydown/up、`WM_CHAR`、IME 结果串，但预编辑（`GCS_COMPSTR`）、候选窗定位、剪贴板写入未做；⑤ C UI 线程 → 仓颉 trampoline 的 GC 并发与长跑安全未压测；⑥ 自动化测试注意：DSH 的 GUI 窗口标题也含「苍梧」，按标题枚举必须叠加 PID 过滤，否则会抓到 DSH 窗口（本机实测踩过）。iOS 需 macOS 宿主，**2026-12-05 用户明确暂不验证（暂无 macOS 环境），iOS 保持路线图状态**。 **Linux/X11 边界（v1.39）**：Wayland、XI2 多指手势、RandR 多屏独立 DPI 均未做（只读 `Xft.dpi` 作为全局 scale）；无 UIA 无障碍（`cw_uia_*` 为空实现）、无 Skia 后端；剪贴板读取在 owner 无响应时 800 ms 后静默拒绝；XIM 预编辑已按 `XIMPreeditCallbacks` 回调上报但**尚未用真实中文输入法手工验证**（WSLg 无输入法环境），Windows 侧 V26 的实机结论不能直接外推。 **v1.13 补充**：组件树/布局/命中测试与桌面卡片已落地（V20），但布局只有单行文本、Column/Row 固定 16 DIP 间距，没有换行、滚动、约束求解与环形排布；文本用 GDI `TextOutW` 光栅、度量按 0.55em/1.0em 估算而非真实字体度量（中日韩行高在长文本下会有偏差）；`State` 目前只是显式 `update` 容器，没有订阅与失效粒度。

*文档结束。修订记录：v1.3 新增 §8 实测（env、@When 嵌套/位置、common/specific 两段编译、Android 模块缺失、并发队列 API）；v1.4 用 Android/OHOS 变体 SDK 补测（API 最低 23、OHOS 静态库通过、动态库需 NDK）；v1.5 补 WSL/Linux 宿主交叉编译（V10）与 Windows armv7（V11）、Linux 宿主 `llvm-ar`/`--output-dir` 约束；v1.6 补 WSL 原生 common/specific（V12）与非交互 shell 环境加载（V13）；v1.7 开始按本文实现 MVP（`src/`、`native/`、`cjpm.toml`），补 V14 冒烟实测与实现注记；v1.8 补 MVP 输入→重绘链路实测（V15）与截图；v1.9 补指针输入补全与 DIP 换算（V16）；v1.10 补键盘/文本/IME 结果输入（V17）；v1.11 补 MVP 帧槽渲染链路（V18，CPU 光栅占位）；v1.12 按四路并行评审修复并回归：ABI 头加静态断言/错误码/`CW_EV_REDRAW`、C 侧生命周期状态机与 destroy 超时保护、帧槽 resize 补做与裁剪、仓颉侧 `run()` 单次与 `AtomicBool`、新增 `scripts/build.ps1`、修 `emit()` 唤醒缺失/DIP 方向/指针按钮位/初始 DPI 尺寸，补 V19 并订正 §4.4/§5.5/§8 与实现漂移；v1.13 补组件层（Element ADT、布局、命中测试、Hello Counter）与 C 侧 GDI 文本光栅（V20），修帧槽首建尺寸 bug；v1.14 把光栅移到 spawn 渲染线程（`LinkedBlockingQueue` 交接、退出哨兵），补 V21。*；v1.15 新增 §8 V22（Skia 接入探针：MSVC `/MT` 编译与全量 `.lib` 链接验证通过，绘制接入留作后续）。；v1.26 脏区接线（requestRedrawRect 合并 + 滑块/复选框/计数标脏，冒烟含脏区像素回归），V33；v1.39 Linux/X11 平台层落地：新增 `native/src/x11/cw_x11.c`、`native/src/render/cw_render_cpu_x11.c`、`native/src/text/cw_text_ft.{c,h}`，`build.cj` 双平台分派 + `.built-*` 标记，cjpm 链接改 `[target.*]` 分区（package 级不再写平台库），新增 `scripts/build.sh`、`scripts/smoke.sh`、`native/src/test/x11_capture.c`、`native/src/test/x11_input.c`、`scripts/ppm2png.py`，补 §8 V46–V49，并修 `onResize` 未置脏位导致缩放后不重绘的跨平台缺陷。 v1.40 修 Linux 剪贴板等待死循环（XPutBackEvent 回塞导致 UI 线程自旋、窗口关不掉，改用 XCheckIfEvent + 谓词，见 V50），统一 CLOSED 失败文案，新增 C 级 ABI 自检 `native/src/test/frame_test_x11.c` 并接入 scripts/smoke.sh，补 §8 V50；v1.41 追加无窗口管理器下的纯键盘退出（`Ctrl+Q`/`Ctrl+W`，V51）、`smoke.sh` 双退出路径回归与 `wake_ui` 关闭期防护。v1.42 修跨平台原生库混装：`build.cj` 改用 Cangjie 侧删除旧归档/标记/两平台目标文件，跳过条件加「对方平台 .o 不存在」，打包后用 `ar t` 校验成员平台，解决 Windows 上 `ld.lld: error: unknown file type: cw_x11.o` 与示例目录构建失败（V52）。；v1.60 新增范围滑块 `rangeSlider`（step 吸附、方向键、禁用态、无障碍百分比）与 `textInput(readOnly:)`，补 `--widget-test` 断言（V69）。v1.61 追加主题注入（`Theme` + `lerpColor`，73 处颜色字面量收敛）与 `column`/`row` 的 `gap`/`padding`，新增 `--layout-test` 与冒烟「布局通过」断言（V70）。 v1.43 修缩放后的错位色带：帧槽脏区改为按槽保存、resize 丢弃旧几何帧、present 校验槽几何，build.cj 改为每次重编 C 层（V53）。 v1.44 修局部重绘贴错源行：顶朝下 DIB 经 GDI 贴图时源 y 从底部算起，导致 submitRect 把缓冲底部行贴到窗口上部（“点按钮后计数标签变棕”），改用 cpu_blit() 翻转源 y 并调 SetDIBitsToDevice（V54）。 v1.45 修输入框越界绘制（滚动后光标/文字画到框外、框底留空行、滚轮方向相反）并把输入法内联预编辑改为可选、默认关闭（`CW_CMD_IME_PREEDIT` / `App.setImePreedit`，中文免预输入直接上屏）（V55）。 v1.46 仓库推上 GitHub 并让四作业 CI 全绿：补 `scripts/*.sh` 可执行位、X11 剪贴板空 owner 返回 OK/0 长度并在 UI 线程直接读自身缓存、`build.cj` 从 `CANGJIE_HOME` 解析 `llvm-ar` 并补全裸名 gcc 路径、`build.ps1` 支持无 clang 的 gcc 回退与失败时打印 `script-log`、`smoke.ps1` 按实际 DPI 换算坐标并对缺失的 UIA 桥降级为 skip（V56）。v1.47 补 P0 三件套：剪贴板闭环（新增 `cw_clipboard_set`，Win32 用 `OpenClipboard`+`CF_UNICODETEXT`，X11 经 UI 线程 `XSetSelectionOwner`；仓颉侧 `App.copyToClipboard`/`clipboardString`，输入框接 `Ctrl+C/X/V`）、输入框编辑能力（光标 530 ms 闪烁、`Ctrl+Z/Y` 撤销重做栈、双击选词、`insertText` 改逐字符插入）、窗口最小尺寸（Win32 `WM_GETMINMAXINFO` 320×240 DIP、X11 `PMinSize`、`onResize` 忽略退化尺寸），并新增 `--clipboard-test` 双平台冒烟断言（V57）。；v1.48 增加 `App.setView` 自定义视图与虚拟化 `ListView`（只绘制可见行，滚轮/方向键/点击选中），新增 `examples/list_demo` 与双平台 `--list-test` 冒烟断言（V58）。；v1.50 增加 `Element.TextArea` 多行编辑区（折行 + 可见行裁剪 + 滚动条 + 光标闪烁 + 选择/撤销/剪贴板 + `Enter` 换行），新增 `examples/editor_demo` 与双平台 `--textarea-test` 冒烟断言（V59）。 v1.51 增加通用滚动容器 `ScrollView`（视口裁剪 + 滚动条 + 偏移 API + `scroll_demo` 双端断言，V60）。 v1.52 无障碍属性对齐：新增 `cw_uia_publish_node2`（名称与值分列）、UIA `IValueProvider` 与 6/7/8 类型映射，`App.accessibilitySnapshot()` 双平台可断言，修 build.ps1 的 vcvars 探测（V61）。 v1.53 组件层：新增表格（行虚拟化 + 表头）与下拉框（叠加候选列表 + 键盘选择），`isFocusableKind` 统一可聚焦判定，`examples/table_demo` 双端断言（V62）。 v1.54 X11 输入/显示增强：XI2 触摸序列合成为指针事件、RandR 多屏 DPI 估算与屏幕变化重算，链接补 -lXi -lXrandr（V63）。 v1.55 Linux AT-SPI 桥：新增 cw_atspi.c，在 D-Bus 上暴露窗口树（Accessible/Socket/Application 接口），构建与 CI 加 libdbus-1，冒烟断言 GetChildCount（V64）。；v1.56 增加 AT-SPI 事件通知（focused / accessible-value / accessible-name，订阅走 Registry.RegisterEvent，自测用 CW_ATSPI_EVENTS=1；UIA 侧 Toggle 改读 state&0x1 并补 HasKeyboardFocus）。v1.57 修滚动容器越界绘制（新增 C ABI `cw_frame_clip` 帧内裁剪：Win32 用 `ExtTextOutW(ETO_CLIPPED)`、Linux 用新增的 `cw_text_draw_clip`，仓颉侧 `FrameBuffer.clip/clearClip`）与多行区点击光标错位（改按逐字前缀宽度映射，新增 `textAreaCaretForPoint`），补 C 级裁剪断言与 `caret=1/2/3/4` 断言（V66）。 v1.58 回收滚动条拖动（五种滚动区滑块/轨道交互、`layoutTreeWithScroll` + `scrollProvider` 注入布局、`xsend bar` 与冒烟断言、V67）；AT-SPI `focused` 事件时序问题记为已知限制。 v1.59 控件能力补齐：`enabled` 禁用态、`placeholder/maxLength/password`、列表与表格空态文案与 `scrollToListRow`/`scrollToTableRow`、`textInputText`/`setTextInputText`/`insertTextInput` 与 `listVisibleRows`/`listScrollIndex`/`tableScrollIndex` 等 getter，构造器改命名默认参数，新增 `--widget-test` 与双端冒烟断言（V68）。
| V55 | 输入框越界绘制与输入法预编辑可选（v1.45） | Windows/WSL：输入框输入较多中英混排文本后滚动滚轮，光标与文字会画到输入框外面（光标跑到框下方），框底还留一行空白；且默认即要求中文预输入 | ① 根因一：`src/ui/ui.cj` 的 `case 3` 里光标/文字的可见性判断只做了一半——光标无条件绘制，滚动后 `ly` 会落到框外；文字按 `scrollLine` 过滤，但 `visible3 = (n.height-12)/lineH` 在布局把高度压到 72 DIP 时算出 2，第 3 行被裁掉 → 框底留空；② 根因二：滚轮方向与习惯相反（`e.c>0` 时 `scrollLine+1`）；③ 修复：`visible3` 只扣顶部内边距并至少为 1；文字、选区、预编辑串、光标统一只在 `[scrollLine, scrollLine+visible3)` 内绘制，光标 x 夹到内宽、预编辑串用 `fitText()` 按剩余宽度截断；滚轮方向翻正；④ 输入法：默认**不启用**内联预编辑（X11 用 `XIMPreeditNothing|XIMStatusNothing`，中文组合输入仍经 `CW_EV_TEXT` 上屏、候选窗由输入法自己画），新增 `CW_CMD_IME_PREEDIT`（arg 1/0）与仓颉侧 `App.setImePreedit(enabled: Bool)`，运行时可切到 `XIMPreeditCallbacks`（`im_reopen()` 重建 XIC），启动前也可用 `CW_IME_PREEDIT=1`；Win32 侧接受该命令但不改变行为（系统输入法窗口负责）；⑤ 验证：`tmp_linux\input_overflow.ps1` 输入 104 字中英混排 → 框内 3 行满、光标在框内、框下方浅色像素 0；滚轮向上回到前 3 行、光标随行隐藏不出框；WSL `scripts/smoke.sh` 全绿，`frame_test_x11` 新增 `post_cmd IME_PREEDIT on/off`、`out of range -> INVALID` 三项断言 | §5.3 |
| V56 | 双平台持续集成落地（v1.46） | GitHub Actions 四作业：`native-linux` / `native-windows` / `cangjie-linux` / `cangjie-windows`（首次推送后连跑七轮，最终 4/4 全绿） | ① 内置 `setup-cangjie` 合成 action 下载仓颉 SDK（源表 + SHA-256 + `envsetup` 探测 `CANGJIE_HOME`），免去仓库变量依赖；② 首轮暴露三类问题：`scripts/*.sh` 缺可执行位（`build.sh: Permission denied`）、Xvfb 无剪贴板 owner 时 `cw_clipboard_get` 返回 TIMEOUT、MSYS2 装在临时目录不能写死 `/mnt/c/msys64`；③ 修 X11 剪贴板语义（空 owner → `CW_OK`/长度 0，自己持有时直接读缓存，避免 UI 线程向自己发 `SelectionRequest` 自等待），ABI 自检补「设置→读长度→容量不足→回读一致」四条断言；④ 构建链修复：`build.cj` 从 `CANGJIE_HOME/third_party/llvm/bin` 解析 `llvm-ar`、裸名 gcc 用 `where` 补全路径、`build.ps1` 支持无 clang 的 mingw gcc 回退并在 cjpm 失败时打印 `script-log`；⑤ 冒烟容错：坐标按实际客户区宽度换算缩放（125% 与 100% 都能命中）、`[resize]` 只校验逻辑尺寸、缺 `cw_uia.dll` 时 UIA 断言降级为 `skip`；⑥ 结果：Windows job 上像素级脏区回归（「上方不变 / 滑块重绘」）与事件、输入、退出码断言全部通过 | §5.5、§6 |
| V57 | 剪贴板闭环 / 输入框编辑 / 最小尺寸（v1.47） | Windows 与 WSL 双平台；真实修饰键 + `--clipboard-test` | ① 剪贴板：ABI 新增 `cw_clipboard_set(const char* utf8, size_t len)`（`len=0` 按 NUL 结尾，空内容=清空，X11 为异步语义：返回 OK 表示已入队）；Win32 `write_clipboard_utf8()` 用 `OpenClipboard`（失败重试 5×10 ms）+ `EmptyClipboard` + `MultiByteToWideChar` + `SetClipboardData(CF_UNICODETEXT)`，`CW_CMD_CLIPBOARD_SET` 从空实现改为调用它，`cw_clipboard_get` 空剪贴板由 `CW_ERR_PLATFORM` 改回 `CW_OK`（对齐 X11）；X11 侧 `cw_clipboard_set` 把内容放进 `g_pending_clip`（带锁）再 `cw_app_post_cmd(..., CW_CMD_CLIPBOARD_SET, 0)`，由 UI 线程 `XSetSelectionOwner`；仓颉侧 `clipboardText()`/`setClipboardText()`（`LibC.malloc` 取缓冲，因 `acquireArrayRawData` 返回 `CPointerHandle` 而非元组）与 `App.copyToClipboard`/`App.clipboardString`。② 输入框编辑：新增 `EditState` 快照 + `undoStack`/`redoStack`（各上限 100，`snapshot()` 压栈清 redo）、`Ctrl+C/X/V`、`Ctrl+Z/Y`、`selectWordAt()`（双击 400 ms 内、位移 <6 DIP 触发，词字符判定 ≥0x80/0-9/A-Z/a-z/_）、光标 530 ms 闪烁（`blinkLoop()` + `inputRectDip()` 局部标脏，失焦立即复位）、`insertText` 改逐字符插入（修复粘贴整串进入单个元素导致的删除/选择错位）。③ 尺寸约束：Win32 `WM_GETMINMAXINFO` 最小客户区 320×240 DIP 并按 `AdjustWindowRectEx` 换算；X11 `open_window` 总是设置 `PMinSize|PBaseSize`（320*scale×240*scale），`resizable=0` 追加 `PMaxSize`；`onResize` 忽略 `<1` 的退化尺寸。④ 验证：`frame_test_x11` 新增 `clipboard_set(new payload)` / `clipboard_set roundtrip matches` / `clipboard_set(empty)` / `clipboard cleared -> length 0` 四条断言；`examples/counter --clipboard-test` 在 Windows 与 WSL 均 `match=true` 且退出码 0；Windows 真实修饰键脚本 `tmp_linux\clip_ui.ps1`（`Set-Clipboard` + 点输入框 + `keybd_event` Ctrl+V/A/C/Z/Y）输出 `[clipboard] paste len=8 now=8`、`[clipboard] copy len=8 st=0`、`[undo] len=0`、`[redo] len=8` 全部 PASS；`scripts/smoke.sh` 与 `scripts/smoke.ps1` 均新增「剪贴板闭环（App API）」断言并全绿 | §5.3、§3.3 |
| V58 | 自定义视图与虚拟化列表（v1.48） | Windows 10（125% DPI）与 WSLg 双平台 | ① 新增 `App.setView(Option<() -> Element>)`：库使用者接管整棵元素树，内置演示页仅在未注入时渲染；② 新增 `Element.ListView(items, sel, scroll, rows, onSelect)` 与 `listView(...)` builder，`LayoutNode` 增加 `items/sel/scroll/rows/onSelect`，`measure` 高度 = `rows*28+2`、宽度上限 360 DIP；③ 渲染只遍历 `[first, first+rows)` 可见行（1000 项只画 12 行），选中行高亮 + 右侧滚动条按比例绘制；④ 交互：点击按行高定位选中、滚轮改首行（`e.c>=3` 时双倍步进）、方向键/PageUp·PageDown/Home·End 移动选中并自动保持可见、Enter 打印选中项；`hitTest`/`focusableIndex`/`focusIsInput` 的 kind 集合统一扩到 6；⑤ 无障碍快照对列表只暴露「N 项、选中第 M 项」，不逐行展开；⑥ 修复：`if` 两支混用 `Int32` 与字面量导致 `types Int32 and Int64 mismatch`（改为显式 `Int32(1)`/`val: Int32 = ...`）；点击在 `PointerButton` 与 `dispatchClick` 两处重复选中（保留后者）；⑦ 新增 `examples/list_demo`（1000 项 + 自定义视图 + 状态栏），`build.ps1` 一并构建；`--list-test` 断言可见区间 `(0,12,1000)`、选中 150 后 `(139,151)`、越界夹取、`setListRows(20)` 后 `first=980`；`smoke.sh`/`smoke.ps1` 各加一条 `virtual list range (App API)` 断言 | §4.1、§3.3 |
| V59 | 多行编辑区（TextArea）（v1.50） | Windows 10（125% DPI）与 WSLg 双平台 | ① 新增 `Element.TextArea(placeholder)` 与 `textArea(...)` builder，`LayoutNode` 增加 kind 7（高 10 行 = `textHeight(16)*10+16`、宽上限 480 DIP）；② 编辑状态独立于输入框：自有 `taChars/taCaret/taAnchor/taScroll/taUndo/taRedo`，折行复用与输入框相同的字符宽度累加算法（同时支持 `\n` 硬换行与按宽度软折行）；③ 渲染只遍历 `[taScroll, taScroll+rows)` 可见行，其余行裁掉，右侧按总行数比例画滚动条，空内容时显示 placeholder；④ 交互：点击按行定位光标、滚轮改首行、`↑↓` 行间移动（保持列号）、`PgUp·PgDn` 翻页、`Home·End` 行首尾、`Ctrl+A` 全选、`Shift+方向键` 扩展选区、`Enter` 插入换行（不提交）、`Ctrl+C/V/X` 走剪贴板、`Ctrl+Z/Y` 撤销重做，编辑后自动保证光标所在行可见；⑤ 光标复用输入框的 530ms 闪烁线程，仅当多行区持有焦点时切换；⑥ 公开 API：`setTextAreaText/textAreaText/textAreaLineCount/textAreaVisibleRange/textAreaCaret/insertTextArea/undoTextArea/setTextAreaRows`；⑦ 新增 `examples/editor_demo`（820×640，带初始三行文本 + 状态提示）与其 `--textarea-test`（空文本 1 行、`abc\ndef` 2 行且光标 7、200 字符折行 >2 行、可见区间夹取、`setTextAreaRows(5)`、插入 `ab→abcd` 再撤销回 `ab`），`build.sh/build.ps1` 与 `smoke.sh/smoke.ps1` 双端接入（`多行编辑区通过（折行 / 插入 / 撤销）` / `textarea wrap/insert/undo (App API)`）；⑧ 已知边界：一个窗口只支持一个多行区（与输入框同属 MVP）、双击不选词、无行号与软换行标记显示 | §4.1、§3.3 |
| V60 | 通用滚动容器（ScrollView）（v1.51） | Windows 10（125% DPI）与 WSLg 双平台 | ① 新增 `Element.ScrollView(Array<Element>, Float32, Int32)` 与 `scrollView(children, height, scroll)`；`LayoutNode` 增加 `clipY0/clipY1` 裁剪矩形（-1 不裁剪）。② 内核布局把视口外的子节点标上裁剪矩形，渲染循环与 `hitTest` 共用该判定：视口外不绘制、不可点。③ 滚轮在视口内 40 DIP/格（`|delta| ≥ 3` 时 80），右侧按内容比例画滚动条。④ 公开 `scrollOffset()` / `setScrollOffset()` / `scrollMax()` / `scrollContentHeight()` / `scrollViewportHeight()`，偏移自动夹取。⑤ `examples/scroll_demo` 覆盖 20 行内容，`--scroll-test` 断言内容高 761 / 视口 300 / 上限 461 / 夹取与设置生效；WSL 与 Windows 均 `ok=true`，WSLg 合成滚轮实测 offset 240→160 且重绘正确，Windows 合成 `WM_MOUSEWHEEL` 实测 offset 0→40→80。⑥ 双端冒烟接入：「通用滚动容器通过（内容高 / 视口高 / 偏移夹取）」。边界：一个窗口一个滚动容器、无嵌套滚动/惯性滚动/横向滚动。 | §4.1、§3.3 |
| V61 | 无障碍属性对齐（v1.52） | Windows 10（125% DPI，MSVC 18 BuildTools 构建 cw_uia.dll）与 WSLg 双平台 | ① C ABI 新增 `cw_uia_publish_node2(..., const char* name, const char* value, int32_t state)`，旧 `cw_uia_publish_node` 保留为 value=NULL 的兼容包装；Linux 侧提供空桩。② `cw_uia.cpp` 增加 `NodeCopy.value`、`IValueProvider`（`get_Value`/`get_IsReadOnly=true`/`SetValue=UIA_E_NOTSUPPORTED`）与 `UIA_ValueValuePropertyId`，类型映射补 6/7/8（List/Document/Pane）。③ Win32 转发层同时解析 `cw_uia_publish_node2`，旧 DLL 自动把值拼回名称降级。④ 仓颉侧 `CwA11yNode` 增 `value`，`publishA11yFrom` 改为「名称与值分列」（输入框/滑块/列表/多行区/滚动区域），新增 `App.accessibilitySnapshot()` 文本快照。⑤ `scripts/build.ps1` 的 vcvars 探测改为按 Community/BuildTools/Professional/Enterprise × 18/2022/17 × Program Files/(x86) 逐个探测并自动建 `build/`（此前写死 Community 路径，导致 `cw_uia.dll` 一直用旧版本、ValuePattern 缺失）。⑥ 验证：`--a11y-test` 断言 8 类控件名称/值/状态（WSL 与 Windows 均 `ok=true`）；Windows UIA 实测 `ValuePattern`（名称「输入框」、只读）与 `TogglePattern`（Off）通过，双端 smoke 全绿。 | §4.4、§5.3 |
| V62 | 组件层：表格与下拉框（v1.53） | Windows 10（125% DPI）与 WSLg | ① `Element.Table`（kind 9）：表头 + 二维行数据，行虚拟化与列表同构（数据全量、只画可见行），行高 26 DIP、奇偶行底色、右侧比例滚动条，点击按行选中、滚轮 1 行/格（`|delta|>=3` 时 2 行）、`↑↓/PgUp·PgDn/Home·End/Enter` 键盘导航；高度 = (visibleRows+1)*26+2（含表头）。② `Element.Select`（kind 10）：边框 + 当前值 + 三角箭头，展开时候选列表叠加绘制（`drawSelectPopup` 在节点循环之后），点击选项/`↑↓+Enter` 选择、`Esc` 收起、点击外部保持展开态由上层控制。③ kind 集合收敛为 `isFocusableKind()`（1/3/4/5/6/7/9/10），指针、滚轮、键盘、hitTest、无障碍共用一个判定。④ 无障碍：表格暴露「N 行，选中第 M 行」、下拉框暴露当前值。⑤ `examples/table_demo`（500 行 × 4 列 + 下拉框，窗口 820×720）与 `--table-test` 断言（行/列数、可见区间、边界夹取、行数切换、下拉取值与展开），双端冒烟接入。⑥ 修：表格高度漏算表头导致末行溢出背景、下拉框箭头由 2px 横线改为实心三角、焦点框不再画在表格/下拉框上。 | §4.1、§3.3 |
| V63 | X11：XI2 触摸输入 + RandR 多屏 DPI（v1.54） | WSLg（XWayland）+ Windows 回归 | ① `native/src/x11/cw_x11.c` 引入 `XInput2` 与 `Xrandr`：`setup_extensions()` 注册 `XI_TouchBegin/Update/End`（`deviceid=XIAllMasterDevices`）与根窗口 `RRScreenChangeNotifyMask`；**指针仍走 core 事件**——同时选 XI2 指针掩码会让同一动作投递两次，触摸则无重复风险。② `handle_xi_touch()` 把触摸序列合成为 `CW_EV_POINTER_BUTTON/MOVE/BUTTON_UP`（物理坐标 + DIP 的 fx/fy），因此触摸屏无需新事件类型即可复用现有命中测试。 ③ `query_scale()` 在缺少 `Xft.dpi` 时按 `XRRGetMonitors` 的物理尺寸估算：逐屏取 `min(横DPI, 竖DPI)/96`，取所有显示器的最大值（多屏混用以最清晰者为准）。 ④ `handle_rr_change()` 在 `RRScreenChangeNotify` 时 `XRRUpdateConfiguration` 并重算缩放，变化超过 1% 才上报 `CW_EV_DPI` + 窗口 resize 事件，避免无谓重绘。 ⑤ 构建：`build.cj` 的 `pkgConfigFlags` 与 `cjpm.toml`/各示例的 `[target.x86_64-unknown-linux-gnu]` 链接行补 `-lXi -lXrandr`（`scripts/smoke.sh` 的 ABI 自检链接行同步）。 ⑥ 验证：`CW_DEBUG_X11=1` 输出 `[cw-x11] extensions randr=88 xi2=131 scale=1.00`；Linux 冒烟九项全绿（core 指针路径无回归）；Windows 构建与冒烟不受影响。  | §5.3、§2.2 |
| V64 | Linux AT-SPI 无障碍桥（v1.55） | WSLg + `dbus-run-session`（D-Bus 实调） | ① 新增 `native/src/a11y/cw_atspi.c`（libdbus）：`cw_uia_publish_begin/node2/node` 维护节点快照，`cw_uia_publish_end` 提交；从 `X11` 层移除同名的空桩（`#ifndef CW_HAVE_ATSPI` 保护）。② 对象路径 `/org/a11y/atspi/accessible/root` 与 `/0../N`，实现 `org.a11y.atspi.Accessible`（GetChildCount/GetChildAtIndex/GetName/GetDescription/GetRoleName/GetRole/GetInterfaces/GetState/GetParent）、`org.a11y.atspi.Socket.Embed`、`org.a11y.atspi.Application.GetLocale`、`freedesktop.DBus.Introspectable`。③ 总线选择：优先 `AT_SPI_BUS_ADDRESS` → 向 `org.a11y.Bus.GetAddress` 询问 → 会话总线；`CW_ATSPI_BUS=session` 强制会话总线（自测用）。 ④ 线程：D-Bus 消息由后台线程 `dbus_connection_read_write_dispatch` 服务，节点表一把互斥锁保护。 ⑤ 构建：`build.cj` 增加 `-I native/src/a11y -DCW_HAVE_ATSPI`、`pkg-config dbus-1`，`cjpm.toml`/示例/冒烟链接补 `-ldbus-1`，CI 的 apt 列表补 `libdbus-1-dev`。 ⑥ 验证：`gdbus` 实测 `GetChildCount → (uint32 7)`、`GetName → 已点击 0 次`、`Embed` 返回 `(org.cangwu.a11y, /org/a11y/atspi/accessible/root)`；`scripts/smoke.sh` 新增「AT-SPI 桥通过（D-Bus GetChildCount uint32 7）」。 边界：只发布树结构（不发送 AT-SPI 事件，名字/角色/值为最佳近似），`accerciser` 需真实 at-spi 总线。  | §3.3、§5.3 |
| V65 | AT-SPI 事件通知（v1.56） | WSLg + `dbus-run-session`（`dbus-monitor` 实听） | ① `cw_uia_publish_end` 对上一帧快照做 diff：焦点节点（`state & 0x2`）变化发 `focused`，值与名称变化分别发 `accessible-value` / `accessible-name`；信号走 `org.a11y.atspi.Event.Object.PropertyChange`（签名 `siiv(so)`，末段 `(so)` 是源总线名与对象路径）。② 根路径新增 `org.a11y.atspi.Registry.RegisterEvent`，按订阅名（`object:property-change:focused` 等）打开对应事件；`CW_ATSPI_EVENTS=1` 供无注册中心时自测，`CW_DEBUG_ATSPI=1` 打印每帧 diff 结果。③ `dbus_threads_init_default()` 保证发布线程与 D-Bus 线程并发安全；修 `dbus_message_iter_append_basic` 传 `char*` 而非 `char**` 导致的段错误。④ 仓颉侧 `publishA11yFrom` 按 `isFocusableKind` 顺序反查焦点节点并打 `state` 焦点位；Windows UIA 的 Toggle 改读 `state & 0x1`，新增 `UIA_HasKeyboardFocusPropertyId` 读 `state & 0x2`。⑤ 冒烟新增「AT-SPI 事件通过（PropertyChange × N，含 focused 与 accessible-name）」；Windows 冒烟 26 项仍全绿。 | §5.3、§4.1、§3.4 |
| V66 | 滚动容器越界绘制与多行区光标错位（v1.57） | ① **子节点溢出容器**：`ScrollView` 的裁剪此前只做「整节点在视口外才跳过」，半行会画到容器外（截图中第 10/11 行压到面板下方）；且后端没有帧内裁剪能力。新增 C ABI `cw_frame_clip(app, slot, x, y, w, h)`（w/h≤0 清除，acquire 后自动清除）：Win32 在 `cw_render_cpu.c` 里对 `fill_rect` 求交、对文本用 `ExtTextOutW(ETO_CLIPPED, RECT)`；Linux 在 `cw_render_cpu_x11.c` 里对 `fill_rect` 求交、文本走新增的 `cw_text_draw_clip(...)`（FreeType 光栅阶段按 `dx/dy` 跳过裁剪框外像素）；仓颉侧 `FrameBuffer.clip/clearClip`，`renderFrame` 对 `n.clipY0 >= 0` 的节点设置裁剪、画完清除。② **多行区点击错位**：`taSetCaretAt` 用「行内平均字宽」估算列位置，中英混排时偏差明显；改为按 `textWidth(逐字前缀)` 求最近字符边界，并抽出 `taCaretAt` 纯映射 + 新增 `textAreaCaretForPoint(dipX, dipY)` 供测试。 | `frame_test_x11` 新增 `clip inside painted / clip outside untouched`（C 级断言，取 `0xFF000000` 底 + 4×4 裁剪框写白，框内白、框外黑）；`editor_demo --textarea-test` 新增 `caret=1/2/3/4`（"A中文B" 在 1/2/3 字与行尾处的映射）；WSL 截图 `tmp_linux/clip2.png` 与 Windows `tmp_linux/clip_win.png` 均显示行在视口底边被整齐裁断；双端 smoke 全绿。 | `§4.1、§3.3` |
| V67 | 滚动条可拖动（v1.58） | ① 五种滚动区（列表/多行区/滚动容器/表格）右侧滑块此前只绘制不可操作；新增 `barGeometry`/`barAt`/`applyBar` 与 `barDragging/barGrab/barKind`，按下命中滑块或轨道即开始拖动（轨道点击居中跳转），移动按 10 DIP 热区反算偏移并夹取，抬起结束；② 根因修复：元素树的 scroll 参数仍是旧值，新增 `layoutTreeWithScroll(el, x, y, availW, out, scrollOf)` 与 `App.scrollProvider()`，把 `listScroll/scrollY/tableScroll` 注入布局（20 处调用点统一替换）；③ 验证：`xsend cangwu bar`（新增模式）在 WSL 拖动 7 步 `[bar] table first=…`、截图 `tmp_linux/bar2.png`/`bar_win.png` 分别从 #351/#485 起；冒烟新增「滚动条拖动通过（N 次位移生效）」；④ 已知限制：AT-SPI `focused` 事件在个别时序下不触发（冒烟只硬性要求 `accessible-name`）。 | §4.1、§3.3 |
| V68 | 控件状态与文本输入增强（v1.59） | ① `Button`/`Checkbox`/`Select` 新增 `enabled`（禁用态变灰且 `dispatchClick` 直接返回，不触发点击）；② `TextInput` 新增 `placeholder`/`maxLength`/`password`（密码逐字符画 `•`、宽度按原字符算以免光标错位；`maxLength` 在 `insertText` 内按剩余容量截断，0 表示不限）；③ 列表/表格空态文案 `setListEmptyText`/`setTableEmptyText` 与程序化滚动 `scrollToListRow`/`scrollToTableRow`（把偏移夹到 `[0, maxOff]`，`maxOff<=0` 归零）；④ 文本 getter/setter `textInputText`/`setTextInputText`/`insertTextInput`、`listVisibleRows`/`listScrollIndex`/`tableScrollIndex`；⑤ 构造器改用 Cangjie 命名默认参数（`enabled!: Bool = true`、`placeholder!: String = ""` 等，参数必须带 `!`）；⑥ 自检：`examples/counter --widget-test` 断言 maxLength/文本 getter/程序化滚动，WSL 与 Windows 冒烟各加一条断言。 | §4.1、§3.3 |
| V69 | 滑块范围化与只读输入（v1.60） | ① 新增 `rangeSlider(label, value, min, max, step, onChange)` 元素（`kind = 11`）：`LayoutNode` 携带 `value/minValue/maxValue/step/onRange`，拖动、点轨道、方向键都按 `step` 吸附并夹到 `[min, max]`（`rangeValueOf`/`applyRangeSlider`/`adjustFocusedSlider`）；绘制与 `kind = 5` 共用轨道+旋钮样式，禁用态整体变灰，无障碍值按百分比暴露。② `textInput(..., readOnly: true)`：`LayoutNode.readOnly`，只读时屏蔽 `Text` 输入、退格、`Ctrl+X/V/Z/Y` 与换行，保留 `Ctrl+C`、方向键与光标移动。③ 新增自检 API `rangeSliderValue()`/`rangeSliderStep()`/`rangeSliderSnap(v)`/`textInputIsReadOnly()`，`--widget-test` 增三条断言（只读标记、初值 30、步长 5、33 → 35）。④ 双端 `--widget-test` 与 Linux 13 项 / Windows 26 项冒烟全绿。 | §4.1、§3.3 |
| V70 | 主题注入与布局内边距（v1.61） | ① 颜色收敛：新增 `src/ui/theme.cj` 的 `Theme`（27 个颜色字段）与 `lerpColor`，`render.cj`/`select_ctrl.cj` 里 73 处 `UInt32(0xFFxxxxxx)` 改为 `this.theme.*`，窗口渐变由两端色按通道插值；`App.currentTheme()` 返回在用实例、`setTheme(t)` 返回旧主题、`Theme.copy()` 提供深拷贝；② 布局：`Element.Column/Row` 扩参为 `(children, gap, padding)`，builder 提供 `gap!`/`padding!` 默认参数，measure 与 layoutTree 同步内缩与间距（嵌套容器同样生效）；③ 自检：新增 `--layout-test`（叶子节点数、padding 偏移、gap 间隔、嵌套 row 的 padding/gap、measure 含内边距）与 `--widget-test` 中的主题断言（`prev.accent == 0xFF5B8DB8`、切换后 `0xFF00FF00`）；④ 冒烟：`scripts/smoke.sh` 增「布局通过（padding 内缩 / gap 间隔 / measure 含内边距）」；⑤ 已知限制：`Theme` 未接入 Skia 后端，`padding` 只作用于 column/row 直接内容框。 | §4.1、§3.3 |
| V71 | 单元测试目录与冒烟第 0 层（v1.62） | ① `src/tests/` 新增三个测试文件（package `cangwu.tests`）：`theme_test.cj`（`lerpColor` 端点与越界夹取、中点逐通道平均、`Theme` 默认色值、`copy()` 独立性）、`layout_test.cj`（`column`/`row` 的 padding 内缩、gap 间隔、嵌套容器、`measure` 含内边距、空容器测高）、`scroll_test.cj`（`layoutTreeWithScroll` 的 `scrollOf` 注入、子项随偏移上移、裁剪矩形、内容高度 `sel`）；② 子项统一用 `spacer(h)`（`measure` 返回 `(0, h)`），不触发字体度量，Windows 上无需窗口系统也能跑；③ `scripts/smoke.sh` 与 `scripts/smoke.ps1` 增加第 0 层 `cjpm test`（12 个用例），失败即整体失败；④ 顺带修 `lerpColor` 对越界 `t` 的通道回绕（先把 `t` 夹到 `[0,1]`）；⑤ 已知限制：测试只覆盖纯逻辑（颜色/布局/滚动注入），控件交互仍靠示例的 `--*-test` 与图形冒烟。 | §6、§7 |

















