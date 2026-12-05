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
    $clang  = 'C:\Program Files\LLVM\bin\clang.exe'
    $msys   = 'C:\msys64\ucrt64'
    $llvmAr = Join-Path $home_ 'third_party\llvm\bin\llvm-ar.exe'
    $cjpm   = Join-Path $home_ 'tools\bin\cjpm.exe'

    foreach ($t in @($clang, $llvmAr, $cjpm)) {
        if (-not (Test-Path $t)) { throw "missing build tool: $t" }
    }
    if (-not (Test-Path (Join-Path $msys 'include'))) { throw "missing mingw headers under $msys" }
    $clangVer = (& $clang --version | Select-Object -First 1)
    "clang: $clangVer"
    if ($clangVer -notmatch 'version (\d+)\.') { throw "无法识别 clang 版本: $clangVer" }
    if ([int]$Matches[1] -lt 12) { throw "clang 版本过低（需 >= 12）: $clangVer" }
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
    $sys = @('-isystem', (Join-Path $msys 'x86_64-w64-mingw32\include'), '-isystem', (Join-Path $msys 'include'))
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
            & $clang --target=x86_64-w64-mingw32 -O2 -fno-stack-protector -DUNICODE -D_UNICODE @inc @sys -Wall -Wextra -c $s.src -o $s.obj
            if ($LASTEXITCODE -ne 0) { throw "clang failed: $($s.src)" }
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
    if ($LASTEXITCODE -ne 0) { throw 'cjpm build failed' }
    if (Test-Path build\cw_skia.dll) { Copy-Item build\cw_skia.dll target\release\bin\cw_skia.dll -Force }

    # 可选：无障碍桥 cw_uia.dll（MSVC + Windows SDK；缺失时静默降级，不影响主构建）
    $vcvars = 'C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat'
    if (Test-Path $vcvars) {
        $uia = 'build\cw_uia.dll'
        if (-not (Test-Path native\src\uia\cw_uia.cpp)) { }
        & cmd /c "call `"$vcvars`" >nul && cl /nologo /c /utf-8 /EHsc /MT /DUNICODE /D_UNICODE /I native\include native\src\uia\cw_uia.cpp /Fobuild\cw_uia.obj && link /nologo /DLL /OUT:$uia build\cw_uia.obj uiautomationcore.lib ole32.lib oleaut32.lib user32.lib gdi32.lib" | Out-Null
        if (Test-Path $uia) { Copy-Item $uia target\release\bin\cw_uia.dll -Force }
    }
    # 构建示例工程（框架以动态库形态被依赖）
    Push-Location examples\counter
    & $cjpm build 2>&1 | Out-Null
    $exBin = Join-Path (Get-Location) 'target\release\bin\'
    New-Item -ItemType Directory -Force $exBin | Out-Null
    Copy-Item ..\..\build\cw_skia.dll, ..\..\build\cw_uia.dll $exBin -Force -ErrorAction SilentlyContinue
    Pop-Location
    "OK: examples\counter\target\release\bin\main.exe"
}
finally { Pop-Location }






