# 仓颉中心仓：包含 C 语言的仓颉三方库上传指南

> 整理日期：2026-10-04
> 适用对象：需要把"内部使用 / 封装了 C（FFI）代码"的仓颉库发布到**仓颉中心仓（Cangjie Central Repository）**的开发者
> 主要依据：仓颉中心仓官方文档（pkgdocs.cangjie-lang.cn）、cjpm 项目管理工具手册、仓颉编程语言白皮书

> ---
>
> ⚠️ **本项目适用性提示（2026-10-10 补记）**
>
> 本指南面向**"封装了 C（FFI）代码"的仓颉库**；**audio4cj 已不属此类** ——
> 它的 C 依赖（dr_libs）连同 `build.cj`、`[ffi.c]`、`third-party/`、`libs/`
> 与平台产物目录**已整体移除**，四类解码（WAV / FLAC / MP3 / Ogg 封装的 FLAC）
> 全部为纯仓颉实现，构建与发布都**不需要任何 C 工具链**。
>
> 因此本文对 audio4cj **不再适用**，请当作"其他场景的参考资料"阅读；
> audio4cj 现行的打包与发布流程见 `docs/release.md`、`cjpm.toml` 的 include 白名单
> 与 `scripts/release_bundle.py`（包内容契约校验）。
>
> ---

---

## 0. 结论速览（TL;DR）

1. **中心仓只托管"源码包"**。制品包类型固定为 `src`，`cjpm bundle` 会**强制排除所有二进制文件**（`.so` / `.a` / `.dll` / `.dylib` 等），且该规则"无关配置"——即无法通过 `include` 强行塞进去。
2. 因此，**预编译好的 C 动态库/静态库不能随仓颉库一起上传中心仓**。这是"包含 C 语言的仓颉库"上传时最核心的约束。
3. 官方认可、可落地的做法有两类：
   - **路线 A（推荐）**：随包携带 **C 源码**，用 `build.cj` 的 `stagePreBuild` 在构建时**现场编译** C 代码，再链接；包内只放 `.c/.h` 等源码。
   - **路线 B**：把 C 库当作**外部系统依赖**。仓颉库只发源码 + 链接选项，README 要求使用者先自行安装（如 `libssl-dev`）。官方标准库 `crypto` 包的 OpenSSL 依赖就是这种模式。
4. 上传动作本身很简单：配置 `cangjie-repo.toml` 里的个人 token → `cjpm bundle` → `cjpm publish`。难点全在**如何让"带 C 的库"满足 bundle 的模块检查要求**。
5. bundle 的硬性门槛：模块名/组织名合规、`cjpm.toml` 有 `description`、根目录有 `README.md` 或 `README_zh.md`、**源码依赖必须全部是中心仓形式**（本地 `path` / `git` 依赖会导致打包失败）。

---

## 1. 背景与基本概念

### 1.1 仓颉中心仓是什么

**仓颉中心仓（Cangjie Central Repository）**是仓颉语言官方的三方库托管平台，由三部分组成：

| 组成 | 作用 |
|---|---|
| 中心仓官网 `https://pkg.cangjie-lang.cn/` | 搜索/浏览制品、账号与组织管理 |
| 中心仓客户端（集成在 `cjpm`） | 命令行上传/下载制品 |
| 中心仓仓库 | 存放三方库制品包及元数据 |

### 1.2 制品、制品包、组织

- **制品包**：一个 `tar.gz` 源码压缩包，是中心仓存储三方库的**最小单元**。三个关键属性：制品名、制品版本、组织名（非必需）。
- **制品**：制品名 + 组织名相同的所有版本制品包的集合。
- **组织**：协作群体。同一组织内或无组织制品名唯一。

命名与版本规范：

- 制品名/组织名：`[A-Za-z0-9_]`，长度 `[3, 64]`，必须以字母或下划线开头；以下划线开头时，第一个非下划线字符必须是字母（如 `cangjie_demo_1`、`__Cangjie_Demo_2`）。
- 不能是仓颉关键字（大小写不敏感）；组织名不能为 `default`。
- 版本号：`主版本号.次版本号.修订版本号`，如 `0.1.2`、`123.456.789`。

### 1.3 cjpm

`cjpm`（Cangjie Package Manager）是仓颉官方项目管理工具，集成了中心仓客户端功能。与本主题相关的子命令：

```text
init      初始化模块/工作空间
build     编译当前模块
test      单元测试
bundle    将当前模块打包成"制品源码包" (.cjp) + 元数据 (meta-data.json)
publish   将制品源码包上传到中心仓
install   从中心仓下载并编译安装（仅 executable 制品）
update    更新本地中心仓索引缓存
```

---

## 2. "包含 C 语言"的仓颉库：两种形态

### 2.1 C 互操作（FFI）

仓颉通过 **FFI（Foreign Function Interface）** 与 C 互操作，核心关键字：

| 关键字 | 含义 |
|---|---|
| `foreign func` | 声明一个**在 C 侧实现**的函数 |
| `@C` | 标注结构体 / 函数，使其内存布局或调用约定与 C 二进制兼容 |
| `@CallingConv[CDECL\|STDCALL]` | 指定调用约定（默认 CDECL） |
| `unsafe` | 跨 C 调用必须置于 `unsafe` 上下文中 |
| `CString` / `CPointer<T>` / `VArray<T,$N>` / `CFunc<...>` | 与 C 对应的字符串 / 指针 / 数组 / 函数指针类型 |

关键类型映射（部分）：

| 仓颉类型 | C 类型 |
|---|---|
| `Unit` | `void` |
| `Int32` / `UInt32` | `int32_t` / `uint32_t` |
| `Int64` / `UInt64` | `int64_t` / `uint64_t` |
| `IntNative` / `UIntNative` | `ssize_t` / `size_t` |
| `Float32` / `Float64` | `float` / `double` |
| `CString` | `char*` |
| `CPointer<T>` | `T*` |
| `CFunc<(Int32)->Unit>` | `void (*)(int)` |

仓颉侧声明示例：

```cangjie
package call_c

@C
struct Point {
    var x: Int64 = 0
    var y: Int64 = 0
}

// 对应 C 侧：int32_t drawPicture(Point* point);
foreign func drawPicture(point: CPointer<Point>): Int32

main() {
    let p = unsafe { LibC.malloc<Point>() }
    unsafe {
        drawPicture(p)
        LibC.free(p)
    }
}
```

> 提示：仓库 [cjbind](https://gitcode.host/Cangjie-TPC/cjbind) 可把 C 头文件自动转换成仓颉 CFFI 声明文件，能大幅减少手写 `foreign` 声明的工作量。

### 2.2 链接 C 库的三种方式

| 方式 | 配置 | 说明 |
|---|---|---|
| 命令行参数 | `cjc -L . -l demo main.cj` | 手动指定库搜索路径与库名 |
| `link-option` | `[package] link-option = "-L . -l demo"` | 透传给链接器，适合"库装在系统路径"的场景 |
| **`[ffi.c]`**（推荐） | `[ffi.c]` 下 `demo = { path = "libs" }` | 指向存放 C 库的**目录**（如 `libs/libdemo.so` / `libdemo.dll`） |

`cjpm.toml` 中三种方式并存示例：

```toml
[package]
  name = "call_c"
  version = "1.0.0"
  output-type = "static"

# 方式二：链接系统/本地库
  link-option = "-L ./libs -ldemo"

# 方式三：声明 C 库依赖（path 为库所在目录）
[ffi.c]
  demo = { path = "libs" }
```

---

## 3. 关键约束：中心仓只收源码，二进制被强制排除

这是"带 C 的仓颉库"上传时最容易踩坑的地方。官方对 `cjpm bundle` 的打包范围规定如下：

**无关配置、默认一定会打包的文件：**
- 项目根目录的 `cjpm.toml`、`README.md`、`README_zh.md`

**无关配置、默认一定不会打包的文件：**
- 根目录的 `cjpm.lock`、`cangjie-repo.toml`
- 编译产物目录、构建脚本产物目录
- **所有二进制文件**

**其余文件：**
- 匹配任一 `include` 且不匹配任一 `exclude` → 打包
- 未配置 `include` → 打包所有不匹配 `exclude` 的文件

> 结论：`.so` / `.a` / `.dll` / `.dylib` 属于"所有二进制文件"，**永远无法进入制品包**。所以"把预编译 C 库放进去一起传"这条路走不通。

同时，`bundle` 的**模块检查**要求（任一不满足即打包失败）：

1. 模块名、组织名满足命名规格（长度 `[3,64]`、非关键字、组织名非 `default`）；
2. `cjpm.toml` 中含模块说明 `description`；
3. 根目录含 `README_zh.md` 或 `README.md`；
4. **模块的依赖项均为中心仓形式**（即 `[dependencies]` 等若使用本地 `path` / `git` 依赖会失败）。

元数据中 `artifact-type` 固定为 `"src"`，也从规格层面印证了"中心仓只托管源码"。

---

## 4. 三条可落地的上传路线

### 路线 A（推荐）：随包携带 C 源码，构建时现场编译

**思路**：把 C 代码（`.c` / `.h`）作为**源码**打进制品包；使用者 `cjpm build` 时，由 `build.cj` 的 `stagePreBuild` 任务先把 C 源码编译成库，再由仓颉链接。

白皮书明确把这种场景列为 cjpm 自定义构建的典型用例：

> "CFFI 源码依赖时需要先编译 C 文件的前置操作……开发者自定义了编译 cffi 模块的 `stagePreBuild` 任务和删除 cffi 源码的 `stagePostBuild` 任务。"

**优点**：开箱即用，使用者无需自行安装 C 库。
**代价**：使用者机器上需要有 C 编译器/构建工具（gcc/cmake）；跨平台需分平台处理。

### 路线 B：把 C 库作为外部系统依赖

**思路**：仓颉库本体只发源码 + 链接配置，C 库（如 OpenSSL）由使用者**先自行安装**；README 明确写清前置条件。

官方标准库 `crypto` 包的 OpenSSL 依赖就是范例，其文档要求：

- Linux：`sudo apt install libssl-dev`，确保目录下存在 `libcrypto.so` 与 `libcrypto.so.3`；或源码编译后把目录加入 `LD_LIBRARY_PATH` 与 `LIBRARY_PATH`。
- Windows：确保存在 `libcrypto.dll.a`(或 `libcrypto.lib`) 与 `libcrypto-3-x64.dll`，并设置 `LIBRARY_PATH` / `PATH`。
- macOS：`brew install openssl@3`，确保存在 `libcrypto.dylib` 与 `libcrypto.3.dylib`。

**优点**：包体小、无需在构建时编译 C、便于复用系统库。
**代价**：使用者必须满足环境前置；需要在 README/文档里把依赖讲清楚。

### 路线 C：与 C 解耦，做"薄绑定"

**思路**：用 `cjbind` 之类工具**预生成** CFFI 声明，把"绑定层"和"实现层"拆开；绑定层只包含仓颉声明（可纯源码上传），实现层通过路线 A/B 提供。适合"同一套 API 需要适配多种后端"的场景。

### 路线选择建议

| 场景 | 建议 |
|---|---|
| C 代码量小、可控、想开箱即用 | 路线 A |
| 依赖成熟系统库（OpenSSL/FFmpeg/数据库客户端等） | 路线 B |
| 需要多后端/多平台适配、绑定代码量大 | 路线 C（+ A/B 落地实现） |

---

## 5. 完整上传流程

以路线 A 为例，端到端演示"带 C 的仓颉库"如何上传中心仓。

### 5.1 前置：安装工具链 + 配置 token

1. 安装并验证仓颉 SDK（`cjc -v`、`cjpm -v` 可用）。
2. 登录中心仓官网，进入个人中心，**新建用户 token**。
3. 在以下三个位置之一创建 `cangjie-repo.toml`（`cjpm` 按顺序查找，命中即止）：
   1. 模块内与 `cjpm.toml` 同级目录；
   2. `$HOME/.cjpm/cangjie-repo.toml`（Windows 为 `%USERPROFILE%\.cjpm\cangjie-repo.toml`）；
   3. 仓颉 SDK 的 `tools/config/` 目录（SDK 自带默认值）。

```toml
# cangjie-repo.toml
[repository.cache]
  path = "/path/to/repository/cache"                 # 本地缓存路径，可空
  registry = "https://pkg.cangjie-lang.cn/registry"  # 中心仓地址（默认值）
  token = "user-token"                               # 你的个人 token
```

> `cangjie-repo.toml` 与 `cjpm.lock` 会被 bundle 自动排除，不会随包上传。

### 5.2 目录结构

```text
my_c_lib
├── src
│    ├── my_c_lib.cj          # 仓颉实现 + foreign 声明
│    └── ...
├── cffi                      # C 源码目录（关键：源码，不是二进制）
│    ├── include
│    │    └── mylib.h
│    ├── src
│    │    └── mylib.c
│    └── CMakeLists.txt       # 或简单用 gcc 直接编译
├── build.cj                  # 构建脚本：stagePreBuild 里编译 C
├── README.md                 # 或 README_zh.md（必需）
├── LICENSE
└── cjpm.toml
```

### 5.3 `cjpm.toml` 关键字段

```toml
[package]
  cjc-version = "1.0.0"           # 必需：仓颉 SDK 最低版本
  name = "my_c_lib"               # 必需：模块名（也是 root 包名）
  version = "1.0.0"               # 必需
  description = "对 libmylib 的仓颉封装"   # 打包必需
  output-type = "static"          # 库类制品；可用 cjpm init --type=static 自动生成
  organization = "my_org"         # 可选：组织名（需先在官网创建组织）
  authors = ["Tom"]
  repository = "https://your.git.repo/my_c_lib"
  homepage = "https://example.com/my_c_lib"
  documentation = "https://example.com/my_c_lib/docs"
  tag = ["cangjie", "ffi", "mylib"]
  category = ["Network"]          # 见 cjpm 手册分类表，大小写不敏感
  license = ["Apache-2.0"]        # 需为 SPDX Identifier

  # 关键：把 C 源码纳入打包范围；并排除 C 编译产物，避免误打包
  include = ["src", "cffi", "README.md", "cjpm.toml"]
  exclude = ["cffi/build", "*.o", "*.so", "*.a", "*.dll", "*.dylib"]

# 源码依赖必须全部为中心仓形式；本地 path/git 依赖会导致 bundle 失败
[dependencies]
  some_dep = "1.0.0"

# 链接 C：两种写法二选一
# 写法一：链接选项（配合 build.cj 编译产物目录）
  link-option = "-L ./cffi/build -lmylib"

# 写法二：ffi.c 声明（path 指向库所在目录）
[ffi.c]
  mylib = { path = "cffi/build" }
```

> 注意：路线 A 里 `include` 用于确保 `.c/.h` 被收录；`exclude` 只是"双保险"，因为二进制文件本来就会被强制排除。`link-option` 的目标目录是**使用者构建时**生成的目录，需与 `build.cj` 的输出路径保持一致。

### 5.4 用 `build.cj` 预编译 C

`build.cj` 与 `cjpm.toml` 同级，是仓颉原生的构建脚本，可在构建的不同阶段插入前置/后置任务：

```cangjie
// build.cj —— 构建前先编译 C 源码
// 函数名 stagePreBuild / stagePostBuild 为 cjpm 约定的构建阶段钩子
main() {
    // 前置：编译 cffi 目录下的 C 源码
    // ${workspace} 指向当前项目根目录
    exec("mkdir -p cffi/build && cd cffi && cmake -B build -S . && cmake --build build")
}

func stagePreBuild() {
    // 在正式编译仓颉代码之前执行
    exec("cd cffi && cmake -B build -S . && cmake --build build")
}

func stagePostBuild() {
    // 可选：编译完成后清理临时产物（不要删除 C 源码，否则使用者无法重建）
    exec("echo post build done")
}
```

> 上述 `exec(...)` 与阶段钩子与白皮书/社区示例一致（白皮书示例：`exec("cd ${workspace}/cffi && cmake && make install")`）。实际可用的 `build.cj` API（可用函数、`workspace` 变量等）请以你所用 SDK 版本的 cjpm 手册为准。

### 5.5 打包（bundle）

```shell
# 首次建议跳过测试/静态检查，先跑通打包
cjpm bundle --skip-test --skip-lint

# 正式打包（会执行编译检查、单元测试、cjlint 静态检查）
cjpm bundle
```

成功后 `target/` 目录下会生成：

```text
target
├── my_c_lib-1.0.0.cjp   # 制品源码包（本质是 tar.gz）
└── meta-data.json       # 制品元数据
```

可用 `tar -tzf` 或解压 `.cjp` 自查包内容，确认 C 源码在里面、二进制不在里面。

`bundle` 可配置项：`-V/--verbose`、`--skip-test`、`--skip-lint`。

### 5.6 发布（publish）

```shell
cjpm publish
```

`publish` 会检查 `target/` 下是否存在 `模块名-版本号.cjp` 与 `meta-data.json`；缺失或校验码不匹配时会自动重新执行 `bundle`，然后上传。

发布成功需同时满足：

1. `cangjie-repo.toml` 中配置了有效 token；
2. 制品包唯一（组织名 + 制品名 + 版本号在仓库中不存在重复）；
3. 若制品隶属某组织，token 对应用户必须是该组织成员；
4. 制品包通过中心仓的**安全扫描**。

### 5.7 上架审核与安全策略

中心仓会基于三方库要求审核**目录与内容**，并进行**静态检查、风控扫描（隐私/内容安全等）、病毒扫描**。若缺少必要性文件或发现安全隐患，会被退回，可完善后再次提交。

因此"带 C 的库"要特别注意：

- 不要尝试绕过"二进制文件不打包"的限制；
- C 源码需可审计、无恶意代码；
- 明确声明 LICENSE，且与随包 C 代码的许可证兼容（如封装 OpenSSL 需符合其许可要求）。

---

## 6. 常见问题与排错

| 现象 | 原因 | 处理 |
|---|---|---|
| `bundle` 报"依赖项均为中心仓形式" | 使用了 `path`/`git` 依赖 | 改为中心仓版本依赖，或先用 `replace`/本地联调后再切换 |
| `bundle` 报缺少 `description` | `[package]` 未配置描述 | 补 `description` |
| `bundle` 报缺少 README | 根目录无 `README.md`/`README_zh.md` | 补中文或英文 README |
| 打包后 C 库不见了 | 二进制文件被强制排除 | 改为路线 A（携源码构建）或路线 B（系统依赖） |
| 名称/组织名非法 | 长度或字符不达标、撞关键字、组织名为 `default` | 按第 1.2 节规范改名 |
| `publish` 401 / 403 | token 无效，或非组织成员 | 检查 `cangjie-repo.toml`，确认组织成员身份 |
| `publish` 409 | 同组织+同名+同版本已存在 | 提升版本号后再发 |
| `publish` 429 | 每日请求频率超限 | 次日再试 |
| 动态库链接失败 | 使用者未安装 C 库 / 路径不对 | 路线 A 确保构建期编译；路线 B 完善 README 前置说明 |
| 运行时报找不到 `.so` | 动态库搜索路径缺失 | 运行时补 `LD_LIBRARY_PATH`（Linux）等 |

---

## 7. 附录：中心仓元数据与通信规格（进阶）

### 7.1 元数据（`meta-data.json`）关键字段

由 `cjpm bundle` 生成，用于入库检查与网页展示：

```json
{
  "organization": "cangjie",
  "name": "demo",
  "version": "1.0.0",
  "cjc-version": "1.0.0",
  "description": "demo for cangjie central repository",
  "artifact-type": "src",
  "executable": false,
  "authors": ["Tom", "Joan"],
  "repository": "https://github.com/xxx",
  "homepage": "https://xxx.com",
  "documentation": "https://xxx.com/docs",
  "tag": ["cangjie", "cjpm"],
  "category": ["Network"],
  "license": ["Apache-2.0"],
  "index": { },
  "meta-version": 1
}
```

索引条目额外包含 `dependencies` / `test-dependencies` / `script-dependencies`（含 `target`、`type`、`output-type` 等平台与编译模式隔离字段）、`sha256sum`、`yanked`、`index-version`。

### 7.2 通信规格（`cjpm` 与中心仓之间的 API）

以 `cangjie-repo.toml` 的 `repository.home.registry` 为基础：

| 动作 | 方法 | URL |
|---|---|---|
| 制品包上传 | `POST` | 无组织 `/pkg/${module-name}`；组织内 `/pkg/${module-name}?organization=${org-name}` |
| 制品包下载 | `GET` | `/pkg/${module-name}/${version}[?organization=${org-name}]` |
| 索引下载 | `GET` | `/index/${mo}/${du}/${module-name}[?organization=${org-name}]` |

- 上传 header：`Authorization=${token}`；body 为"元数据版本+长度+内容"与"制品包版本+长度+内容"两段。
- 返回码：`200` 成功、`400` 参数错误、`401` 认证失败、`403` 无权限、`404` 不存在、`409` 冲突、`429` 频率超限、`>=500` 服务端故障。

### 7.3 可参考的真实"带 C"三方库

以下为 Cangjie-TPC 组织下已发布、封装了 C/C++ 的仓颉库，可作为工程实践参考：

| 库 | 封装的 C/C++ 能力 |
|---|---|
| `crypto-ffi` | OpenSSL 封装的安全密码库（摘要/对称/非对称/签名） |
| `mysqlclient-ffi` | MySQL 客户端 |
| `xml-ffi` | XML DOM / SAX 解析 |
| `bzip2-ffi`、`zlib4cj`、`compress4cj` | 压缩/解压 |
| `pbkdf2` | 基于 OpenSSL 的 PBKDF2 密钥生成 |
| `hicrypto` | 底层基于华为 openHiTLS 的密码学库 |
| `ijkplayer-ffi`、`webrtc-ffi`、`libpag-ffi`、`avif-ffi` | 音视频/播放/图形渲染 |
| `video-compress-cj`、`formula-ffi` | 视频压缩 / 数学公式渲染 |
| `cjbind` | 工具：C 头文件自动转仓颉 CFFI 声明 |

---

## 8. 参考来源

**官方文档（仓颉中心仓）**
- [中心仓概述](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/overview.html)
- [中心仓制品规格](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/artifact.html)
- [中心仓官网与组织管理](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/website_page.html)
- [中心仓客户端配置（cangjie-repo.toml / token）](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/client/config.html)
- [制品包使用（依赖、install）](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/client/download.html)
- [制品包发布（bundle / publish）](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/client/upload.html)
- [中心仓平台安全策略（上架审核）](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/agreement/safety.html)
- [中心仓元数据规格](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/appendix/meta_data.html)
- [中心仓通信规格](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/appendix/api.html)

**官方文档（cjpm / C 互操作 / 白皮书）**
- [cjpm 项目管理工具手册](https://gitcode.com/Cangjie/cangjie_docs/blob/dev/docs/tools/source_zh_cn/cmd-tools/cjpm_manual.md)（bundle / publish / include-exclude / ffi.c / output-type）
- [CJPM 介绍（HarmonyOS 开发指南）](https://developer.huawei.com/consumer/cn/doc/cangjie-guides-V5/cjpm_usage_ohos-V5)
- [包管理器（仓颉编程语言白皮书，自定义构建 stagePreBuild/stagePostBuild）](https://developer.huawei.com/consumer/cn/doc/openharmony-cangjie/cj-wp-package)
- [仓颉与 C/C++ 互操作（鸿蒙编程语言白皮书）](https://developer.huawei.com/consumer/cn/doc/guidebook/programming-language1-0000002593254720)
- [crypto.crypto 包（外部 OpenSSL 依赖范例）](https://developer.huawei.com/consumer/cn/doc/cangjie-guides-V5/crypto_package_overview-V5)

**社区资料**
- [仓颉调用 C 语言详解（类型映射 / ffi.c / link-option）](https://wolfx.cn/docs/cj/note-001)
- [仓颉编译与构建全解析（cjpm 与 [ffi.c]）](https://blog.csdn.net/qq_39132095/article/details/154229740)
- [Cangjie-TPC 三方库资源汇总](https://gitcode.host/Cangjie-TPC/TPC-Resource/overview)
- [crypto-ffi：OpenSSL 封装库](https://gitcode.com/Cangjie-TPC/crypto-ffi/tree/develop)