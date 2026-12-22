<#
.SYNOPSIS
  Diagnose, report and (with -Fix) repair Microsoft Edge windows that are "open" but
  cannot be seen: the window is visible and NOT minimized, yet it sits at the
  minimized parking spot (-32000,-32000) or on no monitor at all.

.DESCRIPTION
  Observed state (2026-12-22, Edge 159, Windows 11, laptop undocked from external
  monitors during sleep): rect (-32000,-32000) 199x34, WS_MAXIMIZE set, WS_MINIMIZE
  clear, placement showCmd=3 flags=WPF_RESTORETOMAXIMIZED, MonitorFromWindow=NULL.
  Alt-Tab, Win+Up and SetForegroundWindow only activate it; nothing moves it back,
  because Windows believes it is already maximized. UI Automation then sees 0 tabs
  in it (no tab strip at 199x34), so edge-focus opened duplicate tabs every call.

  Repair: SetWindowPlacement(showCmd=SW_SHOWNORMAL) with the restore rect clamped
  into the primary monitor's work area forces Windows to really lay the window out
  again, then SW_MAXIMIZE when it was maximized before. No tabs are touched.

  Full write-up (symptom, evidence, suspected trigger): docs/wsl-edge-window-tools.md

.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File Repair-EdgeWindow.ps1 [-Fix] [-Quiet]
  Exit codes: 0 = all Edge windows healthy (or repaired), 1 = stuck window(s) found
  and not fixed (no -Fix), 2 = repair attempted but a window is still stuck.
#>
param(
  [switch]$Fix,
  [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class EW {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)] public struct WINDOWPLACEMENT {
    public int length; public int flags; public int showCmd;
    public POINT minPos; public POINT maxPos; public RECT normal; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)] public struct MONITORINFO {
    public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
  [DllImport("user32.dll")] public static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromPoint(POINT p, uint f);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromRect(ref RECT r, uint f);
  [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO i);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out int v, int n);
}
"@

function Say([string]$s) { if (-not $Quiet) { Write-Output $s } }

function Get-EdgeTopWindows {
  $edgePids = @(Get-Process msedge -ErrorAction SilentlyContinue | ForEach-Object { [uint32]$_.Id })
  $found = New-Object System.Collections.Generic.List[IntPtr]
  if ($edgePids.Count -eq 0) { return $found }
  $cb = [EW+EnumProc]{
    param($h, $l)
    $cls = New-Object System.Text.StringBuilder 64
    [EW]::GetClassName($h, $cls, 64) | Out-Null
    if ($cls.ToString() -eq 'Chrome_WidgetWin_1' -and [EW]::IsWindowVisible($h) -and
        [EW]::GetWindow($h, 4) -eq [IntPtr]::Zero) {          # GW_OWNER: skip popups/menus
      $wpid = [uint32]0
      [EW]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
      $title = New-Object System.Text.StringBuilder 512
      [EW]::GetWindowText($h, $title, 512) | Out-Null
      if ($edgePids -contains $wpid -and $title.Length -gt 0) { $found.Add($h) }
    }
    return $true
  }
  [EW]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
  return $found
}

function Get-State([IntPtr]$h) {
  $r = New-Object EW+RECT
  [EW]::GetWindowRect($h, [ref]$r) | Out-Null
  $p = New-Object EW+WINDOWPLACEMENT
  $p.length = [Runtime.InteropServices.Marshal]::SizeOf($p)
  [EW]::GetWindowPlacement($h, [ref]$p) | Out-Null
  $cloak = 0
  [EW]::DwmGetWindowAttribute($h, 14, [ref]$cloak, 4) | Out-Null   # DWMWA_CLOAKED
  $title = New-Object System.Text.StringBuilder 512
  [EW]::GetWindowText($h, $title, 512) | Out-Null
  $iconic = [EW]::IsIconic($h)
  $onMonitor = [EW]::MonitorFromWindow($h, 0) -ne [IntPtr]::Zero  # MONITOR_DEFAULTTONULL
  # -32000 in physical pixels; a DPI-unaware caller (powershell.exe) sees it scaled,
  # e.g. -25600 at 125%, so match anything far beyond any real desktop.
  $parked = ($r.L -le -20000 -and $r.T -le -20000)
  $reason = $null
  if (-not $iconic -and $cloak -eq 0) {
    if ($parked) { $reason = 'parked at the minimized spot but not minimized' }
    elseif (-not $onMonitor) { $reason = 'on no monitor (off-screen)' }
  }
  [pscustomobject]@{
    Hwnd = $h; Title = $title.ToString(); Rect = $r; Placement = $p
    Iconic = $iconic; Zoomed = [EW]::IsZoomed($h); Cloaked = $cloak
    OnMonitor = $onMonitor; Stuck = [bool]$reason; Reason = $reason
  }
}

function Format-State($s) {
  $r = $s.Rect; $n = $s.Placement.normal
  "hwnd=$($s.Hwnd) rect=($($r.L),$($r.T)) $($r.R - $r.L)x$($r.B - $r.T) " +
  "iconic=$($s.Iconic) zoomed=$($s.Zoomed) cloaked=$($s.Cloaked) onMonitor=$($s.OnMonitor) " +
  "show=$($s.Placement.showCmd) flags=0x$('{0:X}' -f $s.Placement.flags) " +
  "restore=($($n.L),$($n.T))-($($n.R),$($n.B)) title=[$($s.Title)]"
}

function Repair-Window($s) {
  # Primary monitor work area (the monitor holding point 0,0).
  $pt = New-Object EW+POINT
  $mon = [EW]::MonitorFromPoint($pt, 1)                              # MONITOR_DEFAULTTOPRIMARY
  $mi = New-Object EW+MONITORINFO
  $mi.cbSize = [Runtime.InteropServices.Marshal]::SizeOf($mi)
  [EW]::GetMonitorInfo($mon, [ref]$mi) | Out-Null
  $w = $mi.rcWork
  $p = $s.Placement
  $n = $p.normal
  $width  = [Math]::Min([Math]::Max($n.R - $n.L, 800), $w.R - $w.L)
  $height = [Math]::Min([Math]::Max($n.B - $n.T, 600), $w.B - $w.T)
  # Keep the restore rect when it is on a monitor; otherwise move it onto the primary.
  if ([EW]::MonitorFromRect([ref]$n, 0) -eq [IntPtr]::Zero) {
    $n.L = $w.L + 40; $n.T = $w.T + 40
  }
  $n.L = [Math]::Max($w.L, [Math]::Min($n.L, $w.R - $width))
  $n.T = [Math]::Max($w.T, [Math]::Min($n.T, $w.B - $height))
  $n.R = $n.L + $width; $n.B = $n.T + $height
  $wasMax = $s.Zoomed -or $p.showCmd -eq 3 -or ($p.flags -band 2)
  $p.normal = $n
  $p.flags = 0
  $p.showCmd = 1                                                     # SW_SHOWNORMAL
  [EW]::SetWindowPlacement($s.Hwnd, [ref]$p) | Out-Null
  if ($wasMax) { [EW]::ShowWindow($s.Hwnd, 3) | Out-Null }           # SW_MAXIMIZE
}

$wins = Get-EdgeTopWindows
if ($wins.Count -eq 0) { Say 'no Edge windows'; exit 0 }

$stuck = @()
foreach ($h in $wins) {
  $s = Get-State $h
  $tag = if ($s.Stuck) { "STUCK ($($s.Reason))" } else { 'OK' }
  Say ("$tag " + (Format-State $s))
  if ($s.Stuck) { $stuck += $s }
}

if ($stuck.Count -eq 0) { exit 0 }
if (-not $Fix) { Say "$($stuck.Count) stuck Edge window(s); rerun with -Fix to repair"; exit 1 }

$still = 0
foreach ($s in $stuck) {
  Repair-Window $s
  Start-Sleep -Milliseconds 300
  $after = Get-State $s.Hwnd
  if ($after.Stuck) { $still++; Say ("STILL-STUCK " + (Format-State $after)) }
  else { Write-Output ("REPAIRED " + (Format-State $after)) }
}
if ($still -gt 0) { exit 2 }
exit 0
