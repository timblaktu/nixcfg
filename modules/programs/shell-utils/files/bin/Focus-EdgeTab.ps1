<#
.SYNOPSIS
  Find a Microsoft Edge tab across ALL Edge windows, select it, and bring its
  window forward. Optionally open a URL first if no tab matches, or force a
  dedicated new window.

.NOTES
  Every Edge window shares ONE msedge PID, so AppActivate-by-PID / MainWindowHandle
  cannot target a specific window. This drives the exact window HWND via UI Automation
  (find TabItem by Name -> SelectionItemPattern.Select), then foregrounds it.

  Matching:
    default  title contains -Match (substring; for "edge-focus <title> [url]").
    -Exact   title IS -Match: the tab name equals it or continues with " - " (Edge
             appends " - Memory usage - N MB", " - Discarded", " - Part of tab group")
             or " (" (image tabs: "x.png (800x600)"). A substring match focused
             incremental-saver-design.md when design.md was asked for.
    -Exact with -Url: every same-named candidate is checked against the URL in
             its window's address bar (UI Automation exposes only the SHOWING tab's
             URL, so each candidate is selected in its own window - no focus change -
             and the previous selection is put back on a miss). Same-named files
             from different repos (README.md) otherwise collide.

  Focus:
    default  ShowWindow + AttachThreadInput + SetForegroundWindow; if Windows
             refuses, one Alt key tap (the standard foreground-lock unlock) and a
             retry; if still refused, flash the taskbar button.
    -Quiet   (the SendUserFile open-local hook) select/open the tab and only
             flash the taskbar button; never asks for the foreground (Windows
             granted even a plain SetForegroundWindow in tests). The owner's
             typing is never interrupted.
    Neither mode minimizes/restores a window any more: that fallback was the prime
    suspect for Edge windows that stop painting (2026-12-31, hwnd shown as one
    flat colour, title bar included, while UI Automation still listed its tabs).

  Flat windows: a window whose off-screen capture (PrintWindow) is ONE colour at
  every sampled point is skipped as a target and reported ("FLAT hwnd=..."). When
  any Edge window is flat, a URL is opened with --new-window, because a plain open
  lands in Edge's last active window, which may be the flat one.

.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File Focus-EdgeTab.ps1 \
      -Match "<title>" [-Exact] [-Url "<url>"] [-NewWindow] [-Quiet] [-List]
#>
param(
  [string]$Match,
  [string]$Url,
  [switch]$List,
  [switch]$NewWindow,
  [switch]$Exact,
  [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Drawing

Add-Type -ReferencedAssemblies System.Drawing @"
using System;
using System.Drawing;
using System.Runtime.InteropServices;
public class W32 {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint f);
  [DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO fi);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();

  // FLASHW_TRAY | FLASHW_TIMERNOFG: flash the taskbar button until the window is activated.
  public static void Flash(IntPtr h) {
    FLASHWINFO fi = new FLASHWINFO();
    fi.cbSize = (uint)Marshal.SizeOf(fi); fi.hwnd = h; fi.dwFlags = 0x2 | 0xC; fi.uCount = 0; fi.dwTimeout = 0;
    FlashWindowEx(ref fi);
  }

  // 1 = every sampled pixel of the off-screen capture is one colour (window not
  // painting), 0 = painting, -1 = cannot tell (minimized, no rect, capture failed).
  public static int IsFlat(IntPtr h) {
    if (IsIconic(h)) return -1;
    RECT r; if (!GetWindowRect(h, out r)) return -1;
    int w = r.R - r.L, ht = r.B - r.T;
    if (w < 50 || ht < 50) return -1;
    using (Bitmap bmp = new Bitmap(w, ht)) {
      using (Graphics g = Graphics.FromImage(bmp)) {
        IntPtr dc = g.GetHdc();
        bool ok = PrintWindow(h, dc, 2);  // PW_RENDERFULLCONTENT
        g.ReleaseHdc(dc);
        if (!ok) return -1;
      }
      int first = bmp.GetPixel(w / 2, 8).ToArgb();  // title bar row
      for (int i = 1; i <= 8; i++)
        for (int j = 1; j <= 8; j++)
          if (bmp.GetPixel(w * i / 9, ht * j / 9).ToArgb() != first) return 0;
      return 1;
    }
  }
}
"@

$AE  = [System.Windows.Automation.AutomationElement]
$TS  = [System.Windows.Automation.TreeScope]
$CT  = [System.Windows.Automation.ControlType]
$SIP = [System.Windows.Automation.SelectionItemPattern]
$VP  = [System.Windows.Automation.ValuePattern]

# Status lines printed from inside functions go straight to stdout, so they do
# not become part of a function's return value.
function Say([string]$s) { [Console]::Out.WriteLine($s) }

function Get-EdgeWindows {
  $root = $AE::RootElement
  $cond = New-Object System.Windows.Automation.PropertyCondition($AE::ClassNameProperty, 'Chrome_WidgetWin_1')
  $out = @()
  foreach ($w in $root.FindAll($TS::Children, $cond)) {
    $p = Get-Process -Id $w.Current.ProcessId -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -eq 'msedge') { $out += $w }
  }
  return $out
}

$tabCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::TabItem)
$editCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Edit)

if ($List) {
  $wi = 0
  foreach ($w in Get-EdgeWindows) {
    $wi++
    $flat = -1
    try { $flat = [W32]::IsFlat([IntPtr]$w.Current.NativeWindowHandle) } catch {}
    Say ("WINDOW #$wi hwnd=" + $w.Current.NativeWindowHandle + $(if ($flat -eq 1) { " FLAT (not painting)" } else { "" }))
    foreach ($t in $w.FindAll($TS::Descendants, $tabCond)) {
      Say ("   [" + $t.Current.Name + "]")
    }
  }
  exit 0
}

if (-not $Match) { Say "ERR: -Match required"; exit 3 }

# --- flat-window bookkeeping (checked once per window per run) ---
$flatCache = @{}
function Test-Flat($w) {
  $k = [string]$w.Current.NativeWindowHandle
  if (-not $flatCache.ContainsKey($k)) {
    $f = -1
    try { $f = [W32]::IsFlat([IntPtr]$w.Current.NativeWindowHandle) } catch { $f = -1 }
    $flatCache[$k] = $f
    if ($f -eq 1) { Say "FLAT hwnd=$k (window paints one flat colour; skipped as a target - close and reopen it)" }
  }
  return ($flatCache[$k] -eq 1)
}

function Test-Name([string]$name) {
  if ($Exact) {
    return ($name -ceq $Match) -or $name.StartsWith("$Match - ", [StringComparison]::Ordinal) -or $name.StartsWith("$Match (", [StringComparison]::Ordinal)
  }
  return $name -like "*$Match*"
}

# Address-bar text and a URL, reduced to a comparable form: decoded, no scheme,
# no leading/trailing slashes, forward slashes, lower case. Edge shows a file URL
# as "wsl.localhost/nixos/home/..." (scheme elided).
function Normalize-Url([string]$u) {
  if (-not $u) { return '' }
  $s = [Uri]::UnescapeDataString($u) -replace '\\', '/'
  $s = $s -replace '^[a-zA-Z]+:', ''
  $s = $s.TrimStart('/').TrimEnd('/')
  return $s.ToLowerInvariant()
}

function Get-AddressBar($w) {
  foreach ($e in $w.FindAll($TS::Descendants, $editCond)) {
    if ($e.Current.Name -eq 'Address and search bar') {
      try { return $e.GetCurrentPattern($VP::Pattern).Current.Value } catch { return $null }
    }
  }
  return $null
}

function Get-SelectedTab($w) {
  foreach ($t in $w.FindAll($TS::Descendants, $tabCond)) {
    try { if ($t.GetCurrentPattern($SIP::Pattern).Current.IsSelected) { return $t } } catch {}
  }
  return $null
}

$script:urlNote = ''
function Find-Tab {
  $want = Normalize-Url $Url
  foreach ($w in Get-EdgeWindows) {
    $cands = @($w.FindAll($TS::Descendants, $tabCond) | Where-Object { Test-Name $_.Current.Name })
    if ($cands.Count -eq 0) { continue }
    if (Test-Flat $w) { continue }
    if (-not ($Exact -and $Url)) { return [pscustomobject]@{ Tab = $cands[0]; Win = $w } }
    # Verify each same-named candidate against the window's address bar.
    $prev = Get-SelectedTab $w
    foreach ($t in $cands) {
      try { $t.GetCurrentPattern($SIP::Pattern).Select() } catch { continue }
      $bar = $null
      for ($i = 0; $i -lt 5; $i++) {
        $bar = Get-AddressBar $w
        if ($null -ne $bar -and (Normalize-Url $bar) -eq $want) { break }
        Start-Sleep -Milliseconds 100
      }
      if ($null -eq $bar) { $script:urlNote = ' url=unverified'; return [pscustomobject]@{ Tab = $t; Win = $w } }
      if ((Normalize-Url $bar) -eq $want) { $script:urlNote = ' url=verified'; return [pscustomobject]@{ Tab = $t; Win = $w } }
    }
    # No candidate here had the URL: put the window's selection back.
    if ($prev) { try { $prev.GetCurrentPattern($SIP::Pattern).Select() } catch {} }
  }
  return $null
}

function Test-AnyFlat {
  $any = $false
  foreach ($w in Get-EdgeWindows) { if (Test-Flat $w) { $any = $true } }
  return $any
}

function Open-Url([bool]$forceNew) {
  if ($forceNew) { Start-Process 'msedge' -ArgumentList '--new-window', $Url | Out-Null }
  else { Start-Process 'msedge' -ArgumentList $Url | Out-Null }
}

$hit = $null
if ($NewWindow) {
  # Always open a fresh standalone window (do not reuse an existing tab).
  if (-not $Url) { Say "ERR: -NewWindow needs -Url"; exit 3 }
  Say "opening dedicated window..."
  Open-Url $true
  for ($i=0; $i -lt 15 -and -not $hit; $i++) { Start-Sleep -Milliseconds 800; $hit = Find-Tab }
}
else {
  $hit = Find-Tab
  if (-not $hit -and $Url) {
    $forceNew = Test-AnyFlat
    Say ("no tab matched; opening url" + $(if ($forceNew) { " in a new window (a flat window exists)" } else { "" }) + "...")
    Open-Url $forceNew
    for ($i=0; $i -lt 15 -and -not $hit; $i++) { Start-Sleep -Milliseconds 800; $hit = Find-Tab }
  }
}

if (-not $hit) { Say "NOTFOUND: $Match"; exit 2 }

# 1) Select the tab within its window (no focus change).
try { $hit.Tab.GetCurrentPattern($SIP::Pattern).Select() } catch { Say ("select warn: " + $_.Exception.Message) }

# 2) Bring the owning window forward, per mode. Never minimize/restore.
$h = [IntPtr]$hit.Win.Current.NativeWindowHandle
$how = ''
if ($h -ne [IntPtr]::Zero) {
  if ($Quiet) {
    # Never ask for the foreground: Windows granted even a plain
    # SetForegroundWindow in live tests, which still interrupted the owner.
    if ([W32]::GetForegroundWindow() -ne $h) { [W32]::Flash($h); $how = ' quiet=flashed' } else { $how = ' quiet=already-front' }
  }
  else {
    if ([W32]::IsIconic($h)) { [W32]::ShowWindow($h, 9) | Out-Null }  # SW_RESTORE (un-minimize)
    else { [W32]::ShowWindow($h, 5) | Out-Null }                      # SW_SHOW
    $fg = [W32]::GetForegroundWindow()
    $fgThread = [W32]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    $me = [W32]::GetCurrentThreadId()
    [W32]::AttachThreadInput($me, $fgThread, $true) | Out-Null
    [W32]::BringWindowToTop($h) | Out-Null
    [W32]::SetForegroundWindow($h) | Out-Null
    [W32]::AttachThreadInput($me, $fgThread, $false) | Out-Null
    if ([W32]::GetForegroundWindow() -ne $h) {
      # Foreground lock: a synthetic Alt tap counts as user input and unlocks it.
      [W32]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)   # VK_MENU down
      [W32]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)   # VK_MENU up
      [W32]::SetForegroundWindow($h) | Out-Null
    }
    if ([W32]::GetForegroundWindow() -ne $h) { [W32]::Flash($h); $how = ' flashed' }
  }
}

$nowFg = [W32]::GetForegroundWindow()
Say ("FOCUSED tab=[" + $hit.Tab.Current.Name + "] hwnd=" + $hit.Win.Current.NativeWindowHandle + " fgMatch=" + ($nowFg -eq $h) + $how + $script:urlNote)
exit 0
