<#
.SYNOPSIS
  Focus the Edge tab whose title matches -Match and jump it to #<Anchor> (adds ?r=<now> so a
  tab opened before the last re-render reloads). Opens -Url#Anchor if no tab matches.
  Same tab-find + foreground technique as edge-focus (Focus-EdgeTab.ps1), with a fast path. Generic: any page + any #anchor.
.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File Jump-EdgeTab.ps1 -Match "My Dashboard" -Anchor "row-project-a" -Url "file://///wsl.localhost/nixos/.../dashboard.html"
#>
param([string]$Match, [string]$Anchor, [string]$Url)

$ErrorActionPreference = 'Stop'
if ($Anchor -and $Anchor -notmatch '^[A-Za-z0-9_-]{1,128}$') { Write-Output "ERR bad anchor"; exit 3 }
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
. (Join-Path $PSScriptRoot 'FocusW32.ps1')
$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$CT = [System.Windows.Automation.ControlType]

function Get-EdgeWindows {
  $cond = New-Object System.Windows.Automation.PropertyCondition($AE::ClassNameProperty, 'Chrome_WidgetWin_1')
  foreach ($w in $AE::RootElement.FindAll($TS::Children, $cond)) {
    $p = Get-Process -Id $w.Current.ProcessId -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -eq 'msedge') { $w }
  }
}
$tabCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::TabItem)
function Find-Tab([string]$m) {
  $wins = @(Get-EdgeWindows)
  # Fast path: a window's title is its ACTIVE tab's title, so no tab scan is needed (~1.6 s saved).
  foreach ($w in $wins) { if ($w.Current.Name -like "*$m*") { return [pscustomobject]@{ Tab = $null; Win = $w } } }
  foreach ($w in $wins) {
    foreach ($t in $w.FindAll($TS::Descendants, $tabCond)) {
      if ($t.Current.Name -like "*$m*") { return [pscustomobject]@{ Tab = $t; Win = $w } }
    }
  }
  return $null
}

$hit = Find-Tab $Match
if (-not $hit) {
  if (-not $Url) { Write-Output "NOTFOUND: $Match"; exit 2 }
  $target = $Url; if ($Anchor) { $target = "$Url#$Anchor" }
  Start-Process 'msedge' -ArgumentList $target | Out-Null
  for ($i = 0; $i -lt 15 -and -not $hit; $i++) { Start-Sleep -Milliseconds 800; $hit = Find-Tab $Match }
  if (-not $hit) { Write-Output "NOTFOUND after open: $Match"; exit 2 }
  $Anchor = $null   # the fresh tab already carries the anchor
}

if ($hit.Tab) { try { $hit.Tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() } catch {} }
$fgOk = Invoke-Foreground ([IntPtr]$hit.Win.Current.NativeWindowHandle)

if ($Anchor) {
  # The omnibox is the first Edit control in the window (FindFirst, not a full tree walk).
  $editCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Edit)
  $bar = $hit.Win.FindFirst($TS::Descendants, $editCond)
  if (-not $bar -or $bar.Current.Name -notlike '*ddress*') { Write-Output "WARN no address bar; focused only"; exit 4 }
  $vp = $bar.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
  $cur = $vp.Current.Value
  # Edge hides the file:// scheme in the omnibox: rebuild it from the displayed form.
  if ($cur -match '^wsl\.localhost/') { $cur = 'file://///' + $cur }
  elseif ($cur -match '^[A-Za-z]:/') { $cur = 'file:///' + $cur }
  elseif ($cur -notmatch '^(file|https?):') { if ($Url) { $cur = $Url } else { Write-Output "WARN address bar shows [$cur]"; exit 4 } }
  $new = ($cur -replace '[?#].*$', '') + '?r=' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + "#$Anchor"
  $bar.SetFocus()
  $vp.SetValue($new)
  Add-Type -AssemblyName System.Windows.Forms
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Write-Output "JUMP $new fgMatch=$fgOk"
} else {
  Write-Output "FOCUSED fgMatch=$fgOk"
}
exit 0
