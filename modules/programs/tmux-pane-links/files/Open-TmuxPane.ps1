<#
.SYNOPSIS
  Handler for tmuxpane: URLs (tmuxpane:<handle>, or legacy tmuxpane:<session>/w<window-id>/p<pane-id>).
  Validates the URL, asks WSL to switch the tmux client to that pane, then
  brings the Windows Terminal window to the foreground.
  Logs every call to %LOCALAPPDATA%\tmuxpane\log\tmuxpane.log.
.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File Open-TmuxPane.ps1 "tmuxpane:my-worktree"
#>
param([string]$Uri)

$ErrorActionPreference = 'Stop'
# config.ps1 is written by `tmux-pane-links-register` (home-manager activation):
#   $Distro = '<WSL distro>'   $GoScript = '<stable WSL path of tmuxpane-go>'
$Distro = $null; $GoScript = $null
$cfg = Join-Path $PSScriptRoot 'config.ps1'
if (Test-Path $cfg) { . $cfg }

$logDir = Join-Path $env:LOCALAPPDATA 'tmuxpane\log'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir 'tmuxpane.log'
function Log([string]$m) { Add-Content -Path $log -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $m) }
if (-not $Distro -or -not $GoScript) { Log "ERROR missing/incomplete $cfg (run tmux-pane-links-register in WSL)"; exit 7 }
trap { Log ("ERROR " + $_.Exception.Message + " @ line " + $_.InvocationInfo.ScriptLineNumber); exit 9 }

# 1) Strict validation. Anything else is rejected before WSL is touched.
#    Name form (preferred): tmuxpane:<handle>, resolved to a pane at click time.
#    Id form (legacy):      tmuxpane:<session>/w<window-id>/p<pane-id>.
if ($Uri -cmatch '^tmuxpane:([A-Za-z0-9._-]{1,64})/?$' -and $Matches[1] -ne '.' -and $Matches[1] -ne '..') {
  $goArgs = @($Matches[1])
} elseif ($Uri -cmatch '^tmuxpane:([A-Za-z0-9_-]{1,64})/w([0-9]{1,6})/p([0-9]{1,6})/?$') {
  $goArgs = @($Matches[1], $Matches[2], $Matches[3])
} else {
  Log "REJECT uri=[$Uri]"
  exit 2
}

# 2) Switch the tmux client (separate arguments, no shell).
$ErrorActionPreference = 'Continue'   # stderr from a native command must not be fatal
$out = & (Join-Path $env:SystemRoot 'System32\wsl.exe') -d $Distro --exec $GoScript @goArgs 2>&1
$rc = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
Log ("uri=[$Uri] rc=$rc out=[" + ((@($out) | ForEach-Object { $_.ToString() }) -join ' ') + "]")
if ($rc -ne 0) { exit $rc }

# 3) Foreground the Windows Terminal window (shared helper FocusW32.ps1, cached DLL).
. (Join-Path $PSScriptRoot 'FocusW32.ps1')
$wt = Get-Process -Name WindowsTerminal -ErrorAction SilentlyContinue |
      Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
if (-not $wt) { Log 'WARN no WindowsTerminal window'; exit 6 }
$ok = Invoke-Foreground $wt.MainWindowHandle
Log "focus wt hwnd=$($wt.MainWindowHandle) fgMatch=$ok"
exit 0
