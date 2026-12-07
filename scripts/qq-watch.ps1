# qq-watch.ps1 —— 把「QQ 小号收到的私聊」自动粘进 DSH 的输入框，唤醒 agent。
#
# 原理：NapCat 的 OneBot HTTP 接口能读消息；这个脚本轮询它，发现主号新消息就
# 把文本写进剪贴板，激活 DSH 窗口，Ctrl+V + Enter，于是 agent 收到一条真正的
# 用户消息，正常跑工具；agent 处理完用 qq-send.ps1 把结果发回 QQ。
#
# 用法（后台跑）：
#   powershell -NoProfile -ExecutionPolicy Bypass -File qq-watch.ps1
# 参数：
#   -MainUin   只接受这个号发来的私聊（默认 2707205622）
#   -IntervalSec 轮询间隔（默认 4 秒）
#   -Once      只扫一次（调试用）
param(
    [long]$MainUin = 2707205622,
    [int]$IntervalSec = 4,
    [switch]$Once,
    [switch]$TestFocus,
    # NapCat 的 OneBot 配置（从这里读 HTTP token），按需改成自己的路径
    [string]$NapCatConfig = 'D:\Deepseek\news\qq-bridge\napcat\config\onebot11_1684462808.json',
    [string]$Base = 'http://127.0.0.1:3000'
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'
$config = Get-Content $NapCatConfig -Raw | ConvertFrom-Json
$token = $config.network.httpServers[0].token
$base = $Base
$stateFile = Join-Path $PSScriptRoot 'qq-inbound-state.json'
$logFile = Join-Path $PSScriptRoot 'qq-watch.log'

function Write-Log([string]$line) {
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -LiteralPath $logFile -Value "[$stamp] $line" -Encoding UTF8
}

if (Test-Path -LiteralPath $stateFile) {
    $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
} else {
    $state = [pscustomobject]@{ lastTime = 0 }
}
$lastTime = [long]$state.lastTime

Add-Type -AssemblyName System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class W {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    public static uint GetForegroundPid() { uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid); return pid; }
    public static void Minimize(IntPtr h) { ShowWindow(h, 6); }
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, IntPtr dwExtraInfo);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    public static void ForceForeground(IntPtr hWnd) {
        IntPtr fg = GetForegroundWindow();
        uint pid; uint fgThread = GetWindowThreadProcessId(fg, out pid);
        uint myThread = GetCurrentThreadId();
        bool attached = false;
        if (fgThread != 0 && fgThread != myThread) { attached = AttachThreadInput(fgThread, myThread, true); }
        try { ShowWindow(hWnd, 9); SetForegroundWindow(hWnd); }
        finally { if (attached) { AttachThreadInput(fgThread, myThread, false); } }
    }
    public static void ClickAt(int x, int y) {
        SetCursorPos(x, y);
        mouse_event(0x0002, 0, 0, 0, IntPtr.Zero);
        Thread.Sleep(60);
        mouse_event(0x0004, 0, 0, 0, IntPtr.Zero);
    }
}
'@

function Get-DshWindow {
    $best = $null
    foreach ($p in Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue) {
        if ($p.MainWindowHandle -ne 0 -and $p.MainWindowTitle -like '*DeepSeek Harness*') {
            if ($null -eq $best -or $p.MainWindowHandle -ne $best.MainWindowHandle) { $best = $p }
        }
    }
    return $best
}

# 2026-11-19 master 明确要求：**不要再用 ShowWindow 拉窗口**（拉出来是点不动的死窗口）。
# 现在关窗时只记录 + 最多每 10 分钟提醒一次，消息压着不丢，等 master 自己从托盘打开。
# 2026-11-19 恢复「关窗自愈」路径：master 明确要求窗口关闭时也要能收到 QQ 消息并自动拉起回复。
# 说明：ShowWindow 拉起的窗口可以注入（已验证 injected(verified)），但鼠标可能点不动；
#      因此拉起后会用 place-dsh-window.ps1 做一次 SW_MAXIMIZE，避免历史坏几何（高度 43k）覆盖。
# 2026-11-19：隐藏窗口被 ShowWindow 恢复后，Process.MainWindowHandle 可能仍是 0（缓存/未刷新）。
# 用 EnumWindows 按 PID 直接找 Chrome_WidgetWin_1，绕开 MainWindowHandle。
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class DSHW {
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
}
"@ -ErrorAction SilentlyContinue

function Get-DshHwndByEnum {
    $pids = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if ($pids.Count -eq 0) { return [IntPtr]::Zero }
    $script:dshFound = @()
    $cb = [DSHW+EnumWindowsProc]{
        param($h, $l)
        $procId = 0
        [void][DSHW]::GetWindowThreadProcessId($h, [ref]$procId)
        if ($pids -contains [int]$procId) {
            $cls = New-Object System.Text.StringBuilder 256
            [void][DSHW]::GetClassNameW($h, $cls, 256)
            if ($cls.ToString() -eq 'Chrome_WidgetWin_1') {
                $script:dshFound += [pscustomobject]@{ Hwnd = $h; Visible = [DSHW]::IsWindowVisible($h) }
            }
        }
        return $true
    }
    [void][DSHW]::EnumWindows($cb, [IntPtr]::Zero)
    if ($script:dshFound.Count -eq 0) { return [IntPtr]::Zero }
    $best = @($script:dshFound | Sort-Object Visible -Descending)[0]
    return $best.Hwnd
}
function Ensure-DshWindow {
    $w = Get-DshWindow
    if ($null -ne $w) { return $w }

    # 2026-11-19 实测：启动桌面快捷方式（等价于用户双击）能让应用自己把窗口显示出来，
    # 且不需要 ShowWindow —— 这是目前最干净的自愈方式。
    $lnk = 'C:\Users\Lenovo\Desktop\DeepSeek Harness.lnk'
    if (Test-Path $lnk) {
        Write-Log 'dsh window closed; reviving via explorer shell launch'
        $lx = Join-Path $PSScriptRoot 'launch-via-explorer.ps1'
        if (Test-Path $lx) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lx | Out-Null
            Start-Sleep -Milliseconds 500
        }
        $dbl = Join-Path $PSScriptRoot 'dblclick-desktop-icon.ps1'
        if (Test-Path $dbl) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $dbl | Out-Null
            Start-Sleep -Milliseconds 500
        }
        for ($i = 0; $i -lt 24; $i++) {
            Start-Sleep -Milliseconds 700
            $w = Get-DshWindow
            if ($null -ne $w) { break }
            $hw = Get-DshHwndByEnum
            if ($hw -ne [IntPtr]::Zero) {
                $w = [pscustomobject]@{ MainWindowHandle = $hw; MainWindowTitle = 'DeepSeek Harness (enum)' }
                break
            }
        }
        if ($null -ne $w) {
            Write-Log 'window revived (explorer launch / double-click fallback)'
            $focus = Join-Path $PSScriptRoot 'focus-dsh.ps1'
            if (Test-Path $focus) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $focus -Quiet | Out-Null }
            Start-Sleep -Milliseconds 800
            return $w
        }
    }

    # 兜底：老办法（ShowWindow 链），仅当快捷方式无效时使用
    Write-Log 'shortcut revive failed; falling back to ShowWindow chain'
    $script:RestoredWindow = $true
    $restore = Join-Path $PSScriptRoot 'restore-dsh-window.ps1'
    if (Test-Path $restore) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $restore | Out-Null; Start-Sleep -Milliseconds 1500 }
    $place = Join-Path $PSScriptRoot 'place-dsh-window.ps1'
    if (Test-Path $place) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $place | Out-Null; Start-Sleep -Milliseconds 800 }
    $focus = Join-Path $PSScriptRoot 'focus-dsh.ps1'
    if (Test-Path $focus) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $focus -Quiet | Out-Null; Start-Sleep -Milliseconds 500 }
    $w2 = Get-DshWindow
    if ($null -eq $w2) {
        $hw = Get-DshHwndByEnum
        if ($hw -ne [IntPtr]::Zero) {
            $w2 = [pscustomobject]@{ MainWindowHandle = $hw; MainWindowTitle = 'DeepSeek Harness (enum)' }
        }
    }
    return $w2
}

function Get-ComposerElement($hwnd) {
    try {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes -ErrorAction Stop
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
        if ($null -eq $root) { return $null }
        # DSH composer 是 Chromium contenteditable，类名 GRgSLq_input（2026-11-01 实测）
        foreach ($cls in @('GRgSLq_input')) {
            $cond = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ClassNameProperty, $cls)
            $el = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
            if ($null -ne $el) { return $el }
        }
        # 兜底：找所有可编辑控件
        $cond2 = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Edit)
        $els = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond2)
        if ($els.Count -gt 0) { return $els[$els.Count - 1] }
    } catch {
        Write-Log ("uia composer lookup failed: " + $_.Exception.Message)
    }
    return $null
}

function Read-ComposerText($el) {
    # 2026-11-29：composer 空着时 TextPattern 会把占位提示当正文返回
    #（实测「发消息或创建任务,/调用指令,@文件或对话」），旧逻辑据此判失败并清空重试，
    # 屏幕表现为文字反复闪现消失、消息永远送不进去。占位提示一律按空处理。
    if ($null -eq $el) { return '' }
    $raw = ''
    try {
        $pattern = $null
        if ($el.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) {
            $raw = $pattern.DocumentRange.GetText(-1)
        }
    } catch { }
    if (-not $raw) {
        try {
            $vp = $null
            if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {
                $raw = $vp.Current.Value
            }
        } catch { }
    }
    if (-not $raw) { return '' }
    $flat = $raw -replace '\s', ''
    if ($flat -match '发消息或创建任务' -or $flat -match '调用指令' -or $flat -match '文件或对话') { return '' }
    return $raw
}

# 2026-11-19：若本轮为了注入才拉起的窗口，消息发完就收起，屏幕上不留点不动的死窗口。
function Hide-IfRestored([IntPtr]$hwnd) {
    if (-not $script:RestoredWindow) { return }
    try {
        [W]::PostMessage($hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        Start-Sleep -Milliseconds 400
        Write-Log 'window hidden again after reply (was restored this round)'
    } catch { }
    $script:RestoredWindow = $false
}
function Send-ToDsh([string]$text) {
    $win = Ensure-DshWindow
    if ($null -eq $win) { Write-Log 'DSH window not found (restore failed); message not injected'; return $false }
    $hwnd = $win.MainWindowHandle

    # 分层抢前台：普通调用 → 压掉抢前台的程序 → 真点标题栏 → 再压再抢
    $ok = $false
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        [W]::ForceForeground($hwnd) | Out-Null
        Start-Sleep -Milliseconds 350
        if ([W]::GetForegroundWindow() -eq $hwnd) { $ok = $true; break }
    }
    if (-not $ok) {
        # 第二层：把已知会抢前台的窗口最小化（目前只有 v2rayN，2026-11-09 master 反馈）
        try {
            $fgPid = [W]::GetForegroundPid()
            $fgProc = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
            if ($fgProc -and $fgProc.ProcessName -eq 'v2rayN') {
                [W]::Minimize([W]::GetForegroundWindow())
                Write-Log 'demoted thief: minimized v2rayN'
                Start-Sleep -Milliseconds 300
            }
        } catch { }
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            [W]::ForceForeground($hwnd) | Out-Null
            Start-Sleep -Milliseconds 350
            if ([W]::GetForegroundWindow() -eq $hwnd) { $ok = $true; break }
        }
    }
    if (-not $ok) {
        # 第三层：真点 DSH 标题栏（模拟点击能拿到前台，SetForegroundWindow 不行时靠它）
        try {
            [W]::ShowWindow($hwnd, 9) | Out-Null
            Start-Sleep -Milliseconds 250
            $r0 = New-Object W+RECT
            if ([W]::GetWindowRect($hwnd, [ref]$r0)) {
                $cx = $r0.Left + [int](($r0.Right - $r0.Left) / 2)
                [W]::ClickAt($cx, ($r0.Top + 12))
                Start-Sleep -Milliseconds 500
                if ([W]::GetForegroundWindow() -eq $hwnd) { $ok = $true; Write-Log 'foreground via titlebar click' }
            }
        } catch { }
    }
    if (-not $ok) {
        Write-Log 'could not bring DSH to foreground; message not injected (won''t paste into another app)'
        return $false
    }

    # 优先用 UIA 定位 composer 并聚焦；找不到才退回按窗口比例点击
    # 2026-11-30：DSH 刚重启/刚切会话时 UIA 树还没就绪，找一次常常落空。重试 3 次，每次等 600ms。
    $el = $null
    for ($fi = 1; $fi -le 3; $fi++) {
        $el = Get-ComposerElement $hwnd
        if ($null -ne $el) { break }
        Write-Log ("composer lookup miss (try $fi of 3), waiting for UI")
        Start-Sleep -Milliseconds 600
    }
    $lead = $text.Substring(0, [Math]::Min(12, $text.Length))

    for ($try = 1; $try -le 2; $try++) {
        if ($null -ne $el) {
            try { $el.SetFocus() } catch { }
            Start-Sleep -Milliseconds 150
            # SetFocus 对 Chromium contenteditable 常不生效，再补一次真实点击（点元素自身矩形中心）
            try {
                $r2 = $el.Current.BoundingRectangle
                if ($r2.Width -gt 0 -and $r2.Height -gt 0) {
                    [W]::ClickAt([int]($r2.X + $r2.Width / 2), [int]($r2.Y + $r2.Height / 2))
                    Start-Sleep -Milliseconds 150
                }
            } catch { }
        } else {
            $rect = New-Object W+RECT
            if ([W]::GetWindowRect($hwnd, [ref]$rect)) {
                $x = $rect.Left + [int](($rect.Right - $rect.Left) * 0.40)
                $y = $rect.Bottom - 95
                [W]::ClickAt($x, $y)
                Start-Sleep -Milliseconds 250
            }
        }

        Set-Clipboard -Value $text
        Start-Sleep -Milliseconds 200
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 400

        # 回读校验：输入框里必须能看到开头几个字，否则按失败处理（不按回车）
        $got = Read-ComposerText $el
        if ($got) { $got = $got -replace '\s', '' }
        $needle = $lead -replace '\s', ''
        if ($got -and $needle -and $got.Contains($needle)) {
            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
            Start-Sleep -Milliseconds 900
            # 2026-12-03：回车不等于提交。00:24 那批消息「贴成功、回车没生效」，
            # 日志写 injected(verified) 但 agent 根本没收到（4 条全丢）。
            # 所以提交后必须回读输入框：还留着内容就再按一次回车；两次都不行就判失败，游标不动。
            $left = Read-ComposerText $el
            if ($left) { $left = $left -replace '\s', '' }
            $submitted = -not ($left -and $left.Contains($needle))
            if (-not $submitted) {
                Start-Sleep -Milliseconds 500
                [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
                Start-Sleep -Milliseconds 1200
                $left2 = Read-ComposerText $el
                if ($left2) { $left2 = $left2 -replace '\s', '' }
                $submitted = -not ($left2 -and $left2.Contains($needle))
            }
            if ($submitted) {
                Write-Log ("injected(verified, submitted): " + $text.Substring(0, [Math]::Min(80, $text.Length)))
                return $true
            }
            Write-Log ("submit failed (text still in composer after 2x ENTER), cursor not advanced: " + $text.Substring(0, [Math]::Min(60, $text.Length)))
            return $false
        }
        if ($null -eq $el) {
            # 2026-11-30：找不到 composer 时**绝不能回车**——回车等于把内容丢进没人要的地方
            #（07:47 一回就吞掉了 master 的消息）。此时记失败，游标不动，下一轮再来。
            Write-Log ("inject aborted: composer not found (no-uia), cursor not advanced: " + $text.Substring(0, [Math]::Min(60, $text.Length)))
            try { [System.Windows.Forms.SendKeys]::SendWait('^a'); [System.Windows.Forms.SendKeys]::SendWait('{DEL}') } catch { }
            return $false
        }
        if ($null -eq $el) {
        # 2026-11-19：若是本轮为了注入才拉起的窗口，回复发完就再关掉，屏幕上不留死窗口。
        if ($script:RestoredWindow) {
            try {
                [W]::PostMessage($hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
                Start-Sleep -Milliseconds 300
                Write-Log 'window hidden again after reply (was restored this round)'
            } catch { }
            $script:RestoredWindow = $false
        }
            return $true
        }
        Write-Log ("readback mismatch (try $try): got=" + ($got.Substring(0, [Math]::Min(30, $got.Length))) + " want=" + $needle.Substring(0, [Math]::Min(30, $needle.Length)))
        # 清掉可能残留的半截内容后再试
        try { [System.Windows.Forms.SendKeys]::SendWait('^a'); [System.Windows.Forms.SendKeys]::SendWait('{DEL}') } catch { }
        Start-Sleep -Milliseconds 200
    }

    # 2026-11-30 再修：回读为空**不回车**。之前按「无法校验就交付」处理，结果在粘贴其实没落地的
    # 情况下按回车，消息就被吞了（07:47 那次）。现在一律按失败处理、游标不动，由下面的死信计数兜底
    # （同文 5 次后归档并推进游标），既不死循环，也不吞消息。
    $final = Read-ComposerText $el
    if (-not $final) {
        Write-Log ("composer readback empty after retries; not pressing Enter: " + $text.Substring(0, [Math]::Min(60, $text.Length)))
    }
    # 2026-11-29：同一段文字不无限重试（曾连刷 40+ 次、屏幕抖动）。计到 5 次落死信并放弃，
    # 返回 true 让主循环推进游标，人工再处理。
    if (-not $script:failCounts) { $script:failCounts = @{} }
    $key = ($text -replace '\s', '')
    if ($key.Length -gt 60) { $key = $key.Substring(0, 60) }
    $n = 1
    if ($script:failCounts.ContainsKey($key)) { $n = $script:failCounts[$key] + 1 }
    $script:failCounts[$key] = $n
    if ($n -ge 5) {
        try {
            Add-Content -LiteralPath (Join-Path $PSScriptRoot 'qq-watch-deadletter.log') -Encoding UTF8 -Value (
                (Get-Date -Format 'yyyy-MM-dd HH:mm:ss ') + "[drop after $n tries] " + $text)
        } catch { }
        Write-Log ("dropped to deadletter after $n tries: " + $text.Substring(0, [Math]::Min(60, $text.Length)))
        return $true
    }
    Write-Log "inject failed (try $n of 5); retry next poll (cursor not advanced)"
    return $false
}

if ($TestFocus) {
    # 自检：只抢前台，不注入任何内容
    $w = Get-DshWindow
    if ($null -eq $w) { Write-Log 'TEST: DSH 窗口没找到'; exit 2 }
    $h = $w.MainWindowHandle
    Write-Log ('TEST: 抢前台前，当前前台 pid=' + [W]::GetForegroundPid())
    $ok = $false
    for ($a = 1; $a -le 2; $a++) {
        [W]::ForceForeground($h) | Out-Null
        Start-Sleep -Milliseconds 350
        if ([W]::GetForegroundWindow() -eq $h) { $ok = $true; break }
    }
    if (-not $ok) {
        $fgPid = [W]::GetForegroundPid()
        $fgProc = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
        if ($fgProc -and $fgProc.ProcessName -eq 'v2rayN') {
            [W]::Minimize([W]::GetForegroundWindow())
            Write-Log 'TEST: 已最小化 v2rayN'
            Start-Sleep -Milliseconds 300
        }
        for ($a = 1; $a -le 2; $a++) {
            [W]::ForceForeground($h) | Out-Null
            Start-Sleep -Milliseconds 350
            if ([W]::GetForegroundWindow() -eq $h) { $ok = $true; break }
        }
    }
    if (-not $ok) {
        [W]::ShowWindow($h, 9) | Out-Null
        Start-Sleep -Milliseconds 250
        $r0 = New-Object W+RECT
        if ([W]::GetWindowRect($h, [ref]$r0)) {
            $cx = $r0.Left + [int](($r0.Right - $r0.Left) / 2)
            [W]::ClickAt($cx, ($r0.Top + 12))
            Start-Sleep -Milliseconds 500
            if ([W]::GetForegroundWindow() -eq $h) { $ok = $true; Write-Log 'TEST: 点标题栏抢到前台' }
        }
    }
    if ($ok) { Write-Log 'TEST: 抢前台成功'; exit 0 } else { Write-Log 'TEST: 抢前台失败'; exit 1 }
}

function Save-QqImage([string]$url) {
    if ([string]::IsNullOrWhiteSpace($url)) { return $null }
    try {
        $dir = Join-Path $PSScriptRoot '..\shots'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $name = 'qq-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.jpg'
        $path = Join-Path $dir $name
        Invoke-WebRequest -Uri $url -OutFile $path -UseBasicParsing -TimeoutSec 40 -Headers @{ 'User-Agent' = 'Mozilla/5.0' }
        if ((Get-Item -LiteralPath $path).Length -gt 0) { return (Resolve-Path -LiteralPath $path).Path }
        return $null
    } catch {
        Write-Log ("image download failed: " + $_.Exception.Message)
        return $null
    }
}

function Convert-Segments($message) {
    $parts = @()
    foreach ($seg in $message) {
        switch ($seg.type) {
            'text' { $parts += $seg.data.text }
            'image' {
                $saved = Save-QqImage $seg.data.url
                if ($saved) { $parts += ("[图片已保存: " + $saved + "]") } else { $parts += '[图片(下载失败)]' }
            }
            'face' { $parts += '[表情]' }
            'file' { $parts += ('[文件] ' + $seg.data.file) }
            'json' {
                $raw = $seg.data.data
                if (-not $raw) { $raw = $seg.data.json }
                $txt = ''
                if ($raw) {
                    try {
                        $j = $raw | ConvertFrom-Json
                        if ($j.prompt) { $txt += [string]$j.prompt }
                        if ($j.desc -and ([string]$j.desc -ne [string]$j.prompt)) { $txt += (' / ' + [string]$j.desc) }
                        if ($j.meta.detail.title) { $txt += (' [' + [string]$j.meta.detail.title + ']') }
                        if ($j.meta.detail.desc) { $txt += (' ' + [string]$j.meta.detail.desc) }
                    } catch { }
                }
                if (-not $txt) { $txt = '[卡片内容未解析]' }
                try { Add-Content -LiteralPath (Join-Path $PSScriptRoot 'qq-card-dump.log') -Value ((Get-Date -Format 'HH:mm:ss ') + [string]$raw) -Encoding UTF8 } catch { }
                $parts += ('[卡片] ' + $txt)
            }
            'forward' {
                try { Add-Content -LiteralPath (Join-Path $PSScriptRoot 'qq-card-dump.log') -Value ((Get-Date -Format 'HH:mm:ss ') + 'FORWARD ' + ($seg.data | ConvertTo-Json -Compress -Depth 4)) -Encoding UTF8 } catch { }
                $parts += '[合并转发：内容未解析，正文没进来]'
            }
            default { if ($seg.data.text) { $parts += $seg.data.text } }
        }
    }
    return ($parts -join '')
}

$headers = @{ Authorization = "Bearer $token" }
# 2026-11-29：单实例锁。probe-daemon 会自动拉起 watcher，手动重启会撞出两个实例，
# 两进程共用同一游标、互相清掉对方刚粘贴的内容（屏幕抖动、消息丢失）。
$mutex = New-Object System.Threading.Mutex($false, 'Global\DSH-QQWatch-1684462808')
if (-not $mutex.WaitOne(0)) {
    Write-Log 'another qq-watch already running; exit'
    exit 0
}
Write-Log "watcher started (main=$MainUin interval=$IntervalSec lastTime=$lastTime)"

while ($true) {
    try {
        $body = '{"user_id":' + $MainUin + ',"count":20}'
        $resp = Invoke-RestMethod -Uri "$base/get_friend_msg_history" -Method Post -Headers $headers `
            -ContentType 'application/json' -Body $body -TimeoutSec 10
        $messages = @($resp.data.messages)
        $incoming = @($messages | Where-Object { $_.sender.user_id -eq $MainUin -and [long]$_.time -gt $lastTime } |
            Sort-Object { [long]$_.time })
        foreach ($msg in $incoming) {
            $text = Convert-Segments $msg.message
            if ([string]::IsNullOrWhiteSpace($text)) {
                # 空消息（如纯图片已下载但无文字）跳过，但推进游标
                $lastTime = [int64]$msg.time
                continue
            }
            $payload = "【QQ $MainUin 发来】$text`n（手机消息：先立刻用 qq-send.ps1 回一句「收到」，再处理；处理完把结果发回 QQ）"
            $ok = Send-ToDsh $payload
            if (-not $ok) {
                # 注入失败：**不推进游标**，下一拍重试同一条（避免消息被吞）
                Write-Log ("inject failed, will retry: " + $text.Substring(0, [Math]::Min(40, $text.Length)))
                break
            }
            $lastTime = [int64]$msg.time
        }
        $state | Add-Member -NotePropertyName lastTime -NotePropertyValue $lastTime -Force
        $state | ConvertTo-Json -Compress | Set-Content -LiteralPath $stateFile -Encoding UTF8
    } catch {
        Write-Log ("poll error: " + $_.Exception.Message)
    }
    if ($Once) { break }
    Start-Sleep -Seconds $IntervalSec
}
