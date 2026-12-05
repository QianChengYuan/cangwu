<#
.SYNOPSIS
  生成一个依赖苍梧（Cangwu）框架的新仓颉 GUI 工程。

.EXAMPLE
  .\scripts\new-app.ps1 -Name MyApp
  .\scripts\new-app.ps1 -Name MyApp -Dir C:\work\MyApp -CangwuPath D:\cangjie\GUI
#>
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Dir,
    [string]$CangwuPath
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $CangwuPath) { $CangwuPath = $root }
if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_]*$') {
    throw "工程名非法：'$Name'（要求 ^[A-Za-z][A-Za-z0-9_]*$）"
}
if (-not $Dir) { $Dir = Join-Path (Get-Location) $Name }
$Dir = [System.IO.Path]::GetFullPath($Dir)
$CangwuPath = [System.IO.Path]::GetFullPath($CangwuPath)
if (-not (Test-Path (Join-Path $CangwuPath 'cjpm.toml'))) {
    throw "CangwuPath 不是仓梧仓库根（缺少 cjpm.toml）：$CangwuPath"
}
if (Test-Path $Dir) {
    if (Get-ChildItem $Dir -Force | Select-Object -First 1) { throw "目标目录非空：$Dir" }
} else {
    New-Item -ItemType Directory -Force $Dir | Out-Null
}
$rel = ([System.IO.Path]::GetRelativePath($Dir, $CangwuPath)).Replace('\', '/')
Copy-Item (Join-Path $root 'templates\app\*') $Dir -Recurse -Force
Get-ChildItem $Dir -Recurse -File | ForEach-Object {
    $text = Get-Content $_.FullName -Raw
    $text = $text.Replace('__APP_NAME__', $Name).Replace('__CANGWU_REL__', $rel)
    Set-Content $_.FullName $text -Encoding utf8
}
Write-Host "已生成工程：$Dir"
Write-Host ("依赖：cangwu = {{ path = `"{0}`" }}" -f $rel)
Write-Host ""
Write-Host "下一步："
Write-Host ("  `$env:CW_LIB_DIR = `"{0}`"" -f (Join-Path $CangwuPath 'native\lib\windows_x86_64_cjnative'))
Write-Host ("  cd `"{0}`"" -f $Dir)
Write-Host "  cjpm build"
Write-Host '  .\target\release\bin\main.exe'
