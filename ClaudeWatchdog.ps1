[CmdletBinding()]
param(
  [switch]$SelfTest,
  [switch]$CaptureCurrent,
  [switch]$Once,
  [switch]$Watch,
  [switch]$DryRun,
  [switch]$Stop,
  [switch]$StartHidden,
  [switch]$LaunchManaged,
  [string]$WorkingDirectory = '',
  [string]$Name = 'managed',
  [switch]$SkipPermissions,
  [string]$InitialPrompt = '',
  [switch]$InstallAutoStart,
  [switch]$RemoveAutoStart,
  [switch]$LibraryOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ScriptPath = $MyInvocation.MyCommand.Path
$StatePath = Join-Path $ScriptRoot 'watchdog-state.json'
$LogPath = Join-Path $ScriptRoot 'watchdog.log'
$HistoryPath = Join-Path $env:USERPROFILE '.claude\history.jsonl'
$script:ClaudePath = $null
function Reset-ClaudeExecutableCache { $script:ClaudePath = $null }
function Get-ClaudeExecutablePath {
  # claude 自动更新会短暂删除并重写 npm shim；缓存路径失效时重新解析，守护进程不能因此报废。
  # 优先 .cmd/.exe：npm 自更新时 .ps1 最先被删且被 PS 5.1 优先选中，2026-07-22 日志四次报废整轮监测。
  if (-not [string]::IsNullOrWhiteSpace($script:ClaudePath) -and (Test-Path -LiteralPath $script:ClaudePath)) { return $script:ClaudePath }

  # 第一层：Get-Command，但如果拿到 .ps1，改找同目录的 .cmd/.exe（更稳）
  $cmd = Get-Command claude -ErrorAction SilentlyContinue
  if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
    $preferred = $cmd.Source
    if ($preferred -match '\.ps1$') {
      $dir = Split-Path -Parent $preferred
      foreach ($ext in @('.cmd','.exe','.bat')) {
        $sibling = Join-Path $dir ("claude$ext")
        if (Test-Path -LiteralPath $sibling) { $preferred = $sibling; break }
      }
    }
    if (Test-Path -LiteralPath $preferred) {
      $script:ClaudePath = $preferred
      return $script:ClaudePath
    }
  }

  # 第二层：where.exe 查找 PATH（返回多行，挑第一个非 .ps1 的）
  $whereOutput = & where.exe claude 2>$null
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($whereOutput)) {
    $paths = @($whereOutput -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $preferred = @($paths | Where-Object { $_ -notmatch '\.ps1$' } | Select-Object -First 1)
    if ($preferred.Count -eq 0) { $preferred = @($paths | Select-Object -First 1) }
    if ($preferred.Count -gt 0 -and (Test-Path -LiteralPath $preferred[0])) {
      $script:ClaudePath = $preferred[0]
      return $script:ClaudePath
    }
  }

  # 第三层：常见安装位置探测（npm 全局安装 + npx cache）
  $candidatePaths = @(
    (Join-Path $env:APPDATA 'npm\claude.cmd'),
    (Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'),
    (Join-Path $env:LOCALAPPDATA 'npm-cache\_npx\*\node_modules\.bin\claude.cmd')
  )
  foreach ($pattern in $candidatePaths) {
    $resolved = @(Resolve-Path -Path $pattern -ErrorAction SilentlyContinue)
    if ($resolved.Count -gt 0 -and (Test-Path -LiteralPath $resolved[0].Path)) {
      $script:ClaudePath = $resolved[0].Path
      return $script:ClaudePath
    }
  }

  throw "无法找到 claude 可执行文件（已尝试 Get-Command、where.exe、常见安装位置）。请确保 Claude Code 已正确安装。"
}

function ConvertTo-Win32Argument {
  # 按 CommandLineToArgvW 规则转义单个参数：仅在含空白/引号时加引号，
  # 引号前的反斜杠翻倍，内嵌引号用 \" 转义。WinPS 5.1 没有 ArgumentList，只能手拼 Arguments 字符串。
  param([string]$Value)
  if ($Value -notmatch '[\s"]') { return $Value }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  $backslashes = 0
  foreach ($ch in $Value.ToCharArray()) {
    if ($ch -eq '\') { $backslashes++; continue }
    if ($ch -eq '"') {
      [void]$sb.Append('\' * ($backslashes * 2 + 1)); [void]$sb.Append('"'); $backslashes = 0; continue
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\' * $backslashes); $backslashes = 0 }
    [void]$sb.Append($ch)
  }
  [void]$sb.Append('\' * ($backslashes * 2))
  [void]$sb.Append('"')
  return $sb.ToString()
}

function Invoke-ClaudeCli {
  # 用 System.Diagnostics.Process 分离 stdout/stderr：WinPS 5.1 的 2>&1 会把 stderr 包成 ErrorRecord
  # 塞进 stdout，任何一行 npm/node warning 都会污染 JSON 解析（历史事故：'Invalid JSON primitive: 4642dcc9-...'）。
  # 失败时清缓存重试一次，兜住 npm 自更新窗口内的 shim 短暂缺失。
  # 关键约束：WinPS 5.1 跑在 .NET Framework 4.8，ProcessStartInfo 没有 ArgumentList，只有 Arguments 字符串；
  # 且 UseShellExecute=$false 无法直接跑 .cmd/.bat（非 PE 映像），必须经 cmd.exe /d /s /c 转发。
  param([string[]]$Arguments, [int]$TimeoutSeconds = 30)
  $attempt = 0
  $lastError = $null
  while ($attempt -lt 2) {
    $attempt++
    $proc = $null
    $claudeExe = Get-ClaudeExecutablePath
    $argLine = ($Arguments | ForEach-Object { ConvertTo-Win32Argument ([string]$_) }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($claudeExe -match '\.(cmd|bat)$') {
      # cmd.exe /s 的规则：剥掉整串最外层的一对引号，中间原样保留，故整条命令再包一层引号。
      $inner = (ConvertTo-Win32Argument $claudeExe) + ' ' + $argLine
      $psi.FileName = 'cmd.exe'
      $psi.Arguments = '/d /s /c "' + $inner + '"'
    } else {
      $psi.FileName = $claudeExe
      $psi.Arguments = $argLine
    }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
      [void]$proc.Start()
      $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
      $stderrTask = $proc.StandardError.ReadToEndAsync()
      if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        try { $proc.Kill() } catch { }
        throw "claude $($Arguments -join ' ') 超时（$TimeoutSeconds 秒）"
      }
      [void]$stdoutTask.Wait()
      [void]$stderrTask.Wait()
      $stdout = $stdoutTask.Result
      $stderr = $stderrTask.Result
      $exit = $proc.ExitCode
      if ($exit -ne 0) { throw "claude $($Arguments -join ' ') 退出码 $exit：$stderr" }
      return [pscustomobject]@{ stdout=$stdout; stderr=$stderr; exitCode=$exit }
    } catch {
      $lastError = $_
      # 只有第一次失败时清缓存重试；PowerShell CommandNotFoundException + npm shim 内部路径失效都归此类。
      Reset-ClaudeExecutableCache
      if ($attempt -ge 2) { throw }
    } finally {
      if ($null -ne $proc) { $proc.Dispose() }
    }
  }
  throw $lastError
}
$ManagedStateRoot = Join-Path $ScriptRoot 'managed-state'
$ManagedPromptPath = Join-Path $ScriptRoot 'managed-system-prompt.txt'
$ManagedHookPath = Join-Path $ScriptRoot 'ManagedStopHook.ps1'
$ManagedSettingsPath = Join-Path $ScriptRoot 'watchdog-settings.json'
$AutoStartTaskName = 'Claude Guard Watchdog'
$ManagedResumePrompt = '守护器检测到原 Claude 进程意外退出，已按原会话恢复。请核对最初的任务目标和当前实际进度（检查文件、命令输出、测试或日志），只继续未完成的部分，不要重复已完成的步骤。如果任务其实已经完成，验证后按守护协议输出完成标记；如果必须由用户处理才能继续，按协议输出阻塞标记。'

function Write-WatchLog {
  param([string]$Message, [string]$Level = 'INFO')
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
  Write-Host $line
}

function Get-DefaultState {
  [pscustomobject]@{
    version = 1
    pollSeconds = 5
    graceSeconds = 90
    stallMinutes = 20
    maxAttempts = 3
    watcherPid = $null
    watcherStartTime = $null
    sessions = @()
  }
}

function Read-WatchState {
  if (-not (Test-Path -LiteralPath $StatePath)) { return Get-DefaultState }
  $raw = Get-Content -Raw -LiteralPath $StatePath
  if ([string]::IsNullOrWhiteSpace($raw)) { return Get-DefaultState }
  $state = $raw | ConvertFrom-Json
  if ($state -is [array] -or $null -eq $state.PSObject.Properties['sessions']) {
    Write-WatchLog '状态文件格式无效，已从空状态重新登记。' 'WARN'
    return Get-DefaultState
  }
  if ($null -eq $state.sessions) { $state.sessions = @() }
  if ([int]$state.pollSeconds -gt 5) { $state.pollSeconds = 5 }
  if ($null -eq $state.PSObject.Properties['watcherStartTime']) { $state | Add-Member -NotePropertyName watcherStartTime -NotePropertyValue $null }
  foreach ($session in @($state.sessions)) {
    if ($null -eq $session.PSObject.Properties['transcriptPath']) { $session | Add-Member -NotePropertyName transcriptPath -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['resumeProcessId']) { $session | Add-Member -NotePropertyName resumeProcessId -NotePropertyValue $null }
    if ($null -eq $session.PSObject.Properties['resumeAttempts']) { $session | Add-Member -NotePropertyName resumeAttempts -NotePropertyValue 0 }
    if ($null -eq $session.PSObject.Properties['managed']) { $session | Add-Member -NotePropertyName managed -NotePropertyValue $false }
    if ($null -eq $session.PSObject.Properties['managedStatePath']) { $session | Add-Member -NotePropertyName managedStatePath -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['hookPhase']) { $session | Add-Member -NotePropertyName hookPhase -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['hookIterations']) { $session | Add-Member -NotePropertyName hookIterations -NotePropertyValue 0 }
    if ($null -eq $session.PSObject.Properties['hookReason']) { $session | Add-Member -NotePropertyName hookReason -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['autoResume']) { $session | Add-Member -NotePropertyName autoResume -NotePropertyValue $false }
    if ($null -eq $session.PSObject.Properties['lastStatus']) { $session | Add-Member -NotePropertyName lastStatus -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['lastCommand']) { $session | Add-Member -NotePropertyName lastCommand -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['lastDecision']) { $session | Add-Member -NotePropertyName lastDecision -NotePropertyValue '' }
    if ($null -eq $session.PSObject.Properties['absentSince']) { $session | Add-Member -NotePropertyName absentSince -NotePropertyValue $null }
    if ($null -eq $session.PSObject.Properties['lastSeen']) { $session | Add-Member -NotePropertyName lastSeen -NotePropertyValue '' }
  }
  return $state
}

function Write-WatchState {
  param($State)
  $tempPath = "$StatePath.tmp.$PID"
  $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tempPath -Encoding UTF8
  Move-Item -LiteralPath $tempPath -Destination $StatePath -Force
}

function Get-ManagedStatePath {
  param([string]$SessionId)
  if (-not (Test-Path -LiteralPath $ManagedStateRoot)) { New-Item -Path $ManagedStateRoot -ItemType Directory -Force | Out-Null }
  return Join-Path $ManagedStateRoot "$SessionId.json"
}

function Read-ManagedManifest {
  param([string]$SessionId)
  $path = Get-ManagedStatePath $SessionId
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  try { return Get-Content -Raw -LiteralPath $path | ConvertFrom-Json } catch { return $null }
}

function Write-ManagedManifest {
  param($Manifest)
  $path = Get-ManagedStatePath ([string]$Manifest.sessionId)
  $temp = "$path.tmp.$PID"
  $Manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
  Move-Item -LiteralPath $temp -Destination $path -Force
  return $path
}

function Ensure-ManagedSettings {
  if (-not (Test-Path -LiteralPath $ManagedHookPath)) { throw "缺少 Stop Hook：$ManagedHookPath" }
  if (-not (Test-Path -LiteralPath $ManagedPromptPath)) { throw "缺少受管系统提示：$ManagedPromptPath" }
  $hookCommand = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $ManagedHookPath + '"'
  $settings = [ordered]@{
    hooks = [ordered]@{
      UserPromptSubmit = @(
        [ordered]@{
          hooks = @([ordered]@{ type='command'; command=($hookCommand + ' -MarkStart') })
        }
      )
      Stop = @(
        [ordered]@{
          hooks = @([ordered]@{ type='command'; command=$hookCommand })
        }
      )
    }
  }
  $temp = "$ManagedSettingsPath.tmp.$PID"
  $settings | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
  Move-Item -LiteralPath $temp -Destination $ManagedSettingsPath -Force
  return $ManagedSettingsPath
}

function Get-ClaudeAgents {
  # 走 Invoke-ClaudeCli：stdout 与 stderr 严格分离，JSON 只从纯净 stdout 解析，
  # 且调用失败会清缓存重试一次（兜 npm 自更新窗口）。
  $result = Invoke-ClaudeCli -Arguments @('agents','--json')
  $text = [string]$result.stdout
  if ([string]::IsNullOrWhiteSpace($text)) { return }
  $parsed = ConvertFrom-Json -InputObject $text
  foreach ($agent in @($parsed)) { Write-Output $agent }
}

function Get-LatestClaudeCommands {
  $commands = @{}
  if (-not (Test-Path -LiteralPath $HistoryPath)) { return $commands }

  Get-Content -LiteralPath $HistoryPath -Tail 5000 | ForEach-Object {
    try {
      $entry = $_ | ConvertFrom-Json
      if ([string]::IsNullOrWhiteSpace([string]$entry.sessionId)) { return }
      $display = [string]$entry.display
      $command = $null
      $active = $true
      if ($display -match '^/loop(\s|$)') {
        $command = 'loop'
        if ($display -match '^/loop\s+(cancel|stop|off)(\s|$)') { $active = $false }
      } elseif ($display -match '^/goal(\s|$)') {
        $command = 'goal'
      }
      if ($null -ne $command) {
        $commands[[string]$entry.sessionId] = [pscustomobject]@{
          command = $command
          active = $active
          timestamp = $entry.timestamp
        }
      }
    } catch {
      # A malformed history line must not stop monitoring other sessions.
    }
  }
  return $commands
}

function Get-ProcessSnapshot {
  foreach ($process in @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name, CommandLine)) {
    Write-Output $process
  }
}

function Test-DescendantAlive {
  param([int]$ParentPid, [object[]]$Processes)
  if ($ParentPid -le 0) { return $false }
  $queue = [System.Collections.Generic.Queue[int]]::new()
  $visited = @{}
  $queue.Enqueue($ParentPid)
  while ($queue.Count -gt 0) {
    $current = $queue.Dequeue()
    if ($visited.ContainsKey([string]$current)) { continue }
    $visited[[string]$current] = $true
    foreach ($child in @($Processes | Where-Object { [int]$_.ParentProcessId -eq $current })) {
      if ([int]$child.ProcessId -ne $PID) { return $true }
      $queue.Enqueue([int]$child.ProcessId)
    }
  }
  return $false
}

function Get-WatcherProcess {
  param($WatcherPid, $WatcherStartTime)
  if ($null -eq $WatcherPid) { return $null }
  $process = Get-Process -Id ([int]$WatcherPid) -ErrorAction SilentlyContinue
  if ($null -eq $process) { return $null }
  if ([string]$process.ProcessName -notmatch '^powershell$|^pwsh$') { return $null }
  if (-not [string]::IsNullOrWhiteSpace([string]$WatcherStartTime)) {
    if ($process.StartTime.ToString('o') -ne [string]$WatcherStartTime) { return $null }
  }
  return $process
}

function Get-WatchDecision {
  param(
    [bool]$IsLive = $false,
    [string]$ClaudeStatus = '',
    [bool]$HasLoop = $false,
    [bool]$HasChild = $false,
    [double]$AbsentSeconds = 0,
    [bool]$AutoResume = $false,
    [int]$Attempts = 0,
    [int]$MaxAttempts = 3,
    [double]$NoProgressSeconds = 0,
    [double]$StallSeconds = 1200
  )

  if ($IsLive) {
    if ($ClaudeStatus -eq 'busy' -and $NoProgressSeconds -ge $StallSeconds) { return 'SuspectedStuck' }
    if ($ClaudeStatus -eq 'busy') { return 'Working' }
    if ($HasLoop) { return 'ScheduledSleep' }
    return 'Waiting'
  }
  # 孤儿子进程（claude 的常驻 shell host、未结束的后台命令）只在礼让窗口内推迟恢复；
  # 超过 240 秒仍不放行会让一个卡死的子进程永久压制恢复，守护目标反而落空。
  if ($HasChild -and $AbsentSeconds -lt 240) { return 'BackgroundWork' }
  if (-not $AutoResume) { return 'NeedsUser' }
  if ($AbsentSeconds -lt 90) { return 'Grace' }
  if ($Attempts -ge $MaxAttempts) { return 'NeedsUser' }
  return 'Resume'
}

function Get-OptionalProperty {
  param($Object, [string]$PropertyName, $DefaultValue = $null)
  if ($null -eq $Object) { return $DefaultValue }
  $property = $Object.PSObject.Properties[$PropertyName]
  if ($null -eq $property -or $null -eq $property.Value) { return $DefaultValue }
  return $property.Value
}

function Add-CurrentSessions {
  param($State, [object[]]$Agents, [switch]$Quiet)
  foreach ($agent in $Agents) {
    $sessionId = [string](Get-OptionalProperty $agent 'sessionId' '')
    $agentPid = [int](Get-OptionalProperty $agent 'pid' 0)
    if ([string]::IsNullOrWhiteSpace($sessionId) -or $agentPid -le 0) { continue }
    $agentName = [string](Get-OptionalProperty $agent 'name' "session-$($sessionId.Substring(0,8))")
    $agentCwd = [string](Get-OptionalProperty $agent 'cwd' '')
    $agentKind = [string](Get-OptionalProperty $agent 'kind' 'unknown')
    $agentStatus = [string](Get-OptionalProperty $agent 'status' 'unknown')
    $manifest = Read-ManagedManifest $sessionId
    $isManaged = $null -ne $manifest -and [bool]$manifest.managed
    $isPaused = $null -ne $manifest -and -not [bool]$manifest.managed
    $managedStatePath = if ($isManaged) { Get-ManagedStatePath $sessionId } else { '' }
    $existing = @($State.sessions | Where-Object { [string]$_.sessionId -eq $sessionId } | Select-Object -First 1)
    if ($existing.Count -gt 0) {
      $existing[0].pid = $agentPid
      $existing[0].name = $agentName
      $existing[0].cwd = $agentCwd
      $existing[0].kind = $agentKind
      if ($isManaged) {
        $existing[0].managed = $true
        $existing[0].managedStatePath = $managedStatePath
        $existing[0].autoResume = $true
      } else {
        $existing[0].autoResume = $false
      }
      continue
    }
    $State.sessions = @($State.sessions) + [pscustomobject]@{
      sessionId = $sessionId
      name = $agentName
      cwd = $agentCwd
      pid = $agentPid
      kind = $agentKind
      transcriptPath = ''
      managed = $isManaged
      managedStatePath = $managedStatePath
      hookPhase = if ($isManaged) { [string]$manifest.phase } else { '' }
      hookIterations = if ($isManaged) { [int]$manifest.iterations } else { 0 }
      hookReason = if ($isManaged) { [string]$manifest.reason } else { '' }
      autoResume = $isManaged
      resumeAttempts = 0
      resumeProcessId = $null
      absentSince = $null
      lastSeen = (Get-Date).ToString('o')
      lastStatus = $agentStatus
      lastCommand = ''
      lastDecision = ''
    }
    $scope = if ($isManaged) { '受管会话，允许恢复' } elseif ($isPaused) { '已暂停，不自动恢复' } else { '外部会话，仅观察' }
    if (-not $Quiet) { Write-WatchLog "已登记会话 $agentName ($sessionId)：$scope。" }
  }
  return $State
}

function Remove-ClosedExternalSessions {
  param($State, [hashtable]$LiveSessionIds)
  $State.sessions = @($State.sessions | Where-Object {
    [bool]$_.managed -or $LiveSessionIds.ContainsKey([string]$_.sessionId)
  })
  return $State
}

function ConvertTo-SingleQuotedLiteral {
  param([string]$Value)
  return "'" + $Value.Replace("'", "''") + "'"
}

function Get-ManagedChildCommand {
  param(
    [string]$Cwd,
    [string]$SessionId,
    [string]$SettingsPath,
    [string]$DisplayName,
    [bool]$SkipPermissions = $false,
    [string]$Prompt = '',
    [bool]$IsResume = $false
  )
  $cwdLiteral = ConvertTo-SingleQuotedLiteral $Cwd
  $claudeLiteral = ConvertTo-SingleQuotedLiteral (Get-ClaudeExecutablePath)
  $sessionLiteral = ConvertTo-SingleQuotedLiteral $SessionId
  $settingsLiteral = ConvertTo-SingleQuotedLiteral $SettingsPath
  $promptPathLiteral = ConvertTo-SingleQuotedLiteral $ManagedPromptPath
  $nameLiteral = ConvertTo-SingleQuotedLiteral $DisplayName
  $permissionArg = if ($SkipPermissions) { ' --dangerously-skip-permissions' } else { '' }
  $sharedArgs = "--settings $settingsLiteral --append-system-prompt `$managedPrompt --name $nameLiteral$permissionArg"

  $lines = @(
    "`$Host.UI.RawUI.WindowTitle='Claude 守护会话'",
    "`$env:CLAUDE_WATCHDOG_MANAGED='1'",
    "Set-Location -LiteralPath $cwdLiteral",
    "`$managedPrompt = Get-Content -Raw -LiteralPath $promptPathLiteral"
  )
  # v2.1.216 实测：交互模式带 positional prompt 会进入不持久化转写、不注册 agents 的畸形路径，
  # 且无转写会让 Stop Hook 的空输出检测全部误判为渠道故障。
  # 因此改两段式：带任务时先用 -p 无头跑完（Stop Hook 在 -p 内照常逼完成），再在同一窗口 --resume 进交互常驻。
  if (-not [string]::IsNullOrWhiteSpace($Prompt)) {
    $promptLiteral = ConvertTo-SingleQuotedLiteral $Prompt
    $phaseAFlag = if ($IsResume) { "--resume $sessionLiteral" } else { "--session-id $sessionLiteral" }
    $lines += "Write-Host '守护任务执行中（无头阶段），完成后进入交互模式...' -ForegroundColor Cyan"
    $lines += "& $claudeLiteral -p $phaseAFlag $sharedArgs $promptLiteral"
    $lines += "& $claudeLiteral --resume $sessionLiteral $sharedArgs"
  } elseif ($IsResume) {
    $lines += "& $claudeLiteral --resume $sessionLiteral $sharedArgs"
  } else {
    $lines += "& $claudeLiteral --session-id $sessionLiteral $sharedArgs"
  }
  $lines += "exit `$LASTEXITCODE"
  return $lines -join "`n"
}

function Start-ManagedConsole {
  param([string]$ChildCommand)
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ChildCommand))
  # 不能用 cmd /c start 或 Start-Process：面板/守护器都在隐藏 powershell 里运行，
  # STARTUPINFO 的 SW_HIDE 会一路传染到新控制台（2026-07-22 e2e 实测 MainWindowHandle=0）。
  # WScript.Shell.Run 的第二参数强制 SW_SHOWNORMAL，从任何隐藏上下文都能弹出真实可见窗口。
  $shell = New-Object -ComObject WScript.Shell
  $launch = "powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
  [void]$shell.Run($launch, 1, $false)
  # WScript.Run 拿不到子进程 PID；恢复判活一律以 claude agents 注册为准（resumeProcessId 弃用）。
  return $null
}

function Start-ManagedClaude {
  param([string]$Cwd, [string]$DisplayName = 'managed', [bool]$SkipPermissions = $false, [string]$InitialPrompt = '')
  if ([string]::IsNullOrWhiteSpace($Cwd) -or -not (Test-Path -LiteralPath $Cwd -PathType Container)) { throw "工作目录不存在：$Cwd" }
  $resolvedCwd = (Resolve-Path -LiteralPath $Cwd).Path
  $settingsPath = Ensure-ManagedSettings
  $sessionId = [guid]::NewGuid().ToString()
  $safeName = if ([string]::IsNullOrWhiteSpace($DisplayName)) { "guard-$($sessionId.Substring(0,8))" } else { $DisplayName }
  $manifest = [pscustomobject]@{
    sessionId = $sessionId
    managed = $true
    name = $safeName
    cwd = $resolvedCwd
    phase = 'idle'
    reason = ''
    iterations = 0
    startedAt = (Get-Date).ToString('o')
    updatedAt = (Get-Date).ToString('o')
    launcherProcessId = $null
    autoResume = $true
    skipPermissions = $SkipPermissions
  }
  $manifestPath = Write-ManagedManifest $manifest

  $childCommand = Get-ManagedChildCommand -Cwd $resolvedCwd -SessionId $sessionId -SettingsPath $settingsPath -DisplayName $safeName -SkipPermissions $SkipPermissions -Prompt $InitialPrompt -IsResume $false
  Start-ManagedConsole -ChildCommand $childCommand | Out-Null
  $manifest.updatedAt = (Get-Date).ToString('o')
  Write-ManagedManifest $manifest | Out-Null
  return [pscustomobject]@{ sessionId=$sessionId; manifestPath=$manifestPath; name=$safeName; cwd=$resolvedCwd; skipPermissions=$SkipPermissions }
}

function Start-HiddenWatcher {
  $state = Read-WatchState
  $existing = Get-WatcherProcess $state.watcherPid $state.watcherStartTime
  if ($null -ne $existing) { return [pscustomobject]@{ started=$false; pid=[int]$existing.Id } }

  $scriptLiteral = ConvertTo-SingleQuotedLiteral $ScriptPath
  $childCommand = "& $scriptLiteral -Watch"
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childCommand))
  $process = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded -WindowStyle Hidden -PassThru
  for ($attempt = 0; $attempt -lt 20; $attempt++) {
    Start-Sleep -Milliseconds 250
    $startedState = Read-WatchState
    if ([int]$startedState.watcherPid -eq [int]$process.Id -and $null -ne (Get-WatcherProcess $startedState.watcherPid $startedState.watcherStartTime)) {
      return [pscustomobject]@{ started=$true; pid=[int]$process.Id }
    }
  }
  throw '后台 Watchdog 启动后未在 5 秒内登记。'
}

function Get-AutoStartAction {
  return "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" -StartHidden"
}

function Install-WatchdogAutoStart {
  $output = & schtasks.exe /Create /SC ONLOGON /TN $AutoStartTaskName /TR (Get-AutoStartAction) /F /RL LIMITED 2>&1
  if ($LASTEXITCODE -ne 0) { throw "安装登录后自启动失败：$($output -join ' ')" }
  Write-WatchLog '已安装登录后自动启动。'
}

function Remove-WatchdogAutoStart {
  $output = & schtasks.exe /Delete /TN $AutoStartTaskName /F 2>&1
  if ($LASTEXITCODE -ne 0 -and ($output -join ' ') -notmatch 'does not exist|不存在') { throw "移除登录后自启动失败：$($output -join ' ')" }
  Write-WatchLog '已移除登录后自动启动。'
}

function Start-ResumeSession {
  param($Session)
  if (-not [bool]$Session.managed) { throw "会话 $($Session.name) 不是受管会话，不支持自动恢复。" }
  $manifest = Read-ManagedManifest ([string]$Session.sessionId)
  $skipPermissions = $false
  if ($null -ne $manifest -and $null -ne $manifest.PSObject.Properties['skipPermissions']) { $skipPermissions = [bool]$manifest.skipPermissions }
  # 恢复必须携带续行 prompt：--resume 只装回上下文，没有新回合就永远不会触发 Stop Hook。
  $childCommand = Get-ManagedChildCommand -Cwd ([string]$Session.cwd) -SessionId ([string]$Session.sessionId) -SettingsPath (Ensure-ManagedSettings) -DisplayName ([string]$Session.name) -SkipPermissions $skipPermissions -Prompt $ManagedResumePrompt -IsResume $true
  return Start-ManagedConsole -ChildCommand $childCommand
}

function Get-StateLabel {
  param([string]$Decision)
  $labels = @{
    Working = '工作中'
    ScheduledSleep = '定时休眠'
    Waiting = '等待输入'
    BackgroundWork = '后台任务仍在运行'
    Grace = '暂时失联，等待复查'
    Resume = '准备恢复'
    NeedsUser = '需要用户处理'
    SuspectedStuck = '疑似卡住'
    Complete = '已完成'
  }
  if ($labels.ContainsKey($Decision)) { return $labels[$Decision] }
  return $Decision
}

function Resolve-ManagedDecision {
  param([string]$Decision, [string]$HookPhase, [string]$ClaudeStatus)
  if ($HookPhase -eq 'complete' -and $ClaudeStatus -ne 'busy') { return 'Complete' }
  if ($HookPhase -eq 'needs_user') { return 'NeedsUser' }
  if ($HookPhase -eq 'continuing' -and $Decision -eq 'Waiting') { return 'Working' }
  return $Decision
}

function Invoke-WatchCycle {
  param($State, [switch]$WhatIfOnly)

  try {
    $agents = @(Get-ClaudeAgents)
    $commands = Get-LatestClaudeCommands
    $processes = @(Get-ProcessSnapshot)
  } catch {
    Write-WatchLog "本轮监测失败，未对任何会话执行恢复：$($_.Exception.Message)" 'ERROR'
    return $State
  }

  $State = Add-CurrentSessions -State $State -Agents $agents

  $agentMap = @{}
  foreach ($agent in $agents) {
    $agentSessionId = [string](Get-OptionalProperty $agent 'sessionId' '')
    if (-not [string]::IsNullOrWhiteSpace($agentSessionId)) { $agentMap[$agentSessionId] = $agent }
  }
  $State = Remove-ClosedExternalSessions -State $State -LiveSessionIds $agentMap
  $now = Get-Date

  foreach ($session in @($State.sessions)) {
    $sessionId = [string]$session.sessionId
    $isLive = $agentMap.ContainsKey($sessionId)
    $hasLoop = $false
    if ($commands.ContainsKey($sessionId)) {
      $session.lastCommand = [string]$commands[$sessionId].command
      $hasLoop = $commands[$sessionId].command -eq 'loop' -and [bool]$commands[$sessionId].active
    }
    $manifest = Read-ManagedManifest $sessionId
    if ($null -ne $manifest -and [bool]$manifest.managed) {
      $session.managed = $true
      $session.managedStatePath = Get-ManagedStatePath $sessionId
      $session.autoResume = $true
      $session.hookPhase = [string]$manifest.phase
      $session.hookIterations = [int]$manifest.iterations
      $session.hookReason = [string]$manifest.reason
    } elseif ($null -ne $manifest -and -not [bool]$manifest.managed) {
      $session.managed = $false
      $session.autoResume = $false
      $session.hookPhase = 'paused'
      $session.hookIterations = 0
      $session.hookReason = '用户暂停守护'
    } elseif ([bool]$session.managed -and -not [string]::IsNullOrWhiteSpace([string]$session.managedStatePath) -and -not (Test-Path -LiteralPath $session.managedStatePath)) {
      $session.managed = $false
      $session.autoResume = $false
      $session.hookPhase = ''
      $session.hookIterations = 0
      $session.hookReason = ''
    }

    $hasChild = $false
    $absentSeconds = 0
    $noProgressSeconds = 0
    $claudeStatus = ''
    if ($isLive) {
      $agent = $agentMap[$sessionId]
      $session.pid = [int](Get-OptionalProperty $agent 'pid' $session.pid)
      $session.name = [string](Get-OptionalProperty $agent 'name' $session.name)
      $session.cwd = [string](Get-OptionalProperty $agent 'cwd' $session.cwd)
      $session.kind = [string](Get-OptionalProperty $agent 'kind' 'unknown')
      $session.lastSeen = $now.ToString('o')
      $session.lastStatus = [string](Get-OptionalProperty $agent 'status' 'unknown')
      $session.absentSince = $null
      $session.resumeProcessId = $null
      $session.resumeAttempts = 0
      $claudeStatus = [string](Get-OptionalProperty $agent 'status' 'unknown')
      if ([string]::IsNullOrWhiteSpace([string]$session.transcriptPath)) {
        $transcript = Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.claude\projects') -Recurse -File -Filter "$sessionId.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $transcript) { $session.transcriptPath = $transcript.FullName }
      }
      if (-not [string]::IsNullOrWhiteSpace([string]$session.transcriptPath) -and (Test-Path -LiteralPath $session.transcriptPath)) {
        $noProgressSeconds = ($now - (Get-Item -LiteralPath $session.transcriptPath).LastWriteTime).TotalSeconds
      }
    } else {
      $hasChild = Test-DescendantAlive -ParentPid ([int]$session.pid) -Processes $processes
      if ($null -ne $session.resumeProcessId) {
        $resumeProcess = Get-Process -Id ([int]$session.resumeProcessId) -ErrorAction SilentlyContinue
        if ($null -ne $resumeProcess) { $hasChild = $true } else { $session.resumeProcessId = $null }
      }
      if ($null -eq $session.absentSince) { $session.absentSince = $now.ToString('o') }
      $absentSeconds = ($now - [datetime]::Parse([string]$session.absentSince)).TotalSeconds
    }

    $decision = Get-WatchDecision -IsLive $isLive -ClaudeStatus $claudeStatus -HasLoop $hasLoop -HasChild $hasChild -AbsentSeconds $absentSeconds -AutoResume ([bool]$session.autoResume) -Attempts ([int]$session.resumeAttempts) -MaxAttempts ([int]$State.maxAttempts) -NoProgressSeconds $noProgressSeconds -StallSeconds ([int]$State.stallMinutes * 60)
    if ([bool]$session.managed) {
      $decision = Resolve-ManagedDecision -Decision $decision -HookPhase ([string]$session.hookPhase) -ClaudeStatus $claudeStatus
    }
    if ($decision -eq 'Resume') {
      if ($WhatIfOnly) {
        Write-WatchLog "Dry Run：会话 $($session.name) 已满足恢复条件，但未启动 Claude。" 'WARN'
      } else {
        try {
          Start-ResumeSession -Session $session | Out-Null
          $session.resumeProcessId = $null
          $session.resumeAttempts = [int]$session.resumeAttempts + 1
          # WScript 启动拿不到 PID；重置 absentSince 让 90 秒 Grace 期重新计时，
          # 给 claude 足够时间启动并注册进 agents，避免在注册前重复拉起第二个终端。
          $session.absentSince = $now.ToString('o')
          $decision = 'Grace'
          Write-WatchLog "会话 $($session.name) 已失联，正在可见终端中恢复原 sessionId（第 $($session.resumeAttempts) 次）。" 'WARN'
        } catch {
          $session.resumeAttempts = [int]$session.resumeAttempts + 1
          $session.absentSince = $now.ToString('o')
          $decision = if ([int]$session.resumeAttempts -ge [int]$State.maxAttempts) { 'NeedsUser' } else { 'Grace' }
          Write-WatchLog "会话 $($session.name) 恢复启动失败（第 $($session.resumeAttempts) 次）：$($_.Exception.Message)" 'ERROR'
        }
      }
    }

    if ([string]$session.lastDecision -ne $decision) {
      Write-WatchLog "会话 $($session.name)：$(Get-StateLabel $decision)；Claude 状态=$claudeStatus；最近命令=$($session.lastCommand)。"
      $session.lastDecision = $decision
    }
  }

  Write-WatchState $State
  return $State
}

# 点源加载（供测试或复用函数库）时提前返回，不触发任何执行分支。
if ($LibraryOnly) { return }

if ($SelfTest) {
  $cases = @(
    @{ Args = @{ IsLive=$true; ClaudeStatus='busy'; HasLoop=$false }; Expected='Working' },
    @{ Args = @{ IsLive=$true; ClaudeStatus='idle'; HasLoop=$true }; Expected='ScheduledSleep' },
    @{ Args = @{ IsLive=$true; ClaudeStatus='idle'; HasLoop=$false }; Expected='Waiting' },
    @{ Args = @{ IsLive=$true; ClaudeStatus='busy'; HasLoop=$false; NoProgressSeconds=1300; StallSeconds=1200 }; Expected='SuspectedStuck' },
    @{ Args = @{ IsLive=$false; HasChild=$true }; Expected='BackgroundWork' },
    @{ Args = @{ IsLive=$false; HasChild=$true; AbsentSeconds=100; AutoResume=$true }; Expected='BackgroundWork' },
    @{ Args = @{ IsLive=$false; HasChild=$true; AbsentSeconds=300; AutoResume=$true; Attempts=0; MaxAttempts=3 }; Expected='Resume' },
    @{ Args = @{ IsLive=$false; HasChild=$false; AbsentSeconds=30; AutoResume=$true }; Expected='Grace' },
    @{ Args = @{ IsLive=$false; HasChild=$false; AbsentSeconds=120; AutoResume=$true; Attempts=0; MaxAttempts=3 }; Expected='Resume' },
    @{ Args = @{ IsLive=$false; HasChild=$false; AbsentSeconds=120; AutoResume=$true; Attempts=3; MaxAttempts=3 }; Expected='NeedsUser' }
  )
  $passed = 0
  foreach ($case in $cases) {
    $arguments = $case.Args
    $actual = Get-WatchDecision @arguments
    if ($actual -ne $case.Expected) { throw "Expected $($case.Expected), got $actual" }
    $passed++
  }
  $settingsCheck = Ensure-ManagedSettings
  $settingsObject = Get-Content -Raw -LiteralPath $settingsCheck | ConvertFrom-Json
  if ([string]$settingsObject.hooks.Stop[0].hooks[0].type -ne 'command') { throw 'Managed settings hook type mismatch' }
  if ([string]$settingsObject.hooks.Stop[0].hooks[0].command -notmatch 'ManagedStopHook\.ps1') { throw 'Managed settings hook path missing' }
  if ([string]$settingsObject.hooks.UserPromptSubmit[0].hooks[0].command -notmatch '-MarkStart') { throw 'UserPromptSubmit must mark task start, or completed sessions crash-killed mid-new-task never resume' }
  if ((Get-AutoStartAction) -notmatch 'ClaudeWatchdog\.ps1.*-StartHidden') { throw 'autostart action mismatch' }
  $passed++
  $partialAgent = [pscustomobject]@{ pid=123; sessionId='partial-session' }
  if ((Get-OptionalProperty $partialAgent 'status' 'unknown') -ne 'unknown') { throw 'missing agent status fallback failed' }
  $passed++
  if ([int](Get-DefaultState).pollSeconds -ne 5) { throw 'default live refresh interval must be 5 seconds' }
  $passed++
  if ((Resolve-ManagedDecision -Decision 'Resume' -HookPhase 'complete' -ClaudeStatus '') -ne 'Complete') { throw 'completed managed session must not resume' }
  if ((Resolve-ManagedDecision -Decision 'Working' -HookPhase 'complete' -ClaudeStatus 'busy') -ne 'Working') { throw 'a new busy turn must not inherit stale completion' }
  if ((Resolve-ManagedDecision -Decision 'Resume' -HookPhase 'working' -ClaudeStatus '') -ne 'Resume') { throw 'a session crashed mid-task (phase=working) must resume' }
  $passed++

  $externalSessionId = [guid]::NewGuid().ToString()
  $externalState = Get-DefaultState
  $externalState = Add-CurrentSessions -State $externalState -Agents @([pscustomobject]@{ pid=123; sessionId=$externalSessionId; name='external'; cwd='C:\'; kind='interactive'; status='idle' }) -Quiet
  if ([bool]$externalState.sessions[0].autoResume) { throw 'external session must not auto-resume' }
  $passed++

  $pruneState = Get-DefaultState
  $pruneState.sessions = @(
    [pscustomobject]@{ sessionId='live-external'; managed=$false },
    [pscustomobject]@{ sessionId='closed-external'; managed=$false },
    [pscustomobject]@{ sessionId='managed-absent'; managed=$true }
  )
  $pruneState = Remove-ClosedExternalSessions -State $pruneState -LiveSessionIds @{ 'live-external'=$true }
  $remainingIds = @($pruneState.sessions | ForEach-Object { [string]$_.sessionId })
  if ($remainingIds -contains 'closed-external') { throw 'closed external session was not removed' }
  if ($remainingIds -notcontains 'live-external' -or $remainingIds -notcontains 'managed-absent') { throw 'live external or managed session was removed' }
  $passed++

  $launchCommand = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-launch' -SettingsPath 'C:\settings.json' -DisplayName 'demo' -SkipPermissions $true
  if ($launchCommand -notmatch '--session-id' -or $launchCommand -notmatch '--dangerously-skip-permissions') { throw 'managed launch must pin session id and honor skip-permissions' }
  $launchDefault = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-launch' -SettingsPath 'C:\settings.json' -DisplayName 'demo'
  if ($launchDefault -match '--dangerously-skip-permissions') { throw 'skip-permissions must default to off' }
  $passed++

  $resumeCommand = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-resume' -SettingsPath 'C:\settings.json' -DisplayName 'demo' -SkipPermissions $false -Prompt $ManagedResumePrompt -IsResume $true
  if ($resumeCommand -notmatch '-p --resume') { throw 'managed resume must run the continuation headless first (-p --resume)' }
  if ($resumeCommand -match '--session-id') { throw 'managed resume must not pass --session-id' }
  if ($resumeCommand -notmatch '意外退出') { throw 'managed resume must carry a continuation prompt so the Stop Hook can take over' }
  if (@($resumeCommand -split "`n" | Where-Object { $_ -match '--resume' }).Count -lt 2) { throw 'managed resume must reopen an interactive window after the headless phase' }
  $passed++

  $launchWithTask = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-task' -SettingsPath 'C:\settings.json' -DisplayName 'demo' -Prompt '执行任务'
  if ($launchWithTask -notmatch '-p --session-id') { throw 'initial task must run headless first: interactive+positional prompt does not persist transcripts (v2.1.216)' }
  if ($launchWithTask -notmatch "--resume 'sid-task'") { throw 'after the headless phase the same window must resume interactive' }
  $launchPlain = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-plain' -SettingsPath 'C:\settings.json' -DisplayName 'demo'
  if ($launchPlain -match '\s-p\s') { throw 'plain managed launch must be interactive only' }
  $passed++

  $externalResumeBlocked = $false
  try { Start-ResumeSession -Session ([pscustomobject]@{ managed=$false; name='ext'; sessionId='x'; cwd='C:\' }) } catch { $externalResumeBlocked = $true }
  if (-not $externalResumeBlocked) { throw 'external sessions must never be auto-resumed' }
  $passed++
  Write-Output "Self-test passed: $passed cases"
  exit 0
}

if ($LaunchManaged) {
  $watcherResult = Start-HiddenWatcher
  $launchCwd = if ([string]::IsNullOrWhiteSpace($WorkingDirectory)) { (Get-Location).Path } else { $WorkingDirectory }
  $launchResult = Start-ManagedClaude -Cwd $launchCwd -DisplayName $Name -SkipPermissions ([bool]$SkipPermissions) -InitialPrompt $InitialPrompt
  $permissionNote = if ($SkipPermissions) { '，无人值守（跳过权限确认）' } else { '' }
  Write-WatchLog "已启动受管 Claude $($launchResult.name)，sessionId=$($launchResult.sessionId)，工作目录=$($launchResult.cwd)$permissionNote。"
  $launchResult | ConvertTo-Json -Compress
  exit 0
}

if ($InstallAutoStart) { Install-WatchdogAutoStart; exit 0 }
if ($RemoveAutoStart) { Remove-WatchdogAutoStart; exit 0 }

if ($StartHidden) {
  $result = Start-HiddenWatcher
  if ($result.started) { Write-Output "Claude Watchdog 已启动，PID=$($result.pid)。" } else { Write-Output "Claude Watchdog 已在运行，PID=$($result.pid)。" }
  exit 0
}

if ($Stop) {
  $state = Read-WatchState
  $watcher = Get-WatcherProcess $state.watcherPid $state.watcherStartTime
  if ($null -eq $watcher) {
    $state.watcherPid = $null
    $state.watcherStartTime = $null
    Write-WatchState $state
    Write-Output 'Claude Watchdog 当前未运行。'
    exit 0
  }
  Stop-Process -Id ([int]$watcher.Id) -Force
  $state.watcherPid = $null
  $state.watcherStartTime = $null
  Write-WatchState $state
  Write-WatchLog "守护器已由用户停止，原 PID=$($watcher.Id)。"
  exit 0
}

$state = Read-WatchState
if ($Watch) {
  $existingWatcher = Get-WatcherProcess $state.watcherPid $state.watcherStartTime
  if ($null -ne $existingWatcher -and [int]$existingWatcher.Id -ne $PID) {
    throw "Claude Watchdog 已在运行，PID=$($existingWatcher.Id)。"
  }
  $state.watcherPid = $PID
  $state.watcherStartTime = (Get-Process -Id $PID).StartTime.ToString('o')
  Write-WatchState $state
}
if ($CaptureCurrent) {
  $state = Add-CurrentSessions -State $state -Agents @(Get-ClaudeAgents)
  Write-WatchState $state
}

if ($Watch) {
  Write-WatchState $state
  Write-WatchLog "守护器启动，PID=$PID，监测会话数=$(@($state.sessions).Count)。"
  while ($true) {
    try {
      $state = Invoke-WatchCycle -State $state -WhatIfOnly:$DryRun
    } catch {
      Write-WatchLog "守护循环异常，本轮已跳过：$($_.Exception.Message)" 'ERROR'
      $state = Read-WatchState
    }
    Start-Sleep -Seconds ([int]$state.pollSeconds)
  }
}

if ($Once) {
  $state = Invoke-WatchCycle -State $state -WhatIfOnly:$DryRun
  exit 0
}

if (-not $CaptureCurrent) {
  throw '未指定操作。可用参数：-SelfTest、-CaptureCurrent -Once、-StartHidden、-Stop。'
}
