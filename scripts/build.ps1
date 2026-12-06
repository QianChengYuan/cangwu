# scripts/build.ps1 — 苍梧 MVP 构建入口（C 胶水层 + cjpm）
#
# 为什么需要它：cjpm 不构建 native/ 下的 C 代码，只链接既有 libcw.a。
# 直接用 cjpm build 会在 clean 后失败（can not find the library 'cw'），
# 或静默链接旧的 libcw.a。本脚本负责：按需重编 .c → 重建 .a → cjpm build。
#
# 依赖：clang（LLVM 12+，MSVC 目标需 mingw-w64 头文件）、llvm-ar（仓颉自带）、cjpm 1.2.0。
# 用法：pwsh -File scripts/build.ps1 [-Clean]
param([switch]$Clean)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $env:CW_LIB_DIR) { $env:CW_LIB_DIR = Join-Path $root 'native\lib\windows_x86_64_cjnative' }
Push-Location $root
try {
    $home_ = $env:CANGJIE_HOME
    if (-not $home_) { $home_ = 'C:\CodeTools\cangjie\cangjie_1.2.0' }
    $llvmAr = Join-Path $home_ 'third_party\llvm\bin\llvm-ar.exe'
    $cjpm   = Join-Path $home_ 'tools\bin\cjpm.exe'

    # 编译器：优先本机 clang（MSVC 目标），CI 上只有 MSYS2 gcc 时退回 gcc。
    $cc = $null
    $ccKind = $null
    $target = @()
    $sys = @()
    $clang = 'C:\Program Files\LLVM\bin\clang.exe'
    if (Test-Path $clang) {
        $cc = $clang
        $ccKind = 'clang'
        $target = @('--target=x86_64-w64-mingw32', '-fno-stack-protector')
    } else {
        $g = Get-Command gcc -ErrorAction SilentlyContinue
        if ($g) {
            $cc = $g.Source
            $ccKind = 'gcc'
            $target = @('-fno-stack-protector')
        }
    }
    if (-not $cc) { throw 'missing C compiler: 需要 clang，或 PATH 中的 mingw gcc' }

    if ($ccKind -eq 'clang') {
        # clang 编 MSVC 目标需要 mingw-w64 头文件：先看常见安装位置，再从 PATH 里的 gcc 反推。
        $mingwCandidates = @('C:\msys64\ucrt64')
        if ($env:RUNNER_TEMP) { $mingwCandidates += (Join-Path $env:RUNNER_TEMP 'msys64\ucrt64') }
        if ($env:MSYS2_LOCATION) { $mingwCandidates += (Join-Path $env:MSYS2_LOCATION 'ucrt64') }
        $mingw = $mingwCandidates | Where-Object { Test-Path (Join-Path $_ 'include') } | Select-Object -First 1
        if (-not $mingw) {
            $g = Get-Command gcc -ErrorAction SilentlyContinue
            if ($g) { $mingw = Split-Path (Split-Path (Split-Path $g.Source -Parent) -Parent) -Parent }
        }
        if (-not $mingw -or -not (Test-Path (Join-Path $mingw 'include'))) {
            throw 'missing mingw headers: clang 编 MSVC 目标需要 MSYS2 UCRT64 的 include 目录'
        }
        $sys = @('-isystem', (Join-Path $mingw 'x86_64-w64-mingw32\include'), '-isystem', (Join-Path $mingw 'include'))
    }

    foreach ($t in @($llvmAr, $cjpm)) {
        if (-not (Test-Path $t)) { throw "missing build tool: $t" }
    }
    "C 编译器: $ccKind ($cc)"
    if ($ccKind -eq 'clang') {
        $clangVer = (& $cc --version | Select-Object -First 1)
        "clang: $clangVer"
        if ($clangVer -notmatch 'version (\d+)\.') { throw "无法识别 clang 版本: $clangVer" }
        if ([int]$Matches[1] -lt 12) { throw "clang 版本过低（需 >= 12）: $clangVer" }
    }
    $cjcExe = Join-Path $home_ 'bin\cjc.exe'
    if (Test-Path $cjcExe) {
        $cjcVer = (& $cjcExe --version 2>&1 | Select-Object -First 1)
        if ($cjcVer -notmatch '1\.2\.0') { throw "仓颉 SDK 版本不是 1.2.0: $cjcVer" }
        "cjc: $cjcVer"
    } else {
        throw "missing cjc: $cjcExe"
    }

    New-Item -ItemType Directory -Force native\build | Out-Null
    $srcs = @(
        [pscustomobject]@{ src = 'native\src\win32\cw_win32.c';        obj = 'native\build\cw_win32.o' },
        [pscustomobject]@{ src = 'native\src\render\cw_render_cpu.c';  obj = 'native\build\cw_render_cpu.o' },
        [pscustomobject]@{ src = 'native\src\render\cw_render_skia_loader.c'; obj = 'native\build\cw_render_skia_loader.o' }
    )
    if ($Clean) { Remove-Item native\build\* -Force -ErrorAction SilentlyContinue }

    $inc = @('-I', 'native\include', '-I', 'native\src\render')
    $objs = @()
    foreach ($s in $srcs) {
        $need = $true
        if ((Test-Path $s.obj) -and -not $Clean) {
            $need = (Get-Item $s.src).LastWriteTimeUtc -gt (Get-Item $s.obj).LastWriteTimeUtc
            $hdrs = Get-ChildItem native\include\cw\abi.h, native\src\render\cw_render.h
            foreach ($h in $hdrs) {
                if ($h.LastWriteTimeUtc -gt (Get-Item $s.obj).LastWriteTimeUtc) { $need = $true }
            }
        }
        if ($need) {
            "compile: $($s.src)"
            & $cc @target -O2 -DUNICODE -D_UNICODE @inc @sys -Wall -Wextra -c $s.src -o $s.obj
            if ($LASTEXITCODE -ne 0) { throw "$ccKind 编译失败: $($s.src)" }
        }
        $objs += $s.obj
    }

    if (Test-Path native\build\libcw.a) { Remove-Item native\build\libcw.a -Force }
    & $llvmAr rcs native\build\libcw.a @objs
    if ($LASTEXITCODE -ne 0) { throw 'llvm-ar failed' }
    & $llvmAr t native\build\libcw.a
    New-Item -ItemType Directory -Force native\cffi | Out-Null
    Copy-Item native\build\libcw.a native\cffi\libcw.a -Force

    & $cjpm build
    if ($LASTEXITCODE -ne 0) {
        # cjpm 把 build.cj 的 stdout 重定向到 script-log，失败时打出来便于排查
        Get-ChildItem -Recurse -Filter script-log -ErrorAction SilentlyContinue | ForEach-Object {
            "--- script-log: $($_.FullName)"
            Get-Content $_.FullName -Tail 15 -ErrorAction SilentlyContinue
        }
        throw 'cjpm build failed'
    }
    if (Test-Path build\cw_skia.dll) { Copy-Item build\cw_skia.dll target\release\bin\cw_skia.dll -Force }

    # 可选：无障碍桥 cw_uia.dll（MSVC + Windows SDK；缺失时静默降级，不影响主构建）
    # vcvars 位置随 VS 版本/产品名变化（Community / BuildTools / Professional…），逐个候选探测
    $vcvars = $null
    $pf = ${env:ProgramFiles}; $pf86 = ${env:ProgramFiles(x86)}
    foreach ($ed in @('Community', 'BuildTools', 'Professional', 'Enterprise')) {
        foreach ($ver in @('18', '2022', '17')) {
            foreach ($root in @($pf, $pf86)) {
                if (-not $root) { continue }
                $cand = Join-Path $root "Microsoft Visual Studio\$ver\$ed\VC\Auxiliary\Build\vcvars64.bat"
                if (Test-Path $cand) { $vcvars = $cand; break }
            }
            if ($vcvars) { break }
        }
        if ($vcvars) { break }
    }
    if (-not (Test-Path build)) { New-Item -ItemType Directory -Force build | Out-Null }
    if (Test-Path $vcvars) {
        $uia = 'build\cw_uia.dll'
        if (-not (Test-Path native\src\uia\cw_uia.cpp)) { }
        & cmd /c "call `"$vcvars`" >nul && cl /nologo /c /utf-8 /EHsc /MT /DUNICODE /D_UNICODE /I native\include native\src\uia\cw_uia.cpp /Fobuild\cw_uia.obj && link /nologo /DLL /OUT:$uia build\cw_uia.obj uiautomationcore.lib ole32.lib oleaut32.lib user32.lib gdi32.lib" | Out-Null
        if (Test-Path $uia) { Copy-Item $uia target\release\bin\cw_uia.dll -Force }
    }
    # 构建示例工程（框架以库形态被依赖）
    Push-Location examples\counter
    $exLog = & $cjpm build 2>&1 | Out-String
    $exRc = $LASTEXITCODE
    if ($exRc -ne 0) {
        ($exLog -split "`n" | Select-Object -Last 20) | ForEach-Object { $_ }
        throw 'cjpm build failed: examples\counter'
    }
    $exBin = Join-Path (Get-Location) 'target\release\bin\'
    New-Item -ItemType Directory -Force $exBin | Out-Null
    Copy-Item ..\..\build\cw_skia.dll, ..\..\build\cw_uia.dll $exBin -Force -ErrorAction SilentlyContinue
    $exe = Join-Path $exBin 'main.exe'
    if (-not (Test-Path $exe)) { throw "missing example binary: $exe" }
    Pop-Location

    # 列表示例（虚拟化列表 + 自定义视图）：失败不影响主示例，但仍要报错
    Push-Location examples\list_demo
    $ldLog = & $cjpm build 2>&1 | Out-String
    $ldRc = $LASTEXITCODE
    if ($ldRc -ne 0) {
        ($ldLog -split "`n" | Select-Object -Last 20) | ForEach-Object { $_ }
        Pop-Location
        throw 'cjpm build failed: examples\list_demo'
    }
    Pop-Location

    # 多行编辑器示例（TextArea + 自定义视图）
    Push-Location examples\editor_demo
    $edLog = & $cjpm build 2>&1 | Out-String
    $edRc = $LASTEXITCODE
    if ($edRc -ne 0) {
        ($edLog -split "`n" | Select-Object -Last 20) | ForEach-Object { $_ }
        Pop-Location
        throw 'cjpm build failed: examples\editor_demo'
    }
    Pop-Location

    # 表格与下拉框示例（Table + Select）
    Push-Location examples\table_demo
    $tbLog = & $cjpm build 2>&1 | Out-String
    $tbRc = $LASTEXITCODE
    if ($tbRc -ne 0) {
        ($tbLog -split "`n" | Select-Object -Last 20) | ForEach-Object { $_ }
        Pop-Location
        throw 'cjpm build failed: examples\table_demo'
    }
    Pop-Location

    # 滚动容器示例（ScrollView + 自定义视图）
    Push-Location examples\scroll_demo
    $scLog = & $cjpm build 2>&1 | Out-String
    $scRc = $LASTEXITCODE
    if ($scRc -ne 0) {
        ($scLog -split "`n" | Select-Object -Last 20) | ForEach-Object { $_ }
        Pop-Location
        throw 'cjpm build failed: examples\scroll_demo'
    }
    Pop-Location

    "OK: $exe"
}
finally { Pop-Location }








