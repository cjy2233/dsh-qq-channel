# show-dsh.ps1 —— 把 DSH 窗口从托盘/后台恢复到前台；没有窗口就（用 explorer 转交）启动一次。
param(
    [string]$ProcessName = 'DeepSeek Harness',
    [string]$Exe = "$env:LOCALAPPDATA\Programs\DeepSeek Harness\DeepSeek Harness.exe"
)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class SW {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
}
'@

$pids = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
$found = @()
if ($pids.Count -gt 0) {
    [void][SW]::EnumWindows({
        param($h, $l)
        $p = 0
        [void][SW]::GetWindowThreadProcessId($h, [ref]$p)
        if ($pids -contains [int]$p) {
            $c = New-Object System.Text.StringBuilder 256
            [void][SW]::GetClassNameW($h, $c, 256)
            if ($c.ToString() -eq 'Chrome_WidgetWin_1') { $script:found += $h }
        }
        return $true
    }, [IntPtr]::Zero)
}

if ($found.Count -eq 0) {
    if (Test-Path $Exe) {
        # 经 explorer 转交启动，避免继承本进程的 ELECTRON_RUN_AS_NODE
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $Exe + '"')
        'launched'
    }
    else {
        'no-window-and-no-exe'
    }
    return
}

foreach ($h in $found) {
    [void][SW]::ShowWindow($h, 9)   # SW_RESTORE
    [void][SW]::BringWindowToTop($h)
    [void][SW]::SetForegroundWindow($h)
}
'restored ' + $found.Count
