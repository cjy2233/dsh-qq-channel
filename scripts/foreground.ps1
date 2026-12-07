# foreground.ps1 —— 「谁才是用户真正的前台」一次性报告，供 desktop_state 工具调用。
#
# 为什么要这么判：GetForegroundWindow 会返回隐藏窗口（联想 CMsgWnd 这类 0 可见面积的服务窗），
# 直接拿它当"被抢前台"会误判。真前台要同时满足：可见、非最小化、未被 DWM 隐藏(cloaked)、面积>0。
param(
    [string]$ProcessName = 'DeepSeek Harness',
    [string]$ExpectTitle = ''
)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class FG {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int value, int size);
    public struct RECT { public int Left, Top, Right, Bottom; }
    public static bool Cloaked(IntPtr h) { int v; return DwmGetWindowAttribute(h, 14, out v, sizeof(int)) == 0 && v != 0; }
    public static string Title(IntPtr h) { var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512); return sb.ToString(); }
    public static string Class(IntPtr h) { var sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
    public static bool Rect(IntPtr h, out RECT r) { return GetWindowRect(h, out r); }
}
'@

function Describe([IntPtr]$h) {
    if ($h -eq [IntPtr]::Zero) { return $null }
    $pid32 = 0
    [void][FG]::GetWindowThreadProcessId($h, [ref]$pid32)
    $proc = Get-Process -Id $pid32 -ErrorAction SilentlyContinue
    $r = New-Object FG+RECT
    $hasRect = [FG]::Rect($h, [ref]$r)
    $w = if ($hasRect) { [int](($r.Right - $r.Left)) } else { 0 }
    $hgt = if ($hasRect) { [int](($r.Bottom - $r.Top)) } else { 0 }
    [ordered]@{
        handle     = $h.ToInt64()
        title      = [FG]::Title($h)
        class      = [FG]::Class($h)
        pid        = [int]$pid32
        process    = if ($proc) { $proc.ProcessName } else { $null }
        visible    = [bool][FG]::IsWindowVisible($h)
        minimized  = [bool][FG]::IsIconic($h)
        cloaked    = [bool][FG]::Cloaked($h)
        width      = $w
        height     = $hgt
        area       = $w * $hgt
    }
}

$fgHandle = [FG]::GetForegroundWindow()
$fg = Describe $fgHandle

$real = $false
if ($null -ne $fg) {
    $real = $fg.visible -and (-not $fg.minimized) -and (-not $fg.cloaked) -and ($fg.area -gt 0)
}

$fake = @()
[void][FG]::EnumWindows({
    param($h, $l)
    $d = Describe $h
    if ($null -ne $d -and $d.handle -eq $fgHandle.ToInt64() -and -not $real) { $script:fake += $d }
    return $true
}, [IntPtr]::Zero)

$dshWindows = @()
$dshPids = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
if ($dshPids.Count -gt 0) {
    [void][FG]::EnumWindows({
        param($h, $l)
        $d = Describe $h
        if ($null -ne $d -and ($dshPids -contains $d.pid) -and $d.visible -and $d.width -gt 400) { $script:dshWindows += $d }
        return $true
    }, [IntPtr]::Zero)
}

$verdict = 'safe'
$hint = ''
if (-not $real) {
    $verdict = 'no-real-foreground'
    $hint = '前台指向隐藏/无面积窗口，不要据此判断有没有被抢；先截图确认真正在屏幕上的窗口。'
}
elseif ($dshWindows.Count -eq 0) {
    $verdict = 'dsh-hidden'
    $hint = 'DSH 窗口不可见（收进托盘或关闭），QQ 消息注入现在会失败；先 dsh_window_show。'
}
elseif ($ExpectTitle -ne '') {
    $fgTitle = [string]$fg.title
    if ($fgTitle.IndexOf($ExpectTitle, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $verdict = 'foreground-stolen'
        $hint = "前台是「$fgTitle」，不是期望的「$ExpectTitle」；点击前先切回目标窗口或重新截图。"
    }
}

[ordered]@{
    verdict         = $verdict
    hint            = $hint
    foreground      = $fg
    realForeground  = $real
    hiddenForeground= $fake
    dshWindows      = $dshWindows
    dshVisible      = ($dshWindows.Count -gt 0)
    checkedAt       = (Get-Date).ToString('o')
} | ConvertTo-Json -Depth 6
