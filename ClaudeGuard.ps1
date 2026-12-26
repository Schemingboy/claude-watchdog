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
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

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

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(System.IntPtr windowHandle);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(System.IntPtr windowHandle);

    // 按标题子串枚举「顶层窗口」句柄。不能用 Process.MainWindowTitle：Windows Terminal
    // 单进程承载所有终端窗口，进程级标题只反映其中一个（通常是活动 tab），按进程匹配
    // 时灵时不灵；EnumWindows 逐 HWND 拿标题才能命中承载受管会话的那一个窗口。
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);

    public static IntPtr FindTopLevelWindowByTitleSubstring(string needle)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows((hWnd, lParam) =>
        {
            if (!IsWindowVisible(hWnd)) { return true; }
            var sb = new StringBuilder(512);
            if (GetWindowText(hWnd, sb, sb.Capacity) <= 0) { return true; }
            if (sb.ToString().Contains(needle)) { found = hWnd; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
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
# GUI 专属配置，与守护进程原子写的 watchdog-state.json 解耦，避免撞其原子写协议丢字段。
$UiConfigPath = Join-Path $Root 'guard-ui.json'
# sessionId → 会话详情，Refresh-View 每轮重填；单击/双击 handler 据此查表，与 DataGridView 行解耦。
$script:RowSessions = @{}
# 动作进行中标志：Invoke-UiAction 期间置真，Refresh-View 据此跳过守护按钮状态化启用/禁用，
# 不和「操作期间禁用所有按钮」的并发保护打架（否则定时刷新会中途重新启用某按钮）。
$script:UiBusy = $false

function Move-FileAtomic {
  # 原子替换 temp→目标：目标已存在时走 [System.IO.File]::Replace（底层单次 ReplaceFile syscall，
  # 无 Move-Item -Force「先删目标再重命名」的竞态缝隙，消除并发写偶发的
  # 「Cannot create a file when that file already exists」）。目标不存在时 Replace 会抛，故退回 Move-Item。
  # 瞬时锁（杀软/索引器/另一进程持句柄）短退避重试；仍失败则回退 Move-Item -Force——绝不比原方案差、不丢数据。
  param([string]$Temp, [string]$Destination)
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    try {
      if (Test-Path -LiteralPath $Destination) {
        [System.IO.File]::Replace($Temp, $Destination, $null)
      } else {
        Move-Item -LiteralPath $Temp -Destination $Destination -Force
      }
      return
    } catch {
      Start-Sleep -Milliseconds (40 * $attempt)
    }
  }
  Move-Item -LiteralPath $Temp -Destination $Destination -Force
}

function Get-GuardUiConfig {
  if (-not (Test-Path -LiteralPath $UiConfigPath)) { return $null }
  try { return Get-Content -Raw -LiteralPath $UiConfigPath | ConvertFrom-Json } catch { return $null }
}

function Set-GuardUiLastDirectory {
  param([string]$Directory)
  if ([string]::IsNullOrWhiteSpace($Directory)) { return }
  $config = Get-GuardUiConfig
  if ($null -eq $config) { $config = [pscustomobject]@{ lastWorkingDirectory = '' } }
  if ($null -eq $config.PSObject.Properties['lastWorkingDirectory']) {
    $config | Add-Member -NotePropertyName lastWorkingDirectory -NotePropertyValue ''
  }
  $config.lastWorkingDirectory = $Directory
  $temp = "$UiConfigPath.tmp.$PID"
  $config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temp -Encoding UTF8
  Move-FileAtomic -Temp $temp -Destination $UiConfigPath
}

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
$form.MinimumSize = New-Object System.Drawing.Size(1040, 520)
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
# 顶栏用深墨蓝（indigo-950 系）而非中性近黑：和主按钮的强调蓝（37,99,235）同色系，
# 顶栏与主行动号召连成一条蓝色视觉线，比冷灰黑更有深度和品牌感。
$header.BackColor = [System.Drawing.Color]::FromArgb(23, 37, 84)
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
# 主标题与窗口标题「Claude 守护器」统一，避免中英混排两套叫法。
$title.Text = 'Claude 守护器'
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
# 数据单元格垂直居中：长路径换行时内容也不贴格子顶部。水平仍左对齐（文本列惯例）。
$grid.DefaultCellStyle.Alignment = [System.Windows.Forms.DataGridViewContentAlignment]::MiddleLeft
# 表头关掉换行：短 CJK 表头（模式/任务/恢复次数）在 WrapMode=True 下会被逐字断行成两行且贴左上角。
# 关掉后单行显示，配合 MiddleCenter 水平垂直居中，方框正中。列宽已够放下最长的「恢复次数」。
$grid.ColumnHeadersDefaultCellStyle.WrapMode = [System.Windows.Forms.DataGridViewTriState]::False
$grid.ColumnHeadersDefaultCellStyle.Alignment = [System.Windows.Forms.DataGridViewContentAlignment]::MiddleCenter
$grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
$grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$grid.ColumnHeadersHeightSizeMode = [System.Windows.Forms.DataGridViewColumnHeadersHeightSizeMode]::AutoSize
$grid.ShowCellToolTips = $true
$grid.EnableHeadersVisualStyles = $false
# 斑马纹：交替行浅底色，多会话时更好扫读（长列表逐行对齐眼睛不串行）。
$grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(248, 250, 252)
$grid.GridColor = [System.Drawing.Color]::FromArgb(241, 245, 249)

foreach ($column in @(
  @{Name='name';Header='Claude 名称';Width=130;Mode='None';Minimum=100},
  @{Name='cwd';Header='工作目录';Width=280;Mode='Fill';Minimum=180},
  @{Name='managed';Header='模式';Width=72;Mode='None';Minimum=64},
  @{Name='lastStatus';Header='Claude';Width=86;Mode='None';Minimum=74},
  @{Name='lastDecision';Header='守护状态';Width=112;Mode='None';Minimum=96},
  @{Name='hookPhase';Header='任务';Width=94;Mode='None';Minimum=78},
  @{Name='resumeAttempts';Header='恢复次数';Width=104;Mode='None';Minimum=92}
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

# 空表提示：无会话时 grid 数据区一片纯白，新用户会以为坏了。「空不等于没信息，空恰恰最该告诉
# 用户下一步」。不叠加 Dock=Fill 的 Label（两个 Fill 兄弟会互相挤成零尺寸、且会盖住表头），
# 改用 grid 的 Paint 事件在表头下方数据区直接绘制居中提示，文案由 Refresh-View 按原因写入。
$script:EmptyMessage = ''
$grid.Add_Paint({
  param($sender, $eventArgs)
  if ($sender.Rows.Count -ne 0 -or [string]::IsNullOrEmpty($script:EmptyMessage)) { return }
  # 只在表头下方的数据区绘制，保留表头可见。
  $headerHeight = $sender.ColumnHeadersHeight
  $area = [System.Drawing.Rectangle]::new(0, $headerHeight, $sender.ClientSize.Width, [Math]::Max(0, $sender.ClientSize.Height - $headerHeight))
  $flags = [System.Windows.Forms.TextFormatFlags]::HorizontalCenter -bor `
           [System.Windows.Forms.TextFormatFlags]::VerticalCenter -bor `
           [System.Windows.Forms.TextFormatFlags]::WordBreak
  [System.Windows.Forms.TextRenderer]::DrawText($eventArgs.Graphics, $script:EmptyMessage, $sender.Font, $area, [System.Drawing.Color]::FromArgb(148, 163, 184), $flags)
})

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

# 三区操作栏：主操作（左）/守护控制（中）/登录自启（右，弱化）按使用频率拉开层级。
# 列布局用 TableLayoutPanel（AutoSize | AutoSize | Percent100 撑开 | AutoSize），
# 中间弹簧列把「登录自启」这类一次性设置推到最右角落，和每天要点的主操作物理分离。
$actionBar = New-Object System.Windows.Forms.TableLayoutPanel
$actionBar.Dock = 'Fill'
$actionBar.AutoSize = $true
$actionBar.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$actionBar.ColumnCount = 4
$actionBar.RowCount = 1
$actionBar.Padding = New-Object System.Windows.Forms.Padding(18, 10, 18, 4)
$actionBar.Margin = New-Object System.Windows.Forms.Padding(0)
$actionBar.BackColor = [System.Drawing.Color]::FromArgb(255, 255, 255)
[void]$actionBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$actionBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$actionBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$actionBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$actionBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$footer.Controls.Add($actionBar, 0, 0)

function New-ButtonRow {
  # 横排按钮容器，放进某个分区的第二行。
  $row = New-Object System.Windows.Forms.FlowLayoutPanel
  $row.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
  $row.AutoSize = $true
  $row.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
  $row.WrapContents = $false
  $row.Margin = New-Object System.Windows.Forms.Padding(0)
  return $row
}

function New-ActionButton {
  # Variant 决定视觉权重：primary=主行动号召（实心强调蓝、最高、最大），secondary=常规描边，
  # subtle=一次性设置（弱化灰、最小）。三档拉开层级，直接解决「一次性设置和每天要点的主操作抢同样面积」。
  # 反馈用 FlatAppearance 原生 MouseOver/MouseDown 底色——即时无过渡，正是高频按钮该有的反馈
  # （对应界面规则「高频操作不加动画、只给即时态」），无需自绑事件，零额外状态、零 bug 面。
  param([string]$Text, [int]$Width = 130, [string]$Variant = 'secondary')
  $button = New-Object System.Windows.Forms.Button
  $button.Text = $Text
  $button.FlatStyle = 'Flat'
  $button.UseVisualStyleBackColor = $false
  $button.Margin = New-Object System.Windows.Forms.Padding(3)
  switch ($Variant) {
    'primary' {
      $button.Height = 36
      $button.BackColor = [System.Drawing.Color]::FromArgb(37, 99, 235)
      $button.ForeColor = [System.Drawing.Color]::White
      $button.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
      $button.FlatAppearance.BorderSize = 0
      $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(29, 78, 216)
      $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
    }
    'subtle' {
      $button.Height = 30
      $button.BackColor = [System.Drawing.Color]::FromArgb(241, 245, 249)
      $button.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
      $button.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
      $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
      $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
      $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
    }
    default {
      $button.Height = 32
      $button.BackColor = [System.Drawing.Color]::White
      $button.ForeColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
      $button.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
      $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
      $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(238, 242, 247)
      $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
    }
  }
  $button.Width = $Width
  return $button
}

$startButton = New-ActionButton '启动受管 Claude' 168 'primary'
# 请求4：一键免选重开上次目录（不弹目录树），紧邻主按钮。secondary 描边，与主按钮区分主次。
$reopenButton = New-ActionButton '重开上次' 92 'secondary'
$startWatchButton = New-ActionButton '启动守护' 96 'secondary'
$stopWatchButton = New-ActionButton '停止守护' 96 'secondary'
# 请求3：主动重扫当前所有打开的 claude 窗口，立刻登记新会话/剔除已关会话。
$refreshButton = New-ActionButton '刷新' 72 'secondary'
$logButton = New-ActionButton '打开日志' 96 'secondary'
$installButton = New-ActionButton '安装自启' 92 'subtle'
$removeButton = New-ActionButton '移除自启' 92 'subtle'

$skipPermissionsCheck = New-Object System.Windows.Forms.CheckBox
# 文案缩为「无人值守」腾出按钮栏横向空间（全文见 tooltip），配合 MinimumSize 收窄。
$skipPermissionsCheck.Text = '无人值守'
$skipPermissionsCheck.Checked = $true
$skipPermissionsCheck.AutoSize = $true
$skipPermissionsCheck.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$skipPermissionsCheck.ForeColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$skipPermissionsCheck.Margin = New-Object System.Windows.Forms.Padding(6, 9, 8, 3)

# 三区不再要小标题：按钮文字已自明 + 每个按钮有 tooltip，caption 属冗余，删掉更清爽。
# 各区用单边 Anchor（Left / Right）→ TableLayoutPanel 会在行内垂直居中，消除按钮高度差
# （主 36 / 次级 32 / subtle 30）造成的顶端错位，整排基线协调。
# 主区（左）：启动受管 Claude + 其修饰项「无人值守」横排贴一起，一眼是「干活的地方」。
$primaryZone = New-ButtonRow
$primaryZone.Margin = New-Object System.Windows.Forms.Padding(0, 0, 24, 0)
$primaryZone.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$primaryZone.Controls.Add($startButton)
$primaryZone.Controls.Add($reopenButton)
$primaryZone.Controls.Add($skipPermissionsCheck)
$actionBar.Controls.Add($primaryZone, 0, 0)

# 守护区（中）：启动/停止守护 + 刷新 + 打开日志，常规描边次级样式。
$watchZone = New-ButtonRow
$watchZone.Anchor = [System.Windows.Forms.AnchorStyles]::Left
@($startWatchButton, $stopWatchButton, $refreshButton, $logButton) | ForEach-Object { $watchZone.Controls.Add($_) }
$actionBar.Controls.Add($watchZone, 1, 0)

# 中间弹簧列（col 2, Percent100）留空，把设置区推到最右。
# 设置区（右，弱化）：安装/移除登录自启，一辈子点一次，缩小灰化和日常操作物理分离。
$settingsZone = New-ButtonRow
$settingsZone.Anchor = [System.Windows.Forms.AnchorStyles]::Right
@($installButton, $removeButton) | ForEach-Object { $settingsZone.Controls.Add($_) }
$actionBar.Controls.Add($settingsZone, 3, 0)

# 每个按钮补 tooltip，直接说明作用（解决「看不出按钮干嘛」）。ToolTip 组件全局一个即可。
$buttonTips = New-Object System.Windows.Forms.ToolTip
$buttonTips.InitialDelay = 400
$buttonTips.AutoPopDelay = 8000
$buttonTips.ReshowDelay = 120
$buttonTips.SetToolTip($startButton, '选一个工作目录，启动一个受它守护的 Claude Code 会话（未完成不停、崩溃自动续跑）。')
$buttonTips.SetToolTip($reopenButton, '直接用上次的工作目录启动受管 Claude，不再弹目录选择框。')
$buttonTips.SetToolTip($refreshButton, '立刻重新扫描当前打开的所有 Claude 窗口，登记新会话、清理已关会话。')
$buttonTips.SetToolTip($skipPermissionsCheck, '勾选后启动的 Claude 不再逐条弹权限确认，适合无人值守长任务。')
$buttonTips.SetToolTip($startWatchButton, '启动后台守护进程，开始监视并恢复所有登记的会话。')
$buttonTips.SetToolTip($stopWatchButton, '停止后台守护进程，正在运行的 Claude 会话不受影响。')
$buttonTips.SetToolTip($logButton, '用记事本打开守护器日志文件，排查问题时看这里。')
$buttonTips.SetToolTip($installButton, '把守护器加入登录自启，开机自动在后台运行。')
$buttonTips.SetToolTip($removeButton, '从登录自启中移除守护器，开机不再自动运行。')

# 并发写 watchdog-state.json 会丢 session，操作期间必须一起禁用所有 action 按钮。
$script:ActionButtons = @($startButton, $reopenButton, $startWatchButton, $stopWatchButton, $refreshButton, $logButton, $installButton, $removeButton)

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

function Set-WatcherLabel {
  # 顶栏守护器状态：● 色点 + 文字，一眼辨死活（不只靠文字区别）。
  # running=绿、stopped=红、unknown=灰，对应「状态要有颜色维度」。
  param([ValidateSet('running','stopped','unknown')][string]$State, [string]$Text)
  $color = switch ($State) {
    'running' { [System.Drawing.Color]::FromArgb(74, 222, 128) }
    'stopped' { [System.Drawing.Color]::FromArgb(248, 113, 113) }
    default   { [System.Drawing.Color]::FromArgb(148, 163, 184) }
  }
  $watcherLabel.ForeColor = $color
  $watcherLabel.Text = "$([char]0x25CF) $Text"
}

function Update-EmptyHint {
  # 空表提示：不用叠加 Label（两个 Dock=Fill 兄弟会互相挤成零尺寸，label 拿不到面积不可见），
  # 改用 grid 的 Paint 事件在数据区居中绘字。文案按原因分——守护器没运行 ≠ 真没会话，
  # 前者不能误报「暂无会话」。Text 为空则不画。设置后 Invalidate 触发重绘。
  param([string]$Text = '')
  $script:EmptyMessage = $Text
  $grid.Invalidate()
}

function Refresh-View {
  $state = Get-State
  if ($null -eq $state) {
    Set-WatcherLabel -State unknown -Text '守护器：未登记'
    $grid.Rows.Clear()
    Update-EmptyHint -Text ("尚未登记任何会话`r`n点左下角「启动受管 Claude」开始")
    Update-WatchButtonState
    return
  }
  $watcher = if($state.watcherPid){Get-Process -Id ([int]$state.watcherPid) -ErrorAction SilentlyContinue}else{$null}
  if ($null -ne $watcher) {
    Set-WatcherLabel -State running -Text "守护器：运行中  PID $($state.watcherPid)"
  } else {
    Set-WatcherLabel -State stopped -Text '守护器：未运行'
  }
  # 记住重建前选中行的 sessionId：2s 定时刷新原本 Rows.Clear() 全量重建会把 CurrentCell
  # 重置回第 0 行，用户刚点的行每 2 秒被抹一次。重建后按 sessionId 找回并复位选中。
  $selectedSessionId = $null
  if ($grid.SelectedRows.Count -gt 0 -and $null -ne $grid.SelectedRows[0].Tag) {
    $selectedSessionId = [string]$grid.SelectedRows[0].Tag
  }
  $grid.Rows.Clear()
  if ($null -eq $watcher) {
    # 守护器没跑：state 里若仍有登记会话，提示去启动守护而非误报「暂无会话」；真没会话才说暂无。
    $hasSessions = @($state.sessions).Count -gt 0
    $emptyText = if ($hasSessions) {
      "守护器未运行`r`n点中间「启动守护」开始监视 $(@($state.sessions).Count) 个已登记会话"
    } else {
      "暂无会话`r`n点左下角「启动受管 Claude」开始"
    }
    Update-EmptyHint -Text $emptyText
    Update-WatchButtonState
    return
  }
  $decisionLabels = @{ Working='工作中'; ScheduledSleep='定时休眠'; Waiting='等待输入'; BackgroundWork='后台运行'; Grace='等待复查'; Resume='准备恢复'; NeedsUser='需要用户'; SuspectedStuck='疑似卡住'; Complete='已完成'; LoopEnded='循环结束' }
  $phaseLabels = @{ idle='空闲'; working='任务中'; continuing='继续中'; complete='已完成'; needs_user='需要用户'; paused='已暂停' }
  # 单击/双击 handler 靠 sessionId 查会话详情，与 DataGridView 行解耦（刷新重建行不影响查表）。
  $script:RowSessions = @{}
  $rowToReselect = -1
  foreach ($session in @($state.sessions)) {
    $mode = if([bool]$session.managed){'受管'}else{'外部'}
    $decision = [string]$session.lastDecision
    $decisionText = if($decisionLabels.ContainsKey($decision)){$decisionLabels[$decision]}else{$decision}
    $phase = [string]$session.hookPhase
    $phaseText = if($phaseLabels.ContainsKey($phase)){$phaseLabels[$phase]}else{$phase}
    $rowIndex = $grid.Rows.Add([string]$session.name,[string]$session.cwd,$mode,[string]$session.lastStatus,$decisionText,$phaseText,[string]$session.resumeAttempts)
    # sessionId 存进行 Tag：刷新后据此复位选中，双击时据此匹配窗口。
    $grid.Rows[$rowIndex].Tag = [string]$session.sessionId
    $script:RowSessions[[string]$session.sessionId] = [pscustomobject]@{
      sessionId = [string]$session.sessionId
      name = [string]$session.name
      cwd = [string]$session.cwd
      managed = [bool]$session.managed
      status = [string]$session.lastStatus
      decision = $decisionText
    }
    if ($null -ne $selectedSessionId -and [string]$session.sessionId -eq $selectedSessionId) { $rowToReselect = $rowIndex }
    $color = switch -Regex ($decision) {
      '工作中|Working' { [System.Drawing.Color]::FromArgb(22, 101, 52); break }
      '休眠|ScheduledSleep' { [System.Drawing.Color]::FromArgb(30, 64, 175); break }
      '卡住|NeedsUser|需要' { [System.Drawing.Color]::FromArgb(180, 83, 9); break }
      default { [System.Drawing.Color]::FromArgb(71, 85, 105) }
    }
    $grid.Rows[$rowIndex].DefaultCellStyle.ForeColor = $color
  }
  # 复位选中：找回原选中行则重选，找不到（会话已消失）则清空选中不乱跳。
  $grid.ClearSelection()
  if ($rowToReselect -ge 0) {
    $grid.Rows[$rowToReselect].Selected = $true
    $grid.CurrentCell = $grid.Rows[$rowToReselect].Cells[0]
  }
  # 空表提示随会话数显隐；每轮刷新按守护运行状态校正守护开关（UiBusy 期间自我短路）。
  Update-EmptyHint
  Update-WatchButtonState
}

function Update-WatchButtonState {
  # 守护开关互斥：运行中→「启动守护」置灰、「停止守护」可点；未运行→反之。
  # 点击后有了状态反馈，也挡掉无效点击。UiBusy 期间短路——绝不在 Invoke-UiAction
  # 禁用全部按钮的窗口里把守护按钮重新启用，保护并发写锁。
  if ($script:UiBusy) { return }
  $state = Get-State
  $running = $false
  if ($null -ne $state -and $state.watcherPid) {
    $running = $null -ne (Get-Process -Id ([int]$state.watcherPid) -ErrorAction SilentlyContinue)
  }
  $startWatchButton.Enabled = -not $running
  $stopWatchButton.Enabled = $running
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
  # UiBusy 置真期间，定时刷新触发的 Update-WatchButtonState 会自我短路，绝不在操作中途
  # 把守护按钮重新启用而破坏并发锁。
  $script:UiBusy = $true
  foreach ($otherButton in $script:ActionButtons) { $otherButton.Enabled = $false }
  # 右键菜单的「加入受管/关闭窗口」同样写 state，busy 期间一并禁用，防并发写丢 session。
  $menu = Get-Variable -Name rowMenu -Scope Script -ValueOnly -ErrorAction SilentlyContinue
  if ($null -eq $menu) { $menu = Get-Variable -Name rowMenu -ValueOnly -ErrorAction SilentlyContinue }
  if ($null -ne $menu) { $menu.Enabled = $false }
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
    $menu = Get-Variable -Name rowMenu -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $menu) { $menu = Get-Variable -Name rowMenu -ValueOnly -ErrorAction SilentlyContinue }
    if ($null -ne $menu) { $menu.Enabled = $true }
    # 先解除 busy，再按守护运行状态校正守护开关（启动/停止互斥），避免刚点完仍全亮。
    $script:UiBusy = $false
    Update-WatchButtonState
  }
}

$startButton.Add_Click({
  $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $dialog.Description = '选择 Claude Code 的工作目录'
  # 预填上次用过的目录：FolderBrowserDialog 无 InitialDirectory，只能靠 SelectedPath 预选。
  $uiConfig = Get-GuardUiConfig
  if ($null -ne $uiConfig -and $null -ne $uiConfig.PSObject.Properties['lastWorkingDirectory']) {
    $lastDir = [string]$uiConfig.lastWorkingDirectory
    if (-not [string]::IsNullOrWhiteSpace($lastDir) -and (Test-Path -LiteralPath $lastDir -PathType Container)) {
      $dialog.SelectedPath = $lastDir
    }
  }
  if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
  $selectedPath = $dialog.SelectedPath
  $name = [System.IO.DirectoryInfo]::new($selectedPath).Name
  Set-GuardUiLastDirectory $selectedPath
  Invoke-UiAction $startButton '正在启动受管 Claude' '受管 Claude 已启动' {
    $arguments = @('-LaunchManaged','-WorkingDirectory',$selectedPath,'-Name',$name)
    if ($skipPermissionsCheck.Checked) { $arguments += '-SkipPermissions' }
    Invoke-WatchdogCommand $arguments
    Refresh-View
  }
})
# 请求4：一键免选重开上次目录。读 guard-ui.json 直接启动，不弹目录树；无历史或目录失效则提示改用主按钮。
$reopenButton.Add_Click({
  $uiConfig = Get-GuardUiConfig
  $lastDir = ''
  if ($null -ne $uiConfig -and $null -ne $uiConfig.PSObject.Properties['lastWorkingDirectory']) {
    $lastDir = [string]$uiConfig.lastWorkingDirectory
  }
  if ([string]::IsNullOrWhiteSpace($lastDir) -or -not (Test-Path -LiteralPath $lastDir -PathType Container)) {
    $hint.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
    $hint.Text = '没有可用的上次目录（首次使用或目录已失效），请点「启动受管 Claude」选择目录。'
    return
  }
  $name = [System.IO.DirectoryInfo]::new($lastDir).Name
  Invoke-UiAction $reopenButton "正在用上次目录（$name）启动受管 Claude" '受管 Claude 已启动' {
    $arguments = @('-LaunchManaged','-WorkingDirectory',$lastDir,'-Name',$name)
    if ($skipPermissionsCheck.Checked) { $arguments += '-SkipPermissions' }
    Invoke-WatchdogCommand $arguments
    Refresh-View
  }
})
$startWatchButton.Add_Click({ Invoke-UiAction $startWatchButton '正在启动守护' '守护已启动' { Invoke-WatchdogCommand @('-StartHidden'); Refresh-View } })
$stopWatchButton.Add_Click({ Invoke-UiAction $stopWatchButton '正在停止守护' '守护已停止' { Invoke-WatchdogCommand @('-Stop'); Refresh-View } })
# 请求3：主动重扫当前打开的所有 claude 窗口，立刻登记新会话/剔除已关会话。
$refreshButton.Add_Click({ Invoke-UiAction $refreshButton '正在刷新会话列表' '会话列表已刷新' { Invoke-WatchdogCommand @('-Refresh'); Refresh-View } })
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

function Get-RowSession {
  param([int]$RowIndex)
  if ($RowIndex -lt 0 -or $RowIndex -ge $grid.Rows.Count) { return $null }
  $tag = $grid.Rows[$RowIndex].Tag
  if ($null -eq $tag) { return $null }
  $sessionId = [string]$tag
  if ($script:RowSessions.ContainsKey($sessionId)) { return $script:RowSessions[$sessionId] }
  return $null
}

# 单击某行：把该行会话信息显示到 hint，作为「当前选中」提示。轻量、可靠、不动窗口。
$grid.Add_CellClick({
  param($sender, $eventArgs)
  if ($eventArgs.RowIndex -lt 0) { return }
  $session = Get-RowSession -RowIndex $eventArgs.RowIndex
  if ($null -eq $session) { return }
  $modeText = if ($session.managed) { '受管' } else { '外部' }
  $hint.ForeColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
  $hint.Text = "选中：$($session.name)（$modeText）· $($session.cwd) · Claude=$($session.status) · 守护=$($session.decision)"
})

function Set-HintText {
  param([string]$Text, [ValidateSet('info','ok','warn')][string]$Level = 'info')
  $color = switch ($Level) {
    'ok'   { [System.Drawing.Color]::FromArgb(22, 101, 52) }
    'warn' { [System.Drawing.Color]::FromArgb(180, 83, 9) }
    default { [System.Drawing.Color]::FromArgb(30, 64, 175) }
  }
  $hint.ForeColor = $color
  $hint.Text = $Text
}

function Focus-SessionWindow {
  # best-effort 把对应 Claude 终端窗口拉到前台。受管会话窗口标题嵌了 8 位 sessionId 短码
  # （见 ClaudeWatchdog.ps1 Get-ManagedChildCommand；同时注入 CLAUDE_CODE_DISABLE_TERMINAL_TITLE
  # 防 claude 运行时改写标题，短码才持久可寻）。用 EnumWindows 按 HWND 枚举标题——
  # Windows Terminal 单进程多窗口，Process.MainWindowTitle 只反映活动窗口，按进程匹配不可靠。
  # 外部会话标题不可控、已关闭会话无窗口——匹配不到就在 hint 提示，不报错、不误聚焦别的窗口。
  param($Session)
  if ($null -eq $Session) { return }
  if (-not $Session.managed) {
    Set-HintText "$($Session.name) 是外部会话，窗口标题不可控，无法定位聚焦。" 'warn'
    return
  }
  $short = if ($Session.sessionId.Length -ge 8) { $Session.sessionId.Substring(0, 8) } else { $Session.sessionId }
  $needle = "[$short]"
  $handle = [ClaudeGuardDpiAwareness]::FindTopLevelWindowByTitleSubstring($needle)
  if ($handle -eq [System.IntPtr]::Zero) {
    Set-HintText "未找到 $($Session.name) 对应的窗口（可能已关闭，或正在恢复中）。" 'warn'
    return
  }
  if ([ClaudeGuardDpiAwareness]::IsIconic($handle)) {
    [void][ClaudeGuardDpiAwareness]::ShowWindow($handle, 9)  # SW_RESTORE
  }
  [void][ClaudeGuardDpiAwareness]::SetForegroundWindow($handle)
  Set-HintText "已聚焦到 $($Session.name) 的窗口。" 'ok'
}

# 双击某行：把对应终端窗口拉到前台（逻辑与右键菜单「聚焦窗口」共用）。
$grid.Add_CellDoubleClick({
  param($sender, $eventArgs)
  if ($eventArgs.RowIndex -lt 0) { return }
  Focus-SessionWindow (Get-RowSession -RowIndex $eventArgs.RowIndex)
})

# 请求1/2：行操作走右键菜单，不占按钮栏面积、语义贴「操作选中行」。
# 项：聚焦窗口 / 加入受管（仅外部会话可用）/ 关闭窗口（仅受管会话可用）。
$rowMenu = New-Object System.Windows.Forms.ContextMenuStrip
$menuFocus = $rowMenu.Items.Add('聚焦窗口')
$menuAdopt = $rowMenu.Items.Add('加入受管（重启纳管）')
$menuClose = $rowMenu.Items.Add('关闭窗口')
# 当前右键命中的会话，由 MouseDown 命中测试写入；菜单项点击时据此操作。
$script:MenuSession = $null

$grid.Add_MouseDown({
  param($sender, $eventArgs)
  if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
  $hit = $sender.HitTest($eventArgs.X, $eventArgs.Y)
  if ($hit.RowIndex -lt 0) { $script:MenuSession = $null; return }
  # 右键先选中命中行（与用户直觉一致），再据此设菜单项可用性。
  $sender.ClearSelection()
  $sender.Rows[$hit.RowIndex].Selected = $true
  $sender.CurrentCell = $sender.Rows[$hit.RowIndex].Cells[0]
  $session = Get-RowSession -RowIndex $hit.RowIndex
  $script:MenuSession = $session
  if ($null -eq $session) {
    $menuFocus.Enabled = $false; $menuAdopt.Enabled = $false; $menuClose.Enabled = $false
    return
  }
  # 外部会话→可「加入受管」；受管会话→可「关闭窗口」；聚焦对受管有效。
  # busy 的外部会话置灰：纳管是重启式的，打断跑到一半的回合会让 Claude Code 在 --resume 后
  # 自动补「继续」接着跑，用户看到的就是窗口里凭空多出一段对话（引擎侧也有同样守卫兜底）。
  $menuFocus.Enabled = [bool]$session.managed
  $isBusy = ([string]$session.status) -eq 'busy'
  $menuAdopt.Enabled = (-not [bool]$session.managed) -and (-not $isBusy)
  $menuAdopt.Text = if ($isBusy -and -not [bool]$session.managed) { '加入受管（该会话正在运行，请等它空闲）' } else { '加入受管' }
  $menuClose.Enabled = [bool]$session.managed
})
$grid.ContextMenuStrip = $rowMenu

$menuFocus.Add_Click({ Focus-SessionWindow $script:MenuSession })

$menuAdopt.Add_Click({
  $session = $script:MenuSession
  if ($null -eq $session -or [bool]$session.managed) { return }
  if (([string]$session.status) -eq 'busy') {
    [void][System.Windows.Forms.MessageBox]::Show(
      "「$($session.name)」正在运行中，暂不能纳管。`n`n纳管是重启式的：会打断它当前的回合，而恢复后 Claude Code 会自动补一句「继续」让它接着跑，你会看到窗口里凭空多出一段对话。`n`n请等它空闲（Claude 列显示 idle / 状态为「等待输入」）后再纳管。",
      '加入受管', 'OK', 'Information')
    return
  }
  # 文案如实描述后果：真正的代价不是「工作丢失」，而是被打断的回合会被自动接续
  # （Claude Code 的 --resume 行为，守护器无法抑制）。旧文案说「未保存的工作可能丢失」
  # 与实测不符，会让用户对纳管后窗口里多出的那段对话毫无预期。
  $confirm = [System.Windows.Forms.MessageBox]::Show(
    "将「$($session.name)」纳入守护：会先关闭它当前的窗口，再用同一会话重新打开一个受守护的窗口（未完成不停、崩溃自动续跑）。`n`n会话上下文完整保留。`n`n继续？",
    '加入受管', 'YesNo', 'Warning')
  if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
  $id = [string]$session.sessionId
  Invoke-UiAction $startButton '正在纳管会话' '会话已纳入守护' {
    $arguments = @('-AdoptExternal','-SessionId',$id)
    if ($skipPermissionsCheck.Checked) { $arguments += '-SkipPermissions' }
    Invoke-WatchdogCommand $arguments
    Refresh-View
  }
})

$menuClose.Add_Click({
  $session = $script:MenuSession
  if ($null -eq $session -or -not [bool]$session.managed) { return }
  $confirm = [System.Windows.Forms.MessageBox]::Show(
    "将关闭受管会话「$($session.name)」的窗口，并停止对它的守护（关闭后不会被自动拉起）。`n`n继续？",
    '关闭窗口', 'YesNo', 'Warning')
  if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
  $id = [string]$session.sessionId
  Invoke-UiAction $stopWatchButton '正在关闭窗口' '窗口已关闭' {
    Invoke-WatchdogCommand @('-CloseManaged','-SessionId',$id)
    Refresh-View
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
  $controlsToCheck = @($title, $subtitle, $watcherLabel, $grid, $hint, $skipPermissionsCheck) + @($startButton, $reopenButton, $startWatchButton, $stopWatchButton, $refreshButton, $logButton, $installButton, $removeButton)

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

  $buttons = @($startButton, $reopenButton, $startWatchButton, $stopWatchButton, $refreshButton, $logButton, $installButton, $removeButton)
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
