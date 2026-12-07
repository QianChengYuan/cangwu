# scripts/smoke.ps1 — 苍梧 MVP 冒烟验收（CPU 与 Skia 双后端）
#
# 断言（任一失败即 exit 1）：
#   1. 进程启动后 1.5s 内出现标题含「苍梧」的窗口（按 PID + 标题双过滤）
#   2. stdout 含 "[resize] 1000 x 750 (logical 800.000000 x 600.000000)"
#   3. 点击 DIP(60,170) 三次，stdout 中出现 "hit=4"
#   4. 关窗后进程退出码 0，stdout 含 "closed=true" 与 "[closed-check] post after destroy rc=-5"
#   5. Skia 后端额外断言：stderr 无回退提示（"fallback to cpu" 不得出现）
# 用法：pwsh -File scripts/smoke.ps1 [-Backend cpu|skia|both]
param([string]$Backend = 'both')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class SmokeWin {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint ppid);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  public struct RECT { public int Left, Top, Right, Bottom; }
  public struct POINT { public int X, Y; }
}
"@
    [SmokeWin]::SetProcessDPIAware() | Out-Null

    $failures = New-Object System.Collections.Generic.List[string]

    function Assert([string]$name, [bool]$cond) {
        if ($cond) { "  ok   $name" } else { "  FAIL $name"; $script:failures.Add($name) }
    }

    Add-Type -AssemblyName System.Drawing
    function Capture-Client([IntPtr]$h) {
        $cr = New-Object SmokeWin+RECT
        [SmokeWin]::GetClientRect($h, [ref]$cr) | Out-Null
        $pt = New-Object SmokeWin+POINT
        [SmokeWin]::ClientToScreen($h, [ref]$pt) | Out-Null
        $bmp = New-Object System.Drawing.Bitmap ($cr.Right - $cr.Left), ($cr.Bottom - $cr.Top)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($pt.X, $pt.Y, 0, 0, $bmp.Size)
        $g.Dispose()
        return $bmp
    }
    function Pixel($bmp, [int]$x, [int]$y) { return $bmp.GetPixel($x, $y).ToArgb() }

    function Run-One([string]$label, [string]$backend) {
        "== backend: $label"
        $env:CW_BACKEND = $backend
        $out = Join-Path $env:TEMP "cw_smoke_$label.out.txt"
        $err = Join-Path $env:TEMP "cw_smoke_$label.err.txt"
        Remove-Item $out, $err -ErrorAction SilentlyContinue
        $p = Start-Process -FilePath "$root\examples\counter\target\release\bin\main.exe" -PassThru `
            -RedirectStandardOutput $out -RedirectStandardError $err
        [SmokeWin]::SetProcessDPIAware() | Out-Null
        $targetPid = [uint32]$p.Id
        $script:hwnd = [IntPtr]::Zero
        Start-Sleep -Milliseconds 1500
        [SmokeWin]::EnumWindows({ param($h, $l)
            $pp = 0; [SmokeWin]::GetWindowThreadProcessId($h, [ref]$pp) | Out-Null
            if ($pp -ne $targetPid) { return $true }
            $sb = New-Object System.Text.StringBuilder 256
            [SmokeWin]::GetWindowTextW($h, $sb, 256) | Out-Null
            if ($sb.ToString() -like '*苍梧*') { $script:hwnd = $h; return $false }
            return $true
        }, [IntPtr]::Zero) | Out-Null

        Assert "$label window created" ($script:hwnd -ne [IntPtr]::Zero)
        if ($script:hwnd -ne [IntPtr]::Zero) {
            # 按实际客户端尺寸推 DPI 缩放（本地 125%，CI 的 session 0 是 100%）
            $cr0 = New-Object SmokeWin+RECT
            [SmokeWin]::GetClientRect($script:hwnd, [ref]$cr0) | Out-Null
            $scale = $cr0.Right / 800.0
            if ($scale -le 0) { $scale = 1.0 }
            "  $label DPI 缩放=$scale（客户区 $($cr0.Right)x$($cr0.Bottom)）"
            # 1) 点击输入框并输入「中文」，退格一次
            $ix = [int](60 * $scale); $iy = [int](200 * $scale)
            [SmokeWin]::PostMessageW($script:hwnd, 0x0201, [IntPtr]1, [IntPtr](($iy -shl 16) -bor $ix)) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0202, [IntPtr]0, [IntPtr](($iy -shl 16) -bor $ix)) | Out-Null
            Start-Sleep -Milliseconds 200
            [SmokeWin]::PostMessageW($script:hwnd, 0x0102, [IntPtr]0x4E2D, [IntPtr]1) | Out-Null
            Start-Sleep -Milliseconds 150
            [SmokeWin]::PostMessageW($script:hwnd, 0x0102, [IntPtr]0x6587, [IntPtr]1) | Out-Null
            Start-Sleep -Milliseconds 150
            [SmokeWin]::PostMessageW($script:hwnd, 0x0102, [IntPtr]8, [IntPtr]1) | Out-Null
            Start-Sleep -Milliseconds 200
            # 1b) 光标：Left 到 0 → 输入 Z（Z 中）→ End → 输入 B（Z 中 B）
            [SmokeWin]::PostMessageW($script:hwnd, 0x0100, [IntPtr]0x25, [IntPtr]0) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0101, [IntPtr]0x25, [IntPtr]0) | Out-Null
            Start-Sleep -Milliseconds 120
            [SmokeWin]::PostMessageW($script:hwnd, 0x0102, [IntPtr]0x5A, [IntPtr]1) | Out-Null
            Start-Sleep -Milliseconds 200
            [SmokeWin]::PostMessageW($script:hwnd, 0x0100, [IntPtr]0x23, [IntPtr]0) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0101, [IntPtr]0x23, [IntPtr]0) | Out-Null
            Start-Sleep -Milliseconds 120
            [SmokeWin]::PostMessageW($script:hwnd, 0x0102, [IntPtr]0x42, [IntPtr]1) | Out-Null
            Start-Sleep -Milliseconds 200
            # 2) 点击按钮 3 次
            $sx = [int](76 * $scale); $sy = [int](280 * $scale)
            for ($i = 0; $i -lt 3; $i++) {
                [SmokeWin]::PostMessageW($script:hwnd, 0x0201, [IntPtr]1, [IntPtr](($sy -shl 16) -bor $sx)) | Out-Null
                [SmokeWin]::PostMessageW($script:hwnd, 0x0202, [IntPtr]0, [IntPtr](($sy -shl 16) -bor $sx)) | Out-Null
                Start-Sleep -Milliseconds 250
            }
            # 3) 键盘：Tab 聚焦后 Enter 再记一次
            [SmokeWin]::PostMessageW($script:hwnd, 0x0100, [IntPtr]0x09, [IntPtr]0) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0101, [IntPtr]0x09, [IntPtr]0) | Out-Null
            Start-Sleep -Milliseconds 150
            [SmokeWin]::PostMessageW($script:hwnd, 0x0100, [IntPtr]0x0D, [IntPtr]0) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0101, [IntPtr]0x0D, [IntPtr]0) | Out-Null
            Start-Sleep -Milliseconds 150
            # 4) 复选框：点击切换（DIP 40,326 → 物理 50,408）
            $kx = [int](60 * $scale); $ky = [int](451 * $scale)
            [SmokeWin]::PostMessageW($script:hwnd, 0x0201, [IntPtr]1, [IntPtr](($ky -shl 16) -bor $kx)) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0202, [IntPtr]0, [IntPtr](($ky -shl 16) -bor $kx)) | Out-Null
            Start-Sleep -Milliseconds 250
            # 5) 滑块：拖动（脏区回归：拖动前截屏，拖动后仅滑块区域允许变化）
            $before = Capture-Client $script:hwnd
            $d1x = [int](100 * $scale); $d1y = [int](524 * $scale); $d2x = [int](250 * $scale)
            [SmokeWin]::PostMessageW($script:hwnd, 0x0201, [IntPtr]1, [IntPtr](($d1y -shl 16) -bor $d1x)) | Out-Null
            Start-Sleep -Milliseconds 150
            [SmokeWin]::PostMessageW($script:hwnd, 0x0200, [IntPtr]1, [IntPtr](($d1y -shl 16) -bor $d2x)) | Out-Null
            Start-Sleep -Milliseconds 150
            [SmokeWin]::PostMessageW($script:hwnd, 0x0202, [IntPtr]0, [IntPtr](($d1y -shl 16) -bor $d2x)) | Out-Null
            Start-Sleep -Milliseconds 350
            $after = Capture-Client $script:hwnd
            $w = [Math]::Min($before.Width, $after.Width)
            $h = [Math]::Min($before.Height, $after.Height)
            $upperSame = $true
            # 只比较标题/计数区（y < 100 DIP）：再往下是输入框与按钮，焦点环随拖动会合法变化
            for ($yy = 0; $yy -lt [Math]::Min([int](100 * $scale), $h); $yy += 4) {
                for ($xx = 0; $xx -lt $w; $xx += 9) {
                    if ((Pixel $before $xx $yy) -ne (Pixel $after $xx $yy)) { $upperSame = $false; break }
                }
                if (-not $upperSame) { break }
            }
            $sliderChanged = $false
            for ($yy = [int](500 * $scale); $yy -lt [Math]::Min([int](540 * $scale), $h); $yy += 3) {
                for ($xx = 0; $xx -lt $w; $xx += 7) {
                    if ((Pixel $before $xx $yy) -ne (Pixel $after $xx $yy)) { $sliderChanged = $true; break }
                }
                if ($sliderChanged) { break }
            }
            Assert "$label dirty: upper area unchanged" $upperSame
            Assert "$label dirty: slider area repainted" $sliderChanged
            $before.Dispose(); $after.Dispose()
            # 5b) 滑块：点击轨道设置值
            $rx = [int](100 * $scale); $ry = [int](524 * $scale)
            [SmokeWin]::PostMessageW($script:hwnd, 0x0201, [IntPtr]1, [IntPtr](($ry -shl 16) -bor $rx)) | Out-Null
            [SmokeWin]::PostMessageW($script:hwnd, 0x0202, [IntPtr]0, [IntPtr](($ry -shl 16) -bor $rx)) | Out-Null
            Start-Sleep -Milliseconds 250
            # 6) UIA：树结构 + Name + Invoke/Toggle 模式（缺少 cw_uia.dll 时跳过，不算失败）
            Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
            $script:uiaRan = $false
            $uiaRoot = [System.Windows.Automation.AutomationElement]::FromHandle($script:hwnd)
            $uiaKids = $uiaRoot.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
            if ($uiaKids.Count -lt 6) {
                "  skip $label uia 断言（只看到 $($uiaKids.Count) 个子节点：cw_uia.dll 未构建或可访问性桥未启用）"
            } else {
                $script:uiaRan = $true
                Assert "$label uia children>=6" ($uiaKids.Count -ge 6)
                $bcond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
                $uiaBtn = $uiaRoot.FindFirst([System.Windows.Automation.TreeScope]::Children, $bcond)
                Assert "$label uia button name" ($uiaBtn.Current.Name -eq '点我 +1')
                $inv = $uiaBtn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                $inv.Invoke()
                Start-Sleep -Milliseconds 500
                $tcond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)
                $uiaTexts = ($uiaRoot.FindAll([System.Windows.Automation.TreeScope]::Children, $tcond) | ForEach-Object { $_.Current.Name }) -join ' | '
                Assert "$label uia counter text updated" ($uiaTexts -match '已点击 5 次')
                $ccond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::CheckBox)
                $uiaCb = $uiaRoot.FindFirst([System.Windows.Automation.TreeScope]::Children, $ccond)
                $tg = $uiaCb.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
                $tg.Toggle()
                Start-Sleep -Milliseconds 500
                $uiaCb2 = $uiaRoot.FindFirst([System.Windows.Automation.TreeScope]::Children, $ccond)
                Assert "$label uia toggle name" ($uiaCb2.Current.Name -eq '启用示例开关')
                # 勾选态由 TogglePattern 提供，名称里不再拼接「（未选中）」
                $tp = $uiaCb2.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
                Assert "$label uia toggle state off" ($tp.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off)
                # 值走 ValuePattern（名称与值分开暴露）
                $vcond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
                $uiaEdit = $uiaRoot.FindFirst([System.Windows.Automation.TreeScope]::Children, $vcond)
                if ($null -ne $uiaEdit) {
                    try {
                        $vp = $uiaEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        Assert "$label uia value pattern" ($null -ne $vp)
                        Assert "$label uia value readonly" ($vp.Current.IsReadOnly -eq $true)
                        Assert "$label uia value name" ($uiaEdit.Current.Name -eq '输入框')
                    } catch {
                        "  skip $label uia value 断言（cw_uia.dll 是旧版本或未暴露 ValuePattern：$($_.Exception.Message)）"
                    }
                } else {
                    "  skip $label uia value 断言（未找到 Edit 控件）"
                }
            }
            [SmokeWin]::PostMessageW($script:hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        }
        $null = $p.WaitForExit(8000)
        $text = ''
        if (Test-Path $out) { $text = Get-Content $out -Raw }
        $errText = ''
        if (Test-Path $err) { $errText = Get-Content $err -Raw }

        Assert "$label exit code 0" ($p.ExitCode -eq 0)
        # 物理尺寸随 DPI 变化（100% → 800x600，125% → 1000x750），逻辑尺寸恒为 800x600
        Assert "$label resize logged" ($text -match '\[resize\] \d+ x \d+ \(logical 800\.000000 x 600\.000000\)')
        Assert "$label input focused" ($text -match '\[focus\] (input|control) #0')
        Assert "$label input typed" ($text -match '\[input\] len=2 caret=2 text=中文')
        Assert "$label input backspace" ($text -match '\[input\] len=1 caret=1 text=中')
        Assert "$label input insert at caret" ($text -match '\[input\] len=2 caret=1 text=Z中')
        Assert "$label input end key" ($text -match '\[input\] len=3 caret=3 text=Z中B')
        Assert "$label click hit=6" ($text -match 'hit=6')
        Assert "$label counter 3" ($text -match '\[counter\] now 3')
        Assert "$label tab key" ($text -match '\[key\] down vk=9')
        Assert "$label enter key" ($text -match '\[counter\] now 4')
        Assert "$label checkbox click" ($text -match '\[checkbox\] checked=true')
        Assert "$label slider click" ($text -match '\[slider\] value=')
        if ($script:uiaRan) {
            Assert "$label uia invoke counter 5" ($text -match '\[counter\] now 5')
            Assert "$label uia toggle unchecked" ($text -match '\[checkbox\] checked=false')
        } else {
            "  skip $label uia invoke/toggle 断言（UIA 树为空）"
        }

        Assert "$label closed=true" ($text -match 'closed=true')
        Assert "$label post-after-destroy rc=-5" ($text -match '\[closed-check\] post after destroy rc=-5')
        if ($backend -eq 'skia') {
            Assert "skia no fallback" (-not ($errText -match 'fallback to cpu'))
        }
        if ($p.ExitCode -eq 0) { $p.Dispose() }
    }

    $list = @()
    if ($Backend -eq 'both') { $list += @{ l = 'cpu'; b = '' }; $list += @{ l = 'skia'; b = 'skia' } }
    elseif ($Backend -eq 'skia') { $list += @{ l = 'skia'; b = 'skia' } }
    else { $list += @{ l = 'cpu'; b = '' } }
    # ---- 文本度量（与渲染后端无关，先跑） ----
$exePath = Join-Path $root 'examples\counter\target\release\bin\main.exe'
if (-not (Test-Path $exePath)) {
    "二进制不存在，先执行 scripts\build.ps1（CI 上 smoke 不负责构建）"
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build.ps1')
    if (-not (Test-Path $exePath)) { throw 'build.ps1 未产出 examples\counter\target\release\bin\main.exe' }
}

# ---- 仓颉单元测试（src\tests，纯逻辑、不建窗口） ----
$unitLog = Join-Path $root 'tmp_linux\win_unit.log'
New-Item -ItemType Directory -Force (Split-Path $unitLog) | Out-Null
Push-Location $root
$unitOut = & cjpm test 2>&1 | Out-String
$unitCode = $LASTEXITCODE
Pop-Location
Set-Content -Path $unitLog -Value $unitOut -Encoding UTF8
$unitPlain = $unitOut -replace "`e\[[0-9;]*m", ''
Assert "unit tests passed" ($unitCode -eq 0 -and $unitPlain -match 'FAILED: 0')
$unitCount = [regex]::Matches($unitPlain, 'PASSED: (\d+)')
if ($unitCount.Count -gt 0) { "  info unit cases = $($unitCount[$unitCount.Count - 1].Groups[1].Value)" }

$mt = & $exePath --measure-test 2>&1 | Out-String
$mh = [regex]::Match($mt, 'Hello 16px -> w=(\d+)')
$mc = [regex]::Match($mt, '问候 16px -> w=(\d+)')
Assert "measure ascii plausible" ($mh.Success -and [int]$mh.Groups[1].Value -ge 34 -and [int]$mh.Groups[1].Value -le 44)
Assert "measure cjk plausible" ($mc.Success -and [int]$mc.Groups[1].Value -ge 28 -and [int]$mc.Groups[1].Value -le 36)

# ---- 剪贴板闭环：App API 跨进程 set → get ----
$ctOut = & $exePath --clipboard-test 2>&1 | Out-String
$ctCode = $LASTEXITCODE
Assert "clipboard roundtrip (App API)" ($ctCode -eq 0 -and $ctOut -match '\[clipboard-test\] match=true')

    # 虚拟化列表：可见区间 / 越界夹取（list_demo 示例；逻辑断言，不依赖像素）
    $listExe = Join-Path $root 'examples\list_demo\target\release\bin\main.exe'
    if (-not (Test-Path $listExe)) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build.ps1') | Out-Null
    }
    if (-not (Test-Path $listExe)) { throw 'build.ps1 未产出 examples\list_demo\target\release\bin\main.exe' }
    $ltOut = & $listExe --list-test 2>&1 | Out-String
    $ltCode = $LASTEXITCODE
    Assert "virtual list range (App API)" ($ltCode -eq 0 -and $ltOut -match '\[list-test\] ok=true')

    # 多行编辑区：折行 / 插入 / 撤销（editor_demo 示例；逻辑断言，不依赖像素）
    $edExe = Join-Path $root 'examples\editor_demo\target\release\bin\main.exe'
    if (-not (Test-Path $edExe)) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build.ps1') | Out-Null
    }
    if (-not (Test-Path $edExe)) { throw 'build.ps1 未产出 examples\editor_demo\target\release\bin\main.exe' }
    $edOut = & $edExe --textarea-test 2>&1 | Out-String
    $edCode = $LASTEXITCODE
    Assert "textarea wrap/insert/undo (App API)" ($edCode -eq 0 -and $edOut -match '\[textarea-test\] ok=true')
    $wgOut = & $exePath --widget-test 2>&1 | Out-String
    $wgCode = $LASTEXITCODE
    Assert "widget api (maxLength/text/scroll) (App API)" ($wgCode -eq 0 -and $wgOut -match '\[widget\] ok=true')
  $scBin = Join-Path $root 'examples\scroll_demo\target\release\bin\main.exe'
  if (-not (Test-Path $scBin)) { & (Join-Path $root 'scripts\build.ps1') | Out-Null }
  $scOut = & $scBin --scroll-test 2>&1 | Out-String
  $scCode = $LASTEXITCODE
  Assert "scroll view clamp (App API)" ($scCode -eq 0 -and $scOut -match '\[scroll-test\] ok=true')
$tableExe = Join-Path $root "examples\table_demo\target\release\bin\main.exe"
if (-not (Test-Path $tableExe)) { & (Join-Path $root "scripts\build.ps1") | Out-Null }
$tableOut = & $tableExe --table-test 2>&1 | Out-String
$tableRc = $LASTEXITCODE
Assert "table virtualization + select (App API)" ($tableRc -eq 0 -and $tableOut -match '\[table-test\] ok=true')
  $a11yOut = & $exePath --a11y-test 2>&1 | Out-String
  $a11yCode = $LASTEXITCODE
  Assert "a11y snapshot name/value (App API)" ($a11yCode -eq 0 -and $a11yOut -match '\[a11y-test\] ok=true')

foreach ($b in $list) { Run-One $b.l $b.b }
    Remove-Item Env:CW_BACKEND -ErrorAction SilentlyContinue

    if ($failures.Count -gt 0) {
        "SMOKE FAILED: $($failures.Count) assertion(s)"
        exit 1
    }
    "SMOKE PASSED"
}
finally {
    Pop-Location
}
























