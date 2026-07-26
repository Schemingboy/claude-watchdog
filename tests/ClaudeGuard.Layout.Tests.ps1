Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 测试脚本移入 tests/ 后，被测的 ClaudeGuard.ps1 仍在仓库根，上跳一级定位。
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$GuardPath = Join-Path $Root 'ClaudeGuard.ps1'
$Artifacts = Join-Path $env:TEMP 'claude-guard-layout-tests'
$expectedDpi = [int](Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop\WindowMetrics').AppliedDPI

if (Test-Path -LiteralPath $Artifacts) {
  Remove-Item -LiteralPath $Artifacts -Recurse -Force
}
[void](New-Item -ItemType Directory -Path $Artifacts)

function Invoke-RenderCheck {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][int]$Width,
    [Parameter(Mandatory)][int]$Height
  )

  $imagePath = Join-Path $Artifacts "$Name.png"
  $reportPath = Join-Path $Artifacts "$Name.json"
  $arguments = @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-File', $GuardPath,
    '-RenderPath', $imagePath,
    '-LayoutReportPath', $reportPath,
    '-RenderWidth', $Width,
    '-RenderHeight', $Height
  )

  $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -PassThru -WindowStyle Hidden
  if (-not $process.WaitForExit(8000)) {
    $process.Kill()
    throw "$Name render command did not finish."
  }
  if ($process.ExitCode -ne 0) {
    throw "$Name render command failed with exit code $($process.ExitCode)."
  }
  if (-not (Test-Path -LiteralPath $imagePath)) {
    throw "$Name screenshot was not created."
  }
  if (-not (Test-Path -LiteralPath $reportPath)) {
    throw "$Name layout report was not created."
  }

  $report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
  if ([string]$report.sessionHeader -ne 'Claude 名称') {
    throw "$Name expected the session header to be 'Claude 名称', got '$($report.sessionHeader)'."
  }
  if ([string]::IsNullOrWhiteSpace([string]$report.actionFeedback)) {
    throw "$Name action feedback label is empty."
  }
  if ([int]$report.dpi -ne $expectedDpi) {
    throw "$Name rendered at $($report.dpi) DPI, but Windows is using $expectedDpi DPI."
  }
  if (@($report.problems).Count -gt 0) {
    throw "$Name has clipped or overlapping controls: $($report.problems -join '; ')"
  }
  if ($report.visibleButtons -ne 8) {
    throw "$Name expected 8 visible action buttons, got $($report.visibleButtons)."
  }
  if ($report.visibleColumns -ne 7) {
    throw "$Name expected 7 visible table columns, got $($report.visibleColumns)."
  }
  if (-not [bool]$report.skipPermissionsVisible) {
    throw "$Name skip-permissions checkbox is not visible."
  }
  if (-not [bool]$report.skipPermissionsChecked) {
    throw "$Name skip-permissions checkbox should default to checked."
  }

  [pscustomobject]@{
    Name = $Name
    Image = $imagePath
    Report = $reportPath
  }
}

$results = @(
  Invoke-RenderCheck -Name 'default-1180x680' -Width 1180 -Height 680
  Invoke-RenderCheck -Name 'minimum-1040x520' -Width 1040 -Height 520
)

$guardSource = Get-Content -Raw -LiteralPath $GuardPath
if ($guardSource -notmatch 'function Invoke-UiAction') {
  throw 'Action buttons do not share a visible progress/result feedback helper.'
}
if ($guardSource -notmatch '\[System\.Windows\.Forms\.Application\]::DoEvents\(\)') {
  throw 'Action feedback is not painted before the synchronous command runs.'
}
if ($guardSource -notmatch [regex]::Escape("if (`$_ -match '^-[A-Za-z]') { `$_ }")) {
  throw 'Invoke-WatchdogCommand must pass parameter names unquoted, otherwise every button silently fails to bind.'
}
if ($guardSource -notmatch [regex]::Escape('$process.ExitCode -ne 0')) {
  throw 'Invoke-WatchdogCommand must check the child exit code and surface failures.'
}

$results | Format-Table -AutoSize
Write-Host 'PASS: Claude Guard responsive layout renders without clipping.'
