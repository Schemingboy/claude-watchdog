param(
  [string]$RenderPath,
  [string]$LayoutReportPath,
  [int]$RenderWidth = 1180,
  [int]$RenderHeight = 680
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;

public static class ClaudeGuardDpiAwareness
{
    [DllImport("shcore.dll")]
    public static extern int SetProcessDpiAwareness(int awareness);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(System.IntPtr windowHandle);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(System.IntPtr windowHandle, int command);
}
'@

try {
  [void][ClaudeGuardDpiAwareness]::SetProcessDpiAwareness(2)
} catch {
  [void][ClaudeGuardDpiAwareness]::SetProcessDPIAware()
}
[System.Windows.Forms.Application]::EnableVisualStyles()

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Watchdog = Join-Path $Root 'ClaudeWatchdog.ps1'
$StatePath = Join-Path $Root 'watchdog-state.json'
$LogPath = Join-Path $Root 'watchdog.log'

function Invoke-WatchdogCommand {
  param(
    [string[]]$Arguments,
    [int]$TimeoutSeconds = 60
  )
  # 参数名（-LaunchManaged 等）不能加引号：加引号后 PowerShell 视为位置参数值，绑定失败且静默。
  $argText = ($Arguments | ForEach-Object {
    if ($_ -match '^-[A-Za-z]') { $_ } else { "'" + $_.Replace("'", "''") + "'" }
  }) -join ' '
  $command = "& '" + $Watchdog.Replace("'", "''") + "' " + $argText
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
  # 不能用 -Wait：-Wait 会调 Win32 WaitForSingleObject 把 UI 线程硬挂起，
  # 消息泵停摆整个 GUI 卡死。Watchdog 冷启动 + Start-ManagedClaude 常需 2-6 秒，
  # 期间用户看到窗口毫无响应。改用 -PassThru + DoEvents 轮询：保留同步语义
  # 拿到 exit code，但等的过程里持续 pump Win32 消息，UI 一直可响应。
  $process = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded -WindowStyle Hidden -PassThru
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while (-not $process.HasExited) {
    [System.Windows.Forms.Application]::DoEvents()
    if ((Get-Date) -gt $deadline) {
      try { $process.Kill() } catch { }
      throw "后台命令等待超时（$TimeoutSeconds 秒未返回），已终止子进程，详见 watchdog.log。"
    }
    Start-Sleep -Milliseconds 30
  }
  if ($process.ExitCode -ne 0) { throw "后台命令执行失败（退出码 $($process.ExitCode)），详见 watchdog.log。" }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Claude 守护器'
$form.StartPosition = 'CenterScreen'
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$form.Size = New-Object System.Drawing.Size(1180, 680)
$form.MinimumSize = New-Object System.Drawing.Size(900, 520)
$form.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$rootLayout = New-Object System.Windows.Forms.TableLayoutPanel
$rootLayout.Dock = 'Fill'
$rootLayout.ColumnCount = 1
$rootLayout.RowCount = 3
$rootLayout.Margin = New-Object System.Windows.Forms.Padding(0)
$rootLayout.Padding = New-Object System.Windows.Forms.Padding(0)
[void]$rootLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 88)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$form.Controls.Add($rootLayout)

$header = New-Object System.Windows.Forms.TableLayoutPanel
$header.Dock = 'Fill'
$header.ColumnCount = 2
$header.RowCount = 1
$header.Margin = New-Object System.Windows.Forms.Padding(0)
$header.Padding = New-Object System.Windows.Forms.Padding(24, 12, 24, 10)
$header.BackColor = [System.Drawing.Color]::FromArgb(31, 41, 55)
[void]$header.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$header.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$header.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$rootLayout.Controls.Add($header, 0, 0)

$titleLayout = New-Object System.Windows.Forms.TableLayoutPanel
$titleLayout.Dock = 'Fill'
$titleLayout.ColumnCount = 1
$titleLayout.RowCount = 2
$titleLayout.Margin = New-Object System.Windows.Forms.Padding(0)
$titleLayout.Padding = New-Object System.Windows.Forms.Padding(0)
[void]$titleLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$titleLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 60)))
[void]$titleLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 40)))
$header.Controls.Add($titleLayout, 0, 0)

$title = New-Object System.Windows.Forms.Label
$title.Text = 'CLAUDE GUARD'
$title.ForeColor = [System.Drawing.Color]::White
$title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 17, [System.Drawing.FontStyle]::Bold)
$title.Dock = 'Fill'
$title.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$title.Margin = New-Object System.Windows.Forms.Padding(0)
$titleLayout.Controls.Add($title, 0, 0)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = '任务状态与会话恢复'
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
$subtitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$subtitle.Dock = 'Fill'
$subtitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$subtitle.Margin = New-Object System.Windows.Forms.Padding(2, 0, 0, 0)
$titleLayout.Controls.Add($subtitle, 0, 1)

$watcherLabel = New-Object System.Windows.Forms.Label
$watcherLabel.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
$watcherLabel.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$watcherLabel.AutoSize = $true
$watcherLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Right
$watcherLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$watcherLabel.Margin = New-Object System.Windows.Forms.Padding(20, 0, 0, 0)
$header.Controls.Add($watcherLabel, 1, 0)

$gridHost = New-Object System.Windows.Forms.Panel
$gridHost.Dock = 'Fill'
$gridHost.Margin = New-Object System.Windows.Forms.Padding(0)
$gridHost.Padding = New-Object System.Windows.Forms.Padding(20, 16, 20, 12)
$gridHost.BackColor = $form.BackColor
$rootLayout.Controls.Add($gridHost, 0, 1)

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = 'Fill'
$grid.ReadOnly = $true
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.AllowUserToResizeRows = $true
$grid.RowHeadersVisible = $false
$grid.SelectionMode = 'FullRowSelect'
$grid.AutoGenerateColumns = $false
$grid.AutoSizeRowsMode = [System.Windows.Forms.DataGridViewAutoSizeRowsMode]::AllCells
$grid.BackgroundColor = [System.Drawing.Color]::White
$grid.BorderStyle = 'None'
$grid.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$grid.DefaultCellStyle.WrapMode = [System.Windows.Forms.DataGridViewTriState]::True
$grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding(6, 4, 6, 4)
$grid.ColumnHeadersDefaultCellStyle.WrapMode = [System.Windows.Forms.DataGridViewTriState]::True
$grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
$grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$grid.ColumnHeadersHeightSizeMode = [System.Windows.Forms.DataGridViewColumnHeadersHeightSizeMode]::AutoSize
$grid.ShowCellToolTips = $true
$grid.EnableHeadersVisualStyles = $false

foreach ($column in @(
  @{Name='name';Header='Claude 名称';Width=130;Mode='None';Minimum=100},
  @{Name='cwd';Header='工作目录';Width=280;Mode='Fill';Minimum=180},
  @{Name='managed';Header='模式';Width=72;Mode='None';Minimum=64},
  @{Name='lastStatus';Header='Claude';Width=86;Mode='None';Minimum=74},
  @{Name='lastDecision';Header='守护状态';Width=112;Mode='None';Minimum=96},
  @{Name='hookPhase';Header='任务';Width=94;Mode='None';Minimum=78},
  @{Name='resumeAttempts';Header='恢复次数';Width=86;Mode='None';Minimum=78}
)) {
  $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
  $c.Name = $column.Name
  $c.HeaderText = $column.Header
  $c.Width = $column.Width
  $c.MinimumWidth = $column.Minimum
  $c.AutoSizeMode = [System.Enum]::Parse([System.Windows.Forms.DataGridViewAutoSizeColumnMode], $column.Mode)
  $grid.Columns.Add($c) | Out-Null
}
$gridHost.Controls.Add($grid)

$footer = New-Object System.Windows.Forms.TableLayoutPanel
$footer.Dock = 'Fill'
$footer.AutoSize = $true
$footer.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$footer.ColumnCount = 1
$footer.RowCount = 2
$footer.Margin = New-Object System.Windows.Forms.Padding(0)
$footer.Padding = New-Object System.Windows.Forms.Padding(0)
$footer.BackColor = [System.Drawing.Color]::FromArgb(255, 255, 255)
[void]$footer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$footer.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$footer.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$rootLayout.Controls.Add($footer, 0, 2)

$buttonPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$buttonPanel.Dock = 'Fill'
$buttonPanel.AutoSize = $true
$buttonPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$buttonPanel.Padding = New-Object System.Windows.Forms.Padding(18, 10, 18, 4)
$buttonPanel.Margin = New-Object System.Windows.Forms.Padding(0)
$buttonPanel.WrapContents = $true
$buttonPanel.AutoScroll = $true
$buttonPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
$footer.Controls.Add($buttonPanel, 0, 0)

function New-ActionButton {
  param([string]$Text, [int]$Width = 130)
  $button = New-Object System.Windows.Forms.Button
  $button.Text = $Text
  $button.Width = $Width
  $button.Height = 30
  $button.FlatStyle = 'Flat'
  $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
  $button.BackColor = [System.Drawing.Color]::White
  $button.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
  $button.Margin = New-Object System.Windows.Forms.Padding(3)
  return $button
}

$startButton = New-ActionButton '启动受管 Claude' 150
$startWatchButton = New-ActionButton '启动守护' 100
$stopWatchButton = New-ActionButton '停止守护' 100
$logButton = New-ActionButton '打开日志' 100
$installButton = New-ActionButton '安装登录自启' 120
$removeButton = New-ActionButton '移除登录自启' 120

$skipPermissionsCheck = New-Object System.Windows.Forms.CheckBox
$skipPermissionsCheck.Text = '无人值守（跳过权限确认）'
$skipPermissionsCheck.Checked = $true
$skipPermissionsCheck.AutoSize = $true
$skipPermissionsCheck.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$skipPermissionsCheck.ForeColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$skipPermissionsCheck.Margin = New-Object System.Windows.Forms.Padding(6, 9, 8, 3)

@($startButton,$skipPermissionsCheck,$startWatchButton,$stopWatchButton,$logButton,$installButton,$removeButton) | ForEach-Object { $buttonPanel.Controls.Add($_) }
# 并发写 watchdog-state.json 会丢 session，操作期间必须一起禁用所有 action 按钮。
$script:ActionButtons = @($startButton, $startWatchButton, $stopWatchButton, $logButton, $installButton, $removeButton)
$script:ActionButtons = @($startButton, $startWatchButton, $stopWatchButton, $logButton, $installButton, $removeButton)

$hint = New-Object System.Windows.Forms.Label
$hint.Text = '受管 Claude 未完成不停、崩溃自动续跑；勾选无人值守则不再弹权限确认。'
$hint.ForeColor = [System.Drawing.Color]::FromArgb(71, 85, 105)
$hint.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$hint.AutoSize = $true
$hint.Dock = 'Fill'
$hint.Margin = New-Object System.Windows.Forms.Padding(20, 4, 20, 12)
$hint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$footer.Controls.Add($hint, 0, 1)

function Get-State {
  if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
  try { return Get-Content -Raw -LiteralPath $StatePath | ConvertFrom-Json } catch { return $null }
}

function Refresh-View {
  $state = Get-State
  if ($null -eq $state) {
    $watcherLabel.Text = '守护器：未登记'
    $grid.Rows.Clear()
    return
  }
  $watcher = if($state.watcherPid){Get-Process -Id ([int]$state.watcherPid) -ErrorAction SilentlyContinue}else{$null}
  $watcherLabel.Text = if($null -ne $watcher){"守护器：运行中  PID $($state.watcherPid)"}else{'守护器：未运行'}
  $grid.Rows.Clear()
  if ($null -eq $watcher) { return }
  $decisionLabels = @{ Working='工作中'; ScheduledSleep='定时休眠'; Waiting='等待输入'; BackgroundWork='后台运行'; Grace='等待复查'; Resume='准备恢复'; NeedsUser='需要用户'; SuspectedStuck='疑似卡住'; Complete='已完成' }
  $phaseLabels = @{ idle='空闲'; working='任务中'; continuing='继续中'; complete='已完成'; needs_user='需要用户'; paused='已暂停' }
  foreach ($session in @($state.sessions)) {
    $mode = if([bool]$session.managed){'受管'}else{'外部'}
    $decision = [string]$session.lastDecision
    $decisionText = if($decisionLabels.ContainsKey($decision)){$decisionLabels[$decision]}else{$decision}
    $phase = [string]$session.hookPhase
    $phaseText = if($phaseLabels.ContainsKey($phase)){$phaseLabels[$phase]}else{$phase}
    $rowIndex = $grid.Rows.Add([string]$session.name,[string]$session.cwd,$mode,[string]$session.lastStatus,$decisionText,$phaseText,[string]$session.resumeAttempts)
    $color = switch -Regex ($decision) {
      '工作中|Working' { [System.Drawing.Color]::FromArgb(22, 101, 52); break }
      '休眠|ScheduledSleep' { [System.Drawing.Color]::FromArgb(30, 64, 175); break }
      '卡住|NeedsUser|需要' { [System.Drawing.Color]::FromArgb(180, 83, 9); break }
      default { [System.Drawing.Color]::FromArgb(71, 85, 105) }
    }
    $grid.Rows[$rowIndex].DefaultCellStyle.ForeColor = $color
  }
}

function Invoke-UiAction {
  param(
    [System.Windows.Forms.Button]$Button,
    [string]$WorkingText,
    [string]$SuccessText,
    [scriptblock]$Action
  )
  # DoEvents 持续 pump 消息意味着等待期间用户能点其他按钮，
  # 两个 Invoke-WatchdogCommand 并发写 watchdog-state.json 会 last-writer-wins 丢 session。
  # 必须禁用所有 action 按钮，操作完再统一恢复。
  foreach ($otherButton in $script:ActionButtons) { $otherButton.Enabled = $false }
  $hint.ForeColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
  $hint.Text = "$WorkingText…"
  [System.Windows.Forms.Application]::DoEvents()
  try {
    & $Action
    $hint.ForeColor = [System.Drawing.Color]::FromArgb(22, 101, 52)
    $hint.Text = "$SuccessText · $(Get-Date -Format 'HH:mm:ss')"
  } catch {
    $hint.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
    $hint.Text = "执行失败 · $(Get-Date -Format 'HH:mm:ss')"
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'操作失败','OK','Error') | Out-Null
  } finally {
    foreach ($otherButton in $script:ActionButtons) { $otherButton.Enabled = $true }
  }
}

$startButton.Add_Click({
  $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $dialog.Description = '选择 Claude Code 的工作目录'
  if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
  $name = [System.IO.DirectoryInfo]::new($dialog.SelectedPath).Name
  Invoke-UiAction $startButton '正在启动受管 Claude' '受管 Claude 已启动' {
    $arguments = @('-LaunchManaged','-WorkingDirectory',$dialog.SelectedPath,'-Name',$name)
    if ($skipPermissionsCheck.Checked) { $arguments += '-SkipPermissions' }
    Invoke-WatchdogCommand $arguments
    Refresh-View
  }
})
$startWatchButton.Add_Click({ Invoke-UiAction $startWatchButton '正在启动守护' '守护已启动' { Invoke-WatchdogCommand @('-StartHidden'); Refresh-View } })
$stopWatchButton.Add_Click({ Invoke-UiAction $stopWatchButton '正在停止守护' '守护已停止' { Invoke-WatchdogCommand @('-Stop'); Refresh-View } })
$logButton.Add_Click({ Invoke-UiAction $logButton '正在打开日志' '日志已打开' { Start-Process notepad.exe -ArgumentList $LogPath | Out-Null } })
$installButton.Add_Click({ Invoke-UiAction $installButton '正在安装登录自启' '登录自启已安装' { Invoke-WatchdogCommand @('-InstallAutoStart') } })
$removeButton.Add_Click({ Invoke-UiAction $removeButton '正在移除登录自启' '登录自启已移除' { Invoke-WatchdogCommand @('-RemoveAutoStart') } })

$grid.Add_CellToolTipTextNeeded({
  param($sender, $eventArgs)
  if ($eventArgs.RowIndex -ge 0 -and $eventArgs.ColumnIndex -ge 0) {
    $eventArgs.ToolTipText = [string]$sender.Rows[$eventArgs.RowIndex].Cells[$eventArgs.ColumnIndex].FormattedValue
  } elseif ($eventArgs.RowIndex -eq -1 -and $eventArgs.ColumnIndex -ge 0) {
    $eventArgs.ToolTipText = [string]$sender.Columns[$eventArgs.ColumnIndex].HeaderText
  }
})

function Get-ControlBoundsOnForm {
  param([System.Windows.Forms.Control]$Control)
  $screenPoint = $Control.PointToScreen([System.Drawing.Point]::Empty)
  $formPoint = $form.PointToClient($screenPoint)
  return [System.Drawing.Rectangle]::new($formPoint, $Control.Size)
}

function Get-LayoutReport {
  $problems = [System.Collections.Generic.List[string]]::new()
  $formClient = [System.Drawing.Rectangle]::new([System.Drawing.Point]::Empty, $form.ClientSize)
  $controlsToCheck = @($title, $subtitle, $watcherLabel, $grid, $hint, $skipPermissionsCheck) + @($startButton, $startWatchButton, $stopWatchButton, $logButton, $installButton, $removeButton)

  foreach ($control in $controlsToCheck) {
    if (-not $control.Visible) {
      [void]$problems.Add("隐藏控件: $($control.Text)")
      continue
    }
    $bounds = Get-ControlBoundsOnForm -Control $control
    if (-not $formClient.Contains($bounds)) {
      [void]$problems.Add("控件超出窗口: $($control.Text)")
    }
  }

  foreach ($label in @($title, $subtitle, $watcherLabel, $hint)) {
    $flags = [System.Windows.Forms.TextFormatFlags]::SingleLine -bor [System.Windows.Forms.TextFormatFlags]::NoPadding
    $textSize = [System.Windows.Forms.TextRenderer]::MeasureText($label.Text, $label.Font, [System.Drawing.Size]::new([int]::MaxValue, [int]::MaxValue), $flags)
    if ($textSize.Width -gt $label.ClientSize.Width -or $textSize.Height -gt $label.ClientSize.Height) {
      [void]$problems.Add("文字被裁切: $($label.Text)")
    }
  }

  $buttons = @($startButton, $startWatchButton, $stopWatchButton, $logButton, $installButton, $removeButton)
  foreach ($button in $buttons) {
    $textSize = [System.Windows.Forms.TextRenderer]::MeasureText($button.Text, $button.Font)
    if ($textSize.Width -gt ($button.ClientSize.Width - 12) -or $textSize.Height -gt ($button.ClientSize.Height - 6)) {
      [void]$problems.Add("按钮文字被裁切: $($button.Text)")
    }
  }

  foreach ($column in $grid.Columns) {
    if (-not $column.Visible) { continue }
    $textSize = [System.Windows.Forms.TextRenderer]::MeasureText($column.HeaderText, $grid.ColumnHeadersDefaultCellStyle.Font)
    if ($textSize.Width -gt ($column.Width - 12)) {
      [void]$problems.Add("列标题被裁切: $($column.HeaderText)")
    }
  }

  $gridBounds = Get-ControlBoundsOnForm -Control $grid
  $footerBounds = Get-ControlBoundsOnForm -Control $footer
  if ($gridBounds.IntersectsWith($footerBounds)) {
    [void]$problems.Add('表格与底部操作区重叠')
  }

  return [pscustomobject]@{
    dpi = [ClaudeGuardDpiAwareness]::GetDpiForWindow($form.Handle)
    formWidth = $form.Width
    formHeight = $form.Height
    clientWidth = $form.ClientSize.Width
    clientHeight = $form.ClientSize.Height
    visibleButtons = @($buttons | Where-Object Visible).Count
    visibleColumns = @($grid.Columns | Where-Object Visible).Count
    skipPermissionsVisible = [bool]$skipPermissionsCheck.Visible
    skipPermissionsChecked = [bool]$skipPermissionsCheck.Checked
    sessionHeader = [string]$grid.Columns['name'].HeaderText
    actionFeedback = [string]$hint.Text
    problems = @($problems)
  }
}

if ($RenderPath) {
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.Location = New-Object System.Drawing.Point(50, 50)
  $form.Size = New-Object System.Drawing.Size($RenderWidth, $RenderHeight)
  $form.ShowInTaskbar = $false
  $form.Show()
  Refresh-View
  $form.PerformLayout()
  [System.Windows.Forms.Application]::DoEvents()

  $renderDirectory = Split-Path -Parent $RenderPath
  if ($renderDirectory -and -not (Test-Path -LiteralPath $renderDirectory)) {
    [void](New-Item -ItemType Directory -Path $renderDirectory)
  }
  $bitmap = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
  try {
    $form.DrawToBitmap($bitmap, [System.Drawing.Rectangle]::new(0, 0, $form.Width, $form.Height))
    $bitmap.Save($RenderPath, [System.Drawing.Imaging.ImageFormat]::Png)
  } finally {
    $bitmap.Dispose()
  }

  if ($LayoutReportPath) {
    Get-LayoutReport | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $LayoutReportPath -Encoding UTF8
  }
  $form.Close()
  return
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({ Refresh-View })
$timer.Start()
$form.Add_Shown({
  [void][ClaudeGuardDpiAwareness]::ShowWindow($form.Handle, 5)
  Refresh-View
})
[void]$form.ShowDialog()
