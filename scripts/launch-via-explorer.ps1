# launch-via-explorer.ps1 -- 用 Explorer（ShellExecute）启动 DSH 本体，让隐藏窗口重新显示。
# 2026-11-19 实测：Start-Process exe（CreateProcess）不会显示窗口；
#                  Start-Process explorer.exe "…\DeepSeek Harness.exe"（走 shell，带用户发起语义）能显示，
#                  且不需要鼠标点击，进程数不变。
param([int]$WaitSeconds = 20)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'
$exe = 'C:\Users\Lenovo\AppData\Local\Programs\DeepSeek Harness\DeepSeek Harness.exe'
if (-not (Test-Path $exe)) { "exe not found: $exe"; exit 3 }

Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class LV {
  public delegate bool CB(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(CB cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
}
"@

function Get-VisibleDshWindow {
    $pids = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if ($pids.Count -eq 0) { return [IntPtr]::Zero }
    $script:found = @()
    $cb = [LV+CB]{
        param($h, $l)
        $p = 0
        [void][LV]::GetWindowThreadProcessId($h, [ref]$p)
        if ($pids -contains [int]$p) {
            $cls = New-Object System.Text.StringBuilder 256
            [void][LV]::GetClassNameW($h, $cls, 256)
            if ($cls.ToString() -eq 'Chrome_WidgetWin_1' -and [LV]::IsWindowVisible($h)) {
                $script:found += $h
            }
        }
        return $true
    }
    [void][LV]::EnumWindows($cb, [IntPtr]::Zero)
    if ($script:found.Count -gt 0) { return $script:found[0] }
    return [IntPtr]::Zero
}

$before = Get-VisibleDshWindow
"visible window before: $before"
Start-Process explorer.exe -ArgumentList ('"' + $exe + '"')
$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $h = Get-VisibleDshWindow
    if ($h -ne [IntPtr]::Zero) {
        "window visible hwnd=$h (revived via explorer shell launch)"
        exit 0
    }
}
"window did not become visible within $WaitSeconds s"
exit 2
