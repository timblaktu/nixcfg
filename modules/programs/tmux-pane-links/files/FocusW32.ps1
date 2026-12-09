# Dot-sourced by Open-TmuxPane.ps1 and Focus-Dashboard.ps1.
# Defines [FocusW32] and Invoke-Foreground. The C# is compiled ONCE to a cached DLL
# (saves ~0.4 s per call); bump $ver when the C# changes.
$ver = 1
$dll = Join-Path $env:LOCALAPPDATA "tmuxpane\FocusW32.v$ver.dll"
if (-not ('FocusW32' -as [type])) {
  if (-not (Test-Path $dll)) {
    New-Item -ItemType Directory -Force -Path (Split-Path $dll) | Out-Null
    Add-Type -OutputAssembly $dll -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class FocusW32 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
}
"@
  }
  Add-Type -Path $dll
}

# edge-focus's technique: restore/show, AttachThreadInput to the foreground thread,
# BringWindowToTop + SetForegroundWindow, minimize/restore fallback. Returns $true if it took.
function Invoke-Foreground([IntPtr]$h) {
  if ([FocusW32]::GetForegroundWindow() -eq $h -and -not [FocusW32]::IsIconic($h)) { return $true }
  if ([FocusW32]::IsIconic($h)) { [FocusW32]::ShowWindow($h, 9) | Out-Null } else { [FocusW32]::ShowWindow($h, 5) | Out-Null }
  $fgT = [FocusW32]::GetWindowThreadProcessId([FocusW32]::GetForegroundWindow(), [IntPtr]::Zero)
  $me = [FocusW32]::GetCurrentThreadId()
  [FocusW32]::AttachThreadInput($me, $fgT, $true) | Out-Null
  [FocusW32]::BringWindowToTop($h) | Out-Null
  [FocusW32]::SetForegroundWindow($h) | Out-Null
  [FocusW32]::AttachThreadInput($me, $fgT, $false) | Out-Null
  if ([FocusW32]::GetForegroundWindow() -ne $h) { [FocusW32]::ShowWindow($h, 6) | Out-Null; [FocusW32]::ShowWindow($h, 9) | Out-Null }
  return ([FocusW32]::GetForegroundWindow() -eq $h)
}
