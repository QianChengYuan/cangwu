// 苍梧构建脚本（cjpm build 时自动执行）
// pre-build：把 C 胶水层编译成静态库（发布包只含 C 源码，不含二进制）
//   - Windows x86_64：MinGW-w64 gcc 优先（经 cmd 设置 PATH 以加载其 DLL），否则 PATH 中的 clang
//   - Linux  x86_64：系统 cc/gcc + ar，X11/FreeType 头文件由 pkg-config 提供
// post-build：提示可选组件
//
// 静态库已存在时跳过编译；需要重编时删除对应文件后重新 cjpm build。
// Windows 与 Linux 共用 native/cffi/libcw.a（cjpm 的 [ffi.c] 路径是静态的，无法按
// 目标平台切换），因此用 .built-windows / .built-linux 标记产物归属：跨平台构建时
// 先把旧归档、旧标记和两平台的目标文件统统删掉，再编本平台的版本。
// 教训：只删归档不删目标文件、或用 `ar rcs` 往旧归档里补成员，会让归档混入另一
// 平台的对象文件，Windows 链接时直接报 `ld.lld: error: unknown file type: cw_x11.o`。

import std.process.*
import std.fs.*
import std.collection.*
import std.env.*

let LIB = "native/cffi/libcw.a"
let OBJ_DIR = "native/cffi"
let SOURCES: Array<String> = [
    "native/src/win32/cw_win32.c",
    "native/src/render/cw_render_cpu.c",
    "native/src/render/cw_render_skia_loader.c"
]
let OBJECTS: Array<String> = [
    "native/cffi/cw_win32.o",
    "native/cffi/cw_render_cpu.o",
    "native/cffi/cw_render_skia_loader.o"
]

let LINUX_OBJ_DIR = "native/cffi"
let LINUX_STAMP = "native/cffi/.built-linux"
let WINDOWS_STAMP = "native/cffi/.built-windows"
let LINUX_SOURCES: Array<String> = [
    "native/src/x11/cw_x11.c",
    "native/src/render/cw_render_cpu_x11.c",
    "native/src/text/cw_text_ft.c",
    "native/src/a11y/cw_atspi.c"
]
let LINUX_OBJECTS: Array<String> = [
    "native/cffi/cw_x11.o",
    "native/cffi/cw_render_cpu_x11.o",
    "native/cffi/cw_text_ft.o",
    "native/cffi/cw_atspi.o"
]

main(args: Array<String>): Int64 {
    let hook = if (args.size > 0) { args[0] } else { "none" }
    match (hook) {
        case "pre-build" => return buildNative()
        case "post-build" =>
            println("[cangwu] 可选组件：cw_skia.dll（Skia 后端）、cw_uia.dll（无障碍）由 scripts/build.ps1 生成并复制")
            return 0
        case _ => return 0
    }
}

func isWindows(): Bool {
    return try {
        execute("cmd", ["/c", "exit", "0"]) == 0
    } catch (e: Exception) {
        false
    }
}

func isLinux(): Bool {
    return try {
        let (code, out, _) = executeWithOutput("uname", ["-s"])
        code == 0 && String.fromUtf8(out).contains("Linux")
    } catch (e: Exception) {
        false
    }
}

func optOr(value: ?Int64, fallback: Int64): Int64 {
    return match (value) {
        case Some(v) => v
        case None => fallback
    }
}

/* 跨平台删除单个文件：不用 shell 的 del/rm，避免引号与通配符在不同 shell 下失效。 */
func deleteFileQuietly(path: String): Unit {
    try {
        if (exists(Path(path))) { remove(Path(path)) }
    } catch (e: Exception) {
        println("[cangwu] 无法删除旧文件：${path}（${e.message}）")
    }
}

/* 清理所有可能让新归档混入另一平台成员的东西：旧归档、两平台标记、两平台目标文件。 */
func cleanStaleArtifacts(): Unit {
    deleteFileQuietly(LIB)
    deleteFileQuietly(LINUX_STAMP)
    deleteFileQuietly(WINDOWS_STAMP)
    for (obj in OBJECTS) {
        deleteFileQuietly(obj)
    }
    for (obj in LINUX_OBJECTS) {
        deleteFileQuietly(obj)
    }
}


/* 归档成员只保存文件名，不带目录前缀。 */
func baseName(path: String): String {
    let i1 = optOr(path.lastIndexOf('\\'), -1)
    let i2 = optOr(path.lastIndexOf('/'), -1)
    let cut = if (i1 > i2) { i1 } else { i2 }
    if (cut < 0) {
        return path
    }
    return path[(cut + 1)..path.size]
}

/* 校验归档成员：必须包含本平台全部目标文件，且不得混入另一平台的目标文件。 */
func verifyMembers(listing: String, expected: Array<String>, forbidden: Array<String>, label: String): Bool {
    for (name in expected) {
        if (!listing.contains(baseName(name))) {
            println("[cangwu] 归档缺少成员：${name}（${label}）")
            return false
        }
    }
    for (name in forbidden) {
        if (listing.contains(baseName(name))) {
            println("[cangwu] 归档混入其它平台成员：${name}（${label}）：请删除 native/cffi 后重新构建")
            return false
        }
    }
    return true
}

func dirOf(path: String): String {
    let i1 = optOr(path.lastIndexOf('\\'), -1)
    let i2 = optOr(path.lastIndexOf('/'), -1)
    let cut = if (i1 > i2) { i1 } else { i2 }
    if (cut < 0) {
        return "."
    }
    return path[0..cut]
}

func joinArgs(args: ArrayList<String>): String {
    let sb = StringBuilder()
    var first = true
    for (arg in args) {
        if (!first) {
            sb.append(" ")
        }
        sb.append(arg)
        first = false
    }
    return sb.toString()
}

func runDirect(program: String, args: ArrayList<String>, label: String): Int64 {
    let (code, _, err) = executeWithOutput(program, args.toArray())
    if (code != 0) {
        let msg = String.fromUtf8(err)
        if (msg.size > 0) {
            println("[cangwu] ${label}失败：" + msg.trimAscii())
        }
    }
    return code
}

// gcc 依赖同目录 DLL，需要先把目录放进 PATH；通过 cmd 执行（路径不含空格时安全）
func runGcc(gccDir: String, args: ArrayList<String>, label: String): Int64 {
    let line = "set PATH=" + gccDir + ";%PATH%&& " + gccDir + "\\gcc.exe " + joinArgs(args)
    let (code, _, err) = executeWithOutput("cmd", ["/c", line])
    if (code != 0) {
        let msg = String.fromUtf8(err)
        if (msg.size > 0) {
            println("[cangwu] ${label}失败：" + msg.trimAscii())
        }
    }
    return code
}

// 在 PATH 里解析可执行文件的绝对路径（gcc 有时只以裸名返回，随后拼 .\gcc.exe 会失败）
func whereExe(name: String): ?String {
    let (code, out, _) = if (isWindows()) {
        executeWithOutput("cmd", ["/c", "where " + name])
    } else {
        executeWithOutput("sh", ["-c", "command -v " + name])
    }
    if (code != 0) {
        return None
    }
    for (line in String.fromUtf8(out).split("\n")) {
        let text = line.trimAscii()
        if (text.size > 0) {
            return Some(text)
        }
    }
    return None
}

func findGcc(): ?String {
    let candidates: Array<String> = [
        "C:\\msys64\\ucrt64\\bin\\gcc.exe",
        "C:\\msys64\\mingw64\\bin\\gcc.exe"
    ]
    for (candidate in candidates) {
        if (!exists(Path(candidate))) {
            continue
        }
        let (code, _, _) = executeWithOutput("cmd", ["/c", "set PATH=" + dirOf(candidate) + ";%PATH%&& gcc --version"])
        if (code == 0) {
            return Some(candidate)
        }
    }
    let (code, _, _) = executeWithOutput("gcc", ["--version"])
    if (code == 0) {
        // 只拿到裸名时用 where 补全路径（CI 上 C:\msys64 不存在，走的就是这条路）
        match (whereExe("gcc")) {
            case Some(path) => return Some(path)
            case None => return Some("gcc")
        }
    }
    return None
}

func findClang(): ?String {
    let (code, _, _) = executeWithOutput("clang", ["--version"])
    if (code == 0) {
        match (whereExe("clang")) {
            case Some(path) => return Some(path)
            case None => return Some("clang")
        }
    }
    return None
}

// 跨平台执行一行 shell（Windows → cmd /c，Linux → sh -c）；失败不抛异常
func shellRun(line: String): Int64 {
    return try {
        let (code, _, _) = if (isWindows()) {
            executeWithOutput("cmd", ["/c", line])
        } else {
            executeWithOutput("sh", ["-c", line])
        }
        code
    } catch (e: Exception) {
        1
    }
}

func buildNative(): Int64 {
    if (isWindows()) {
        return buildNativeWindows()
    }
    if (isLinux()) {
        return buildNativeLinux()
    }
    println("[cangwu] 当前平台的原生层尚未实现（支持 Windows x86_64 与 Linux x86_64/X11），跳过 C 编译")
    return 0
}

// 同一工作区在 Windows（PowerShell/cjpm）与 WSL 之间共享，native/cffi/libcw.a 只能有一份：
// 用 .built-linux / .built-windows 标记当前产物属于哪个平台，跨平台构建时自动重编。
func buildNativeWindows(): Int64 {
    // 不做「库已存在就跳过」：改了 C 源码却不重编，会被旧归档悄悄覆盖
    // （v1.43 就是被这个陷阱坑过）。C 层只有三四个文件，每次重编约 1~2 秒。
    if (exists(Path(LIB)) || exists(Path(LINUX_STAMP)) || exists(Path(WINDOWS_STAMP))) {
        println("[cangwu] 清理旧产物，重新编译 Windows 原生库")
    }
    cleanStaleArtifacts()
    if (!exists(Path(OBJ_DIR))) {
        try {
            Directory.create(Path(OBJ_DIR), recursive: true)
        } catch (e: Exception) {
            println("[cangwu] 无法创建目录：${OBJ_DIR}")
            return 1
        }
    }
    let gcc = findGcc()
    if (gcc.isSome()) {
        return buildWithGcc(gcc.getOrThrow())
    }
    let clang = findClang()
    if (clang.isSome()) {
        return buildWithClang(clang.getOrThrow())
    }
    println("[cangwu] 未找到 C 编译器：请安装 MinGW-w64 gcc 或把 clang 加入 PATH，然后重新 cjpm build")
    return 1
}

func ensureDir(dir: String): Bool {
    if (exists(Path(dir))) {
        return true
    }
    try {
        Directory.create(Path(dir), recursive: true)
        return true
    } catch (e: Exception) {
        println("[cangwu] 无法创建目录：${dir}")
        return false
    }
}

func pkgConfigFlags(pkgs: Array<String>): ArrayList<String> {
    let flags = ArrayList<String>()
    let args = ArrayList<String>()
    args.add("--cflags")
    for (p in pkgs) {
        args.add(p)
    }
    let (code, out, _) = executeWithOutput("pkg-config", args.toArray())
    if (code != 0) {
        return flags
    }
    for (f in String.fromUtf8(out).trimAscii().split(" ")) {
        if (f.size > 0) {
            flags.add(f)
        }
    }
    return flags
}

func findCC(): ?String {
    let candidates: Array<String> = ["cc", "gcc", "clang"]
    for (candidate in candidates) {
        let (code, _, _) = executeWithOutput(candidate, ["--version"])
        if (code == 0) {
            return Some(candidate)
        }
    }
    return None
}

// Windows 上 llvm-ar 通常不在 PATH（只随仓颉 SDK 提供），优先用 SDK 自带的那份。
func resolveLlvmAr(): String {
    match (getVariable("CANGJIE_HOME")) {
        case Some(home) =>
            var base = home
            while (base.size > 1 && (base.endsWith("\\") || base.endsWith("/"))) {
                base = base[0..base.size - 1]
            }
            let sep = if (base.contains("\\")) { "\\" } else { "/" }
            let candidate = base + sep + "third_party" + sep + "llvm" + sep + "bin" + sep + "llvm-ar.exe"
            if (base.size > 0 && exists(Path(candidate))) {
                return candidate
            }
        case None => ()
    }
    return "llvm-ar"
}

// Linux/X11：C 平台层 + FreeType 文本 + XImage 光栅后端，打成 native/cffi/libcw.a
// （与 Windows 共用 libcw.a 路径，靠 .built-* 标记区分平台，避免同一工作区互相覆盖）
func buildNativeLinux(): Int64 {
    // 同上：每次都重编，避免改源码不生效。
    if (exists(Path(LIB)) || exists(Path(WINDOWS_STAMP)) || exists(Path(LINUX_STAMP))) {
        println("[cangwu] 清理旧产物，重新编译 Linux 原生库")
    }
    cleanStaleArtifacts()
    if (!ensureDir(LINUX_OBJ_DIR)) {
        return 1
    }
    let cc = findCC()
    if (cc.isNone()) {
        println("[cangwu] 未找到 C 编译器：请安装 gcc/cc 以及 X11、FreeType 开发包（libx11-dev、libfreetype-dev）")
        return 1
    }
    let compiler = cc.getOrThrow()
    println("[cangwu] 使用 C 编译器：${compiler}（Linux/X11 平台层）")
    let pkgFlags = pkgConfigFlags(["x11", "freetype2", "xi", "xrandr", "dbus-1"])
    var index: Int64 = 0
    for (source in LINUX_SOURCES) {
        let flags = ArrayList<String>()
        flags.add("-O2")
        flags.add("-fPIC")
        flags.add("-Wall")
        flags.add("-I")
        flags.add("native/include")
        flags.add("-I")
        flags.add("native/src/render")
        flags.add("-I")
        flags.add("native/src/x11")
        flags.add("-I")
        flags.add("native/src/text")
        flags.add("-I")
        flags.add("native/src/a11y")
        flags.add("-DCW_HAVE_ATSPI")
        for (f in pkgFlags) {
            flags.add(f)
        }
        flags.add("-c")
        flags.add(source)
        flags.add("-o")
        flags.add(LINUX_OBJECTS[index])
        if (runDirect(compiler, flags, "C 编译") != 0) {
            println("[cangwu] C 编译失败：${source}")
            return 1
        }
        index = index + 1
    }
    let arArgs = ArrayList<String>()
    arArgs.add("rcs")
    arArgs.add(LIB)
    for (obj in LINUX_OBJECTS) {
        arArgs.add(obj)
    }
    if (runDirect("ar", arArgs, "静态库打包") != 0) {
        println("[cangwu] 静态库打包失败：ar")
        return 1
    }
    let (listCode, listOut, _) = executeWithOutput("ar", ["t", LIB])
    if (listCode != 0 || !verifyMembers(String.fromUtf8(listOut), LINUX_OBJECTS, OBJECTS, "Linux")) {
        return 1
    }
    shellRun("touch native/cffi/.built-linux")
    println("[cangwu] 原生库已生成：${LIB}（Linux/X11）")
    return 0
}

func compileFlags(): ArrayList<String> {
    let flags = ArrayList<String>()
    flags.add("-O2")
    flags.add("-DUNICODE")
    flags.add("-D_UNICODE")
    flags.add("-I")
    flags.add("native/include")
    flags.add("-I")
    flags.add("native/src/render")
    flags.add("-c")
    return flags
}

func buildWithGcc(gcc: String): Int64 {
    println("[cangwu] 使用 C 编译器：${gcc}")
    // 裸名（PATH 里的 gcc，如 CI 的 D:\a\_temp\msys64\ucrt64\bin）直接用，不要拼 .\gcc.exe
    let bare = !(gcc.contains("\\") || gcc.contains("/"))
    let dir = if (bare) { "" } else { dirOf(gcc) }
    var index: Int64 = 0
    for (source in SOURCES) {
        let flags = compileFlags()
        flags.add(source)
        flags.add("-o")
        flags.add(OBJECTS[index])
        let code = if (bare) {
            runDirect(gcc, flags, "C 编译")
        } else {
            runGcc(dir, flags, "C 编译")
        }
        if (code != 0) {
            println("[cangwu] C 编译失败：${source}")
            return 1
        }
        index = index + 1
    }
    let arArgs = ArrayList<String>()
    arArgs.add("rcs")
    arArgs.add(LIB)
    for (obj in OBJECTS) {
        arArgs.add(obj)
    }
    let arExe = if (bare) { "ar" } else { dir + "\\ar.exe" }
    let prefix = if (bare) { "" } else { "set PATH=" + dir + ";%PATH%&& " }
    let (code, _, _) = executeWithOutput("cmd", ["/c", prefix + arExe + " " + joinArgs(arArgs)])
    if (code != 0) {
        println("[cangwu] 静态库打包失败：${arExe}")
        return 1
    }
    let (listCode, listOut, _) = executeWithOutput("cmd", ["/c", prefix + arExe + " t " + LIB])
    if (listCode != 0 || !verifyMembers(String.fromUtf8(listOut), OBJECTS, LINUX_OBJECTS, "Windows")) {
        return 1
    }
    shellRun("echo windows-x86_64> native\\cffi\\.built-windows")
    println("[cangwu] 原生库已生成：${LIB}")
    return 0
}

func buildWithClang(clang: String): Int64 {
    println("[cangwu] 使用 C 编译器：${clang}")
    var index: Int64 = 0
    for (source in SOURCES) {
        let flags = compileFlags()
        flags.add(source)
        flags.add("-o")
        flags.add(OBJECTS[index])
        if (runDirect(clang, flags, "C 编译") != 0) {
            println("[cangwu] C 编译失败：${source}")
            return 1
        }
        index = index + 1
    }
    let ar = resolveLlvmAr()
    let arArgs = ArrayList<String>()
    arArgs.add("rcs")
    arArgs.add(LIB)
    for (obj in OBJECTS) {
        arArgs.add(obj)
    }
    let (code, _, _) = executeWithOutput(ar, arArgs.toArray())
    if (code != 0) {
        println("[cangwu] 静态库打包失败：${ar}（请把 LLVM bin 加入 PATH，或设置 CANGJIE_HOME）")
        return 1
    }
    let (listCode, listOut, _) = executeWithOutput(ar, ["t", LIB])
    if (listCode != 0 || !verifyMembers(String.fromUtf8(listOut), OBJECTS, LINUX_OBJECTS, "Windows")) {
        return 1
    }
    shellRun("echo windows-x86_64> native\\cffi\\.built-windows")
    println("[cangwu] 原生库已生成：${LIB}")
    return 0
}


