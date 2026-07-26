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
  [switch]$AdoptExternal,
  [switch]$CloseManaged,
  [switch]$Refresh,
  [string]$SessionId = '',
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
function Resolve-PreferredClaudeBinary {
  # 把 .cmd/.bat 候选升级为同目录（或 node_modules bin）的真 .exe。
  # 理由：.cmd shim 只能经 cmd.exe /d /s /c 转发，每次调用都从隐藏父进程派生一个控制台子进程，
  # 即便 CreateNoWindow=$true 也会偶发闪窗（周期性无头 CMD 的根因）。真 PE 二进制 claude.exe
  # 可被 Process.Start 直接执行、CreateNoWindow 生效、不派生 cmd 控制台。
  # 仍避开 .ps1（npm 自更新时最先被删且被 PS 5.1 优先选中）——本升级只在 .cmd/.bat↔.exe 之间做。
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
  if ($Path -notmatch '\.(cmd|bat)$') { return $Path }
  $dir = Split-Path -Parent $Path
  $candidates = @(
    (Join-Path $dir 'claude.exe'),
    (Join-Path $dir 'node_modules\@anthropic-ai\claude-code\bin\claude.exe')
  )
  foreach ($exe in $candidates) {
    if (Test-Path -LiteralPath $exe) { return $exe }
  }
  return $Path
}

function Get-ClaudeExecutablePath {
  # claude 自动更新会短暂删除并重写 npm shim；缓存路径失效时重新解析，守护进程不能因此报废。
  # 优先真 .exe > .cmd/.bat > 兜底：.exe 直接 Process.Start（不派生 cmd 控制台，无周期闪窗），
  # 且 .exe 比 .cmd 更不易在 npm 自更新窗口内被删。一律避开 .ps1（更新时最先被删且被 PS 5.1 优先选中）。
  if (-not [string]::IsNullOrWhiteSpace($script:ClaudePath) -and (Test-Path -LiteralPath $script:ClaudePath)) { return $script:ClaudePath }

  # 第一层：Get-Command，但如果拿到 .ps1，改找同目录的 .cmd/.exe（更稳）
  $cmd = Get-Command claude -ErrorAction SilentlyContinue
  if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
    $preferred = $cmd.Source
    if ($preferred -match '\.ps1$') {
      $dir = Split-Path -Parent $preferred
      foreach ($ext in @('.exe','.cmd','.bat')) {
        $sibling = Join-Path $dir ("claude$ext")
        if (Test-Path -LiteralPath $sibling) { $preferred = $sibling; break }
      }
    }
    $preferred = Resolve-PreferredClaudeBinary $preferred
    if (Test-Path -LiteralPath $preferred) {
      $script:ClaudePath = $preferred
      return $script:ClaudePath
    }
  }

  # 第二层：where.exe 查找 PATH（返回多行，挑第一个非 .ps1 的，再升级到 .exe）
  $whereOutput = & where.exe claude 2>$null
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($whereOutput)) {
    $paths = @($whereOutput -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # 优先 PATH 里直接摆着的 .exe；否则取第一个非 .ps1 的候选再尝试升级到 .exe。
    $preferred = @($paths | Where-Object { $_ -match '\.exe$' } | Select-Object -First 1)
    if ($preferred.Count -eq 0) { $preferred = @($paths | Where-Object { $_ -notmatch '\.ps1$' } | Select-Object -First 1) }
    if ($preferred.Count -eq 0) { $preferred = @($paths | Select-Object -First 1) }
    if ($preferred.Count -gt 0) {
      $upgraded = Resolve-PreferredClaudeBinary $preferred[0]
      if (Test-Path -LiteralPath $upgraded) {
        $script:ClaudePath = $upgraded
        return $script:ClaudePath
      }
    }
  }

  # 第三层：常见安装位置探测（.exe 优先于 .cmd；npm 全局安装 + npx cache）
  $candidatePaths = @(
    (Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'),
    (Join-Path $env:APPDATA 'npm\claude.cmd'),
    (Join-Path $env:LOCALAPPDATA 'npm-cache\_npx\*\node_modules\@anthropic-ai\claude-code\bin\claude.exe'),
    (Join-Path $env:LOCALAPPDATA 'npm-cache\_npx\*\node_modules\.bin\claude.cmd')
  )
  foreach ($pattern in $candidatePaths) {
    $resolved = @(Resolve-Path -Path $pattern -ErrorAction SilentlyContinue)
    if ($resolved.Count -gt 0 -and (Test-Path -LiteralPath $resolved[0].Path)) {
      $script:ClaudePath = (Resolve-PreferredClaudeBinary $resolved[0].Path)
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
$ManagedResumePrompt = '守护器检测到原 Claude 进程意外退出，已按原会话恢复。请核对最初的任务目标和当前实际进度，只继续未完成的部分，不要重复已完成的步骤。

【重要·状态判断】本次恢复装回的上下文里可能混有上一会话的历史工具结果（旧的文件列表、命令输出、磁盘快照），它们可能早已过时。任何关于「任务做到哪一步、某文件是否已写、某步骤是否已完成」的判断，都必须以你现在这一回合重新执行的核验为准：重新读文件、重新跑命令、重新看测试与日志，不要相信上下文里遗留的历史工具结果。

【完成与阻塞标记·必须一字不差】核验后，如果整个任务确已完成，把这一行放在你回复的最后一行（不要提前输出）：
<watchdog-complete/>
如果必须由用户处理才能继续（登录、授权、验证码、需要用户做选择、额度耗尽、持续渠道错误、缺必要输入等），在最后一行输出（把「简短原因」换成实际原因）：
<watchdog-blocked>简短原因</watchdog-blocked>'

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
    if ($null -eq $session.PSObject.Properties['stallNotifiedAt']) { $session | Add-Member -NotePropertyName stallNotifiedAt -NotePropertyValue $null }
    if ($null -eq $session.PSObject.Properties['stallSeconds']) { $session | Add-Member -NotePropertyName stallSeconds -NotePropertyValue 0 }
  }
  return $state
}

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

function Write-WatchState {
  param($State)
  $tempPath = "$StatePath.tmp.$PID"
  $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tempPath -Encoding UTF8
  Move-FileAtomic -Temp $tempPath -Destination $StatePath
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
  Move-FileAtomic -Temp $temp -Destination $path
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
  Move-FileAtomic -Temp $temp -Destination $ManagedSettingsPath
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

function Test-TranscriptExists {
  # 判断一个 sessionId 是否已有转写落盘——这是 `--resume` 能成功的唯一前提。
  # 先信缓存路径（省掉全盘递归扫描），缓存为空或文件已不在才回退扫 .claude\projects。
  param(
    [string]$SessionId,
    [string]$CachedPath = '',
    [string]$ProjectsRoot = (Join-Path $env:USERPROFILE '.claude\projects')
  )
  if ([string]::IsNullOrWhiteSpace($SessionId)) { return $false }
  if (-not [string]::IsNullOrWhiteSpace($CachedPath) -and (Test-Path -LiteralPath $CachedPath)) { return $true }
  if (-not (Test-Path -LiteralPath $ProjectsRoot)) { return $false }
  $found = Get-ChildItem -LiteralPath $ProjectsRoot -Recurse -File -Filter "$SessionId.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
  return ($null -ne $found)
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
    [double]$StallSeconds = 1200,
    [bool]$HasTranscript = $true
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
  # /loop 的生命周期由其自身定时调度（ScheduleWakeup）管理，不是普通任务。进程退出后按普通崩溃
  # 恢复会重跑已完成的 loop（ISSUES #1）。故 loop 会话进程退出即不恢复——等孤儿礼让判完再拦，
  # 保证 loop 的后台命令仍享 240s 礼让。
  if ($HasLoop) { return 'LoopEnded' }
  if (-not $AutoResume) { return 'NeedsUser' }
  # `--resume` 的前提是转写已落盘。从未跑过任何回合的会话（纯交互启动、用户还没发第一条消息就崩）
  # 没有转写文件，恢复窗口会立即 exit 1 报 No conversation found，三次尝试全部注定失败（ISSUES #6）。
  # 放在 Grace 之后：给刚启动的会话留够写转写的时间，别把正常启动窗口误判成不可恢复。
  if ($AbsentSeconds -lt 90) { return 'Grace' }
  if (-not $HasTranscript) { return 'NeedsUser' }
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
      stallNotifiedAt = $null
      stallSeconds = 0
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

function Remove-DeadManagedSessions {
  # 受管死会话（进程已退出、已进终态）永不过期会在面板堆成幽灵行。
  # 只在满足全部条件时从 state 剔除，避免误删「正在恢复中、暂时不在 agents 列表」的会话：
  #   1) 不在本轮 agents 活会话里（进程确已退出）；
  #   2) lastDecision 是终态 Complete / NeedsUser / LoopEnded（Grace/Resume/BackgroundWork 是恢复途中，保留）；
  #   3) absentSince 距今超过 DeadRetentionSeconds（默认 300s，覆盖 240s 孤儿礼让 + 冗余）。
  # 只剔除 state 数组，保留 managed-state/<sessionId>.json manifest（用户日后仍可手动 --resume）。
  param($State, [hashtable]$LiveSessionIds, [datetime]$Now = (Get-Date), [int]$DeadRetentionSeconds = 300)
  $terminalDecisions = @{ 'Complete' = $true; 'NeedsUser' = $true; 'LoopEnded' = $true }
  $kept = @()
  foreach ($session in @($State.sessions)) {
    if (-not [bool]$session.managed) { $kept += $session; continue }
    if ($LiveSessionIds.ContainsKey([string]$session.sessionId)) { $kept += $session; continue }
    if (-not $terminalDecisions.ContainsKey([string]$session.lastDecision)) { $kept += $session; continue }
    $absentSince = Get-OptionalProperty $session 'absentSince' $null
    if ([string]::IsNullOrWhiteSpace([string]$absentSince)) { $kept += $session; continue }
    $absentSeconds = ($Now - [datetime]::Parse([string]$absentSince)).TotalSeconds
    if ($absentSeconds -lt $DeadRetentionSeconds) { $kept += $session; continue }
    # 必须带 sessionId：多个会话常常同名（默认都以用户名开头）时只打 name 无法分辨删了哪个，排查时对不上账（ISSUES #6 ③）。
    Write-WatchLog "已移除终态受管会话 $($session.name)（$($session.sessionId)，$($session.lastDecision)，进程已退出）。"
  }
  $State.sessions = @($kept)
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

  # 标题嵌入 sessionId 短码：面板双击时按 [短码] 精确匹配到这一个终端窗口。
  # 多个受管会话标题都是「Claude 守护会话」无法区分，短码是唯一稳定锚点。
  $shortId = if ($SessionId.Length -ge 8) { $SessionId.Substring(0, 8) } else { $SessionId }
  $titleLiteral = ConvertTo-SingleQuotedLiteral ("Claude 守护会话 [$shortId]")
  $lines = @(
    "`$Host.UI.RawUI.WindowTitle=$titleLiteral",
    "`$env:CLAUDE_WATCHDOG_MANAGED='1'",
    # claude 运行时会持续改写终端标题（实测变成 "claude"/"⠂ Claude Code"），[短码] 标题活不过
    # claude 启动，面板「聚焦窗口」永远匹配不到。禁掉标题改写，让宿主设置的 [短码] 持久。
    "`$env:CLAUDE_CODE_DISABLE_TERMINAL_TITLE='1'",
    # harness 默认只容忍 Stop Hook 连续 block 9 次，之后强行结束回合（"A hook blocked the turn
    # from ending 9 consecutive times — overriding"）。本 Hook 自己的预算是 20 次/2h，两者不一致时
    # 真正生效的是 9——续行到第 9 次就被外部掐断，Hook 计数却不归零，靠 UserPromptSubmit 才重置。
    # 实测（2026-07-25，H:/temp/cap-lab）：设此变量为 15 时钩子被调用 16 次，天花板确实随之抬高。
    # 取 25 是给 Hook 的 20 次预算留余量，让「几时停」由 Hook 的 20 次/2h/空回合三道闸决定。
    "`$env:CLAUDE_CODE_STOP_HOOK_BLOCK_CAP='25'",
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
    # 无头阶段非零退出（被 Stop-SessionProcess 杀掉、claude 崩溃）绝不能掉进交互 --resume——
    # 那会把刚被关闭的会话原地复活成一个无人守护的僵尸窗口。非零=会话已终止，窗口自清。
    $lines += "if (`$LASTEXITCODE -ne 0) { exit 0 }"
    $lines += "& $claudeLiteral --resume $sessionLiteral $sharedArgs"
  } elseif ($IsResume) {
    $lines += "& $claudeLiteral --resume $sessionLiteral $sharedArgs"
  } else {
    $lines += "& $claudeLiteral --session-id $sessionLiteral $sharedArgs"
  }
  # exit 0（而非透传 $LASTEXITCODE）：被杀/崩溃的 claude 退出码非零，Windows Terminal 窗格
  # closeOnExit=graceful 只在 0 时自关——透传会留一地死窗格。崩溃恢复由 watchdog 另开新窗完成，
  # 死窗格只有噪音价值；conhost 窗口则不受退出码影响，怎样都关。
  $lines += "exit 0"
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
  # 40×250ms=10 秒：慢机/杀软扫描下 powershell 冷启动+首轮状态落盘可能超过 5 秒，放宽等待窗口。
  for ($attempt = 0; $attempt -lt 40; $attempt++) {
    Start-Sleep -Milliseconds 250
    $startedState = Read-WatchState
    if ([int]$startedState.watcherPid -eq [int]$process.Id -and $null -ne (Get-WatcherProcess $startedState.watcherPid $startedState.watcherStartTime)) {
      return [pscustomobject]@{ started=$true; pid=[int]$process.Id }
    }
  }
  throw '后台 Watchdog 启动后未在 10 秒内登记。'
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

function Test-CanAdopt {
  # 纳管守卫：只有「外部会话」（managed=$false）且有正整数 pid 才可纳管。
  # 受管会话已在守护下、纳管无意义；无 pid 意味着进程信息缺失，无法关旧窗口。
  param($Session)
  if ($null -eq $Session) { return $false }
  if ([bool]$Session.managed) { return $false }
  if ([int](Get-OptionalProperty $Session 'pid' 0) -le 0) { return $false }
  return $true
}

function Test-CanClose {
  # 关闭守卫：只对「受管会话」（managed=$true）提供「关闭窗口」。
  # 外部窗口不归守护器管，不代用户关；关外部窗口应由用户自己在其终端操作。
  param($Session)
  if ($null -eq $Session) { return $false }
  return [bool]$Session.managed
}

function Get-SessionKillPlan {
  # 纯函数：给定会话的 claude 进程 pid 与进程快照，算出「结束这个会话」该杀的 pid 集合。
  # 第一性原理：要终止的是「会话」（claude 进程树），不是「窗口」。旧实现按窗口标题匹配再
  # Stop-Process，在 Win11 默认 Windows Terminal 下是灾难：WT 单进程承载用户所有终端窗口，
  # 按标题杀中的是 WT 本体＝团灭全部终端（2026-07-26 实测）；且 claude 运行时持续改写标题，
  # [短码] 早已不在，匹配本身也不成立。杀掉 claude 树后，宿主 powershell 从 & 调用返回、
  # 走到 exit 0，窗口（含 WT 窗格）自行干净关闭，无需碰任何宿主进程。
  # 守卫：state 里的 pid 可能已被系统回收复用，根 pid 的进程名必须像 claude（真 .exe 或
  # node shim）才列入；子孙树里绝不包含 WindowsTerminal / explorer（终端宿主不属于会话）。
  param([int]$ClaudePid, [object[]]$Processes)
  if ($ClaudePid -le 0) { return @() }
  $root = @($Processes | Where-Object { [int]$_.ProcessId -eq $ClaudePid } | Select-Object -First 1)
  if ($root.Count -eq 0) { return @() }
  if ([string]$root[0].Name -notmatch '^(claude|node)(\.exe)?$') { return @() }
  $plan = [System.Collections.Generic.List[int]]::new()
  $queue = [System.Collections.Generic.Queue[int]]::new()
  $visited = @{}
  $queue.Enqueue($ClaudePid)
  while ($queue.Count -gt 0) {
    $current = $queue.Dequeue()
    if ($visited.ContainsKey([string]$current)) { continue }
    $visited[[string]$current] = $true
    [void]$plan.Add($current)
    foreach ($child in @($Processes | Where-Object { [int]$_.ParentProcessId -eq $current })) {
      if ([string]$child.Name -match '^(WindowsTerminal|explorer)(\.exe)?$') { continue }
      $queue.Enqueue([int]$child.ProcessId)
    }
  }
  return @($plan)
}

function Stop-SessionProcess {
  # 结束一条会话：按 pid 链杀 claude 进程树（该杀哪些由 Get-SessionKillPlan 决定），等根进程退出。
  # 非 GUI 线程，可安全轮询等待退出（GUI 线程才禁 WaitForSingleObject 类阻塞）。
  param([int]$ClaudePid, [int]$TimeoutSeconds = 5)
  $plan = @(Get-SessionKillPlan -ClaudePid $ClaudePid -Processes @(Get-ProcessSnapshot))
  if ($plan.Count -eq 0) { return $false }
  foreach ($targetPid in $plan) {
    try { Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue } catch { }
  }
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    if ($null -eq (Get-Process -Id $ClaudePid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 100
  }
  return $true
}

function Invoke-AdoptExternal {
  # 重启式纳管：外部会话无法原地补挂 Stop Hook，只能用同一 sessionId 带受管 harness 重启。
  # 关旧窗口 → 写受管 manifest → --resume 拉起受管新窗口。
  param([string]$SessionId, [bool]$SkipPermissions = $false)
  if ([string]::IsNullOrWhiteSpace($SessionId)) { throw '缺少 -SessionId。' }
  $state = Read-WatchState
  $session = @($state.sessions | Where-Object { [string]$_.sessionId -eq $SessionId } | Select-Object -First 1)
  if ($session.Count -eq 0) { throw "未在登记会话中找到 sessionId=$SessionId。" }
  $session = $session[0]
  if (-not (Test-CanAdopt $session)) { throw "会话 $($session.name) 不是可纳管的外部会话（已受管或缺进程信息）。" }
  $cwd = [string]$session.cwd
  if ([string]::IsNullOrWhiteSpace($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) { throw "会话工作目录不存在：$cwd" }
  $name = [string]$session.name
  # 先写受管 manifest：下一轮扫描据此把它认成受管会话。
  $manifest = [pscustomobject]@{
    sessionId = $SessionId
    managed = $true
    name = $name
    cwd = $cwd
    phase = 'idle'
    reason = ''
    iterations = 0
    startedAt = (Get-Date).ToString('o')
    updatedAt = (Get-Date).ToString('o')
    launcherProcessId = $null
    autoResume = $true
    skipPermissions = $SkipPermissions
  }
  Write-ManagedManifest $manifest | Out-Null
  # 关旧会话：同 sessionId 不能双开。按 pid 链杀 claude 进程树（不碰终端宿主）；
  # 找不到活进程（可能刚退出）则提示，不猜、不误杀。
  $closed = Stop-SessionProcess -ClaudePid ([int](Get-OptionalProperty $session 'pid' 0))
  Start-Sleep -Milliseconds 300
  Start-HiddenWatcher | Out-Null
  # 交互 --resume 拉起受管窗口（不带续行 prompt，纳管即接管、不强逼续跑一个可能已完成的任务）。
  $childCommand = Get-ManagedChildCommand -Cwd $cwd -SessionId $SessionId -SettingsPath (Ensure-ManagedSettings) -DisplayName $name -SkipPermissions $SkipPermissions -Prompt '' -IsResume $true
  Start-ManagedConsole -ChildCommand $childCommand | Out-Null
  $closedNote = if ($closed) { '已结束原会话进程' } else { '未找到原会话进程（可能已退出），如仍有旧窗口请手动关闭以免同会话双开' }
  Write-WatchLog "已纳管外部会话 $name（$SessionId）：$closedNote，已用 --resume 拉起受管窗口。"
  return [pscustomobject]@{ sessionId=$SessionId; name=$name; closedOldWindow=$closed }
}

function Invoke-CloseManaged {
  # 关闭受管窗口：先把 manifest 置 managed=$false（转 paused，守护不再复活），再终止其宿主进程。
  # 顺序关键——先停守护再关窗，否则 90 秒后守护判失联又把它拉起来（白关）。
  param([string]$SessionId)
  if ([string]::IsNullOrWhiteSpace($SessionId)) { throw '缺少 -SessionId。' }
  $state = Read-WatchState
  $session = @($state.sessions | Where-Object { [string]$_.sessionId -eq $SessionId } | Select-Object -First 1)
  if ($session.Count -eq 0) { throw "未在登记会话中找到 sessionId=$SessionId。" }
  $session = $session[0]
  if (-not (Test-CanClose $session)) { throw "会话 $($session.name) 不是受管会话，不代为关闭外部窗口。" }
  $manifest = Read-ManagedManifest $SessionId
  if ($null -ne $manifest) {
    $manifest.managed = $false
    if ($null -ne $manifest.PSObject.Properties['autoResume']) { $manifest.autoResume = $false }
    $manifest.reason = '用户关闭窗口'
    $manifest.updatedAt = (Get-Date).ToString('o')
    Write-ManagedManifest $manifest | Out-Null
  }
  $closed = Stop-SessionProcess -ClaudePid ([int](Get-OptionalProperty $session 'pid' 0))
  $note = if ($closed) { '会话进程已结束，窗口随之关闭' } else { '未找到对应会话进程（可能已退出）' }
  Write-WatchLog "已关闭受管会话 $($session.name)（$SessionId）：已停止其守护，$note。"
  return [pscustomobject]@{ sessionId=$SessionId; name=[string]$session.name; closedWindow=$closed }
}

function Invoke-RefreshSessions {
  # 主动重扫当前打开的所有 claude 窗口：抓 agents → 登记新会话 → 剔除已关外部会话 → 落盘。
  # 只做只读重扫，不碰 decision/resume（那是守护循环的职责，避免与之抢恢复）。
  $state = Read-WatchState
  $agents = @(Get-ClaudeAgents)
  $state = Add-CurrentSessions -State $state -Agents $agents -Quiet
  $agentMap = @{}
  foreach ($agent in $agents) {
    $sid = [string](Get-OptionalProperty $agent 'sessionId' '')
    if (-not [string]::IsNullOrWhiteSpace($sid)) { $agentMap[$sid] = $agent }
  }
  $state = Remove-ClosedExternalSessions -State $state -LiveSessionIds $agentMap
  Write-WatchState $state
  return [pscustomobject]@{ sessionCount=@($state.sessions).Count }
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
    LoopEnded = '循环已结束（不恢复）'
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

function Test-ShouldNotifyStall {
  # 卡住告警的去重闸门：SuspectedStuck 每 5 秒轮询都会重新判真，若无闸门会每轮刷一条日志/通知。
  # 首次立即告警，之后每 RepeatSeconds（默认 600s）复提一次——既不刷屏，又不会「提一次就再也不提」。
  # 纯函数，供 -SelfTest 断言（原 SuspectedStuck 完全无动作、无法测，是这次修复的核心缺陷）。
  param([string]$LastNotifiedAt, [datetime]$Now = (Get-Date), [int]$RepeatSeconds = 600)
  if ([string]::IsNullOrWhiteSpace($LastNotifiedAt)) { return $true }
  try { $last = [datetime]::Parse($LastNotifiedAt) } catch { return $true }
  return ($Now - $last).TotalSeconds -ge $RepeatSeconds
}

function Send-StallNotification {
  # 卡住只告警，不干预：自动杀掉/重启一个「活着但卡住」的会话会丢失整个上下文，
  # 代价高于继续等待，且卡住原因（权限弹窗、网络挂起）多数需要人看一眼才能定。
  # 桌面通知用 BurntToast/msg 都可能不存在，故一律 try 包裹——通知失败绝不能让守护循环崩。
  param([string]$Name, [string]$SessionId, [int]$StalledSeconds, [string]$Cwd = '')
  $minutes = [math]::Round($StalledSeconds / 60.0, 1)
  Write-WatchLog "会话 $Name 疑似卡住：转写文件已 $minutes 分钟无更新，但进程仍在运行且状态 busy。常见原因是命令等待人工确认（权限弹窗）或网络请求挂起，请切到该窗口查看。" 'WARN'
  try {
    $short = if ($SessionId.Length -ge 8) { $SessionId.Substring(0, 8) } else { $SessionId }
    $text = "Claude 守护器：会话 $Name [$short] 疑似卡住 $minutes 分钟，请查看窗口。"
    Start-Process -FilePath 'msg.exe' -ArgumentList '*', '/TIME:60', $text -WindowStyle Hidden -ErrorAction Stop | Out-Null
  } catch {
    # 桌面弹窗不可用（msg.exe 缺失或家庭版限制）时静默降级：watchdog.log 里的 WARN 已是可靠记录。
  }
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
    $hasTranscript = $true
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
      # 只在进程已退出时探测：live 分支不需要这个判断，而这里每轮都要重查——
      # 转写可能在上一轮之后才落盘（会话跑完首回合再崩），缓存住 $false 会永久误判为不可恢复。
      $hasTranscript = Test-TranscriptExists -SessionId $sessionId -CachedPath ([string]$session.transcriptPath)
      if ($hasTranscript -and [string]::IsNullOrWhiteSpace([string]$session.transcriptPath)) {
        $found = Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.claude\projects') -Recurse -File -Filter "$sessionId.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $found) { $session.transcriptPath = $found.FullName }
      }
    }

    $decision = Get-WatchDecision -IsLive $isLive -ClaudeStatus $claudeStatus -HasLoop $hasLoop -HasChild $hasChild -AbsentSeconds $absentSeconds -AutoResume ([bool]$session.autoResume) -Attempts ([int]$session.resumeAttempts) -MaxAttempts ([int]$State.maxAttempts) -NoProgressSeconds $noProgressSeconds -StallSeconds ([int]$State.stallMinutes * 60) -HasTranscript $hasTranscript
    # 「无转写不可恢复」是个静默终态，日志里必须写明原因，否则用户只看到 NeedsUser 无从判断该做什么。
    if ($decision -eq 'NeedsUser' -and -not $hasTranscript -and [bool]$session.autoResume -and [string]$session.lastDecision -ne 'NeedsUser') {
      Write-WatchLog "会话 $($session.name)（$sessionId）从未产生转写文件，无法 --resume 恢复（原因：该会话没跑过任何一个回合就退出了）。请在原目录手动开新会话，本条不再尝试恢复。" 'WARN'
    }
    if ([bool]$session.managed) {
      $decision = Resolve-ManagedDecision -Decision $decision -HookPhase ([string]$session.hookPhase) -ClaudeStatus $claudeStatus
    }
    # SuspectedStuck 原先只是个标签、不触发任何动作（唯一动作分支是下面的 Resume），
    # 于是「活着但卡住」——典型是命令卡在权限弹窗上等人点确认——守护器全程静默。
    # 2026-07-25 实测：一条命中 ask 规则的命令卡了 2 小时 54 分钟，log 里一条 WARN 都没有。
    # 这里给它接上真实动作：记 WARN + 桌面通知，去重闸门防每 5 秒刷屏。只告警不干预（见 Send-StallNotification）。
    if ($decision -eq 'SuspectedStuck') {
      $session.stallSeconds = [int]$noProgressSeconds
      if (Test-ShouldNotifyStall -LastNotifiedAt ([string](Get-OptionalProperty $session 'stallNotifiedAt' '')) -Now $now) {
        if ($WhatIfOnly) {
          Write-WatchLog "Dry Run：会话 $($session.name) 疑似卡住 $([int]$noProgressSeconds) 秒，未发送通知。" 'WARN'
        } else {
          Send-StallNotification -Name ([string]$session.name) -SessionId $sessionId -StalledSeconds ([int]$noProgressSeconds) -Cwd ([string]$session.cwd)
        }
        $session.stallNotifiedAt = $now.ToString('o')
      }
    } elseif ([string]$session.lastDecision -eq 'SuspectedStuck') {
      # 恢复进展后清闸门，下次再卡住能立即重新告警（否则 10 分钟窗口内的二次卡住会被吞掉）。
      $session.stallNotifiedAt = $null
      $session.stallSeconds = 0
      Write-WatchLog "会话 $($session.name) 已恢复进展（此前疑似卡住）。"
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

  # 终态受管会话（进程已退出、超过保留窗口）在此收敛，避免面板堆幽灵行。
  # 放在决策循环之后：此时本轮的 lastDecision / absentSince 已是最新值。
  $State = Remove-DeadManagedSessions -State $State -LiveSessionIds $agentMap -Now $now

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
    @{ Args = @{ IsLive=$false; HasChild=$false; AbsentSeconds=120; AutoResume=$true; Attempts=3; MaxAttempts=3 }; Expected='NeedsUser' },
    # ISSUES #1：/loop 会话进程退出即不恢复（其生命周期由 ScheduleWakeup 自管，重跑已完成 loop 伤害大于漏恢复）。
    @{ Args = @{ IsLive=$false; HasLoop=$true; AutoResume=$true; AbsentSeconds=120 }; Expected='LoopEnded' },
    # loop 会话的后台命令仍享 240s 礼让，loop 门不抢在礼让前拦。
    @{ Args = @{ IsLive=$false; HasLoop=$true; HasChild=$true; AbsentSeconds=100; AutoResume=$true }; Expected='BackgroundWork' },
    # 非 loop 会话恢复行为不变（回归保护）。
    @{ Args = @{ IsLive=$false; HasLoop=$false; AutoResume=$true; AbsentSeconds=120; Attempts=0; MaxAttempts=3 }; Expected='Resume' },
    # 活着的 loop 会话仍是定时休眠，不受进程退出分支的 loop 门影响。
    @{ Args = @{ IsLive=$true; ClaudeStatus='idle'; HasLoop=$true }; Expected='ScheduledSleep' },
    # ISSUES #6：从未跑过回合的会话没有转写，--resume 必然 exit 1，不该浪费 3 次尝试。
    @{ Args = @{ IsLive=$false; AutoResume=$true; AbsentSeconds=120; HasTranscript=$false }; Expected='NeedsUser' },
    # 有转写则恢复行为不变（回归保护：新参数默认值不能让正常恢复失效）。
    @{ Args = @{ IsLive=$false; AutoResume=$true; AbsentSeconds=120; HasTranscript=$true }; Expected='Resume' },
    # 无转写也要先走满 Grace：刚启动的会话转写可能还没落盘，不能秒判不可恢复。
    @{ Args = @{ IsLive=$false; AutoResume=$true; AbsentSeconds=30; HasTranscript=$false }; Expected='Grace' }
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

  # 幽灵受管会话清理：终态 + 进程退出 + 超过保留窗口才移除；恢复途中或未超窗必须保留。
  $deadNow = Get-Date
  $deadState = Get-DefaultState
  $deadState.sessions = @(
    [pscustomobject]@{ sessionId='dead-complete'; name='dead-complete'; managed=$true; lastDecision='Complete'; absentSince=$deadNow.AddSeconds(-400).ToString('o') },
    [pscustomobject]@{ sessionId='dead-needsuser'; name='dead-needsuser'; managed=$true; lastDecision='NeedsUser'; absentSince=$deadNow.AddSeconds(-400).ToString('o') },
    [pscustomobject]@{ sessionId='resuming'; name='resuming'; managed=$true; lastDecision='Resume'; absentSince=$deadNow.AddSeconds(-400).ToString('o') },
    [pscustomobject]@{ sessionId='recent-complete'; name='recent-complete'; managed=$true; lastDecision='Complete'; absentSince=$deadNow.AddSeconds(-100).ToString('o') },
    [pscustomobject]@{ sessionId='live-complete'; name='live-complete'; managed=$true; lastDecision='Complete'; absentSince=$deadNow.AddSeconds(-400).ToString('o') },
    [pscustomobject]@{ sessionId='ext-complete'; name='ext-complete'; managed=$false; lastDecision='Complete'; absentSince=$deadNow.AddSeconds(-400).ToString('o') }
  )
  $deadState = Remove-DeadManagedSessions -State $deadState -LiveSessionIds @{ 'live-complete'=$true } -Now $deadNow -DeadRetentionSeconds 300
  $deadRemaining = @($deadState.sessions | ForEach-Object { [string]$_.sessionId })
  if ($deadRemaining -contains 'dead-complete') { throw 'terminal managed session (Complete, process gone, past window) must be removed' }
  if ($deadRemaining -contains 'dead-needsuser') { throw 'terminal managed session (NeedsUser, process gone, past window) must be removed' }
  if ($deadRemaining -notcontains 'resuming') { throw 'a resuming managed session (decision=Resume) must never be pruned as dead' }
  if ($deadRemaining -notcontains 'recent-complete') { throw 'a recently-absent managed session (within retention window) must be kept' }
  if ($deadRemaining -notcontains 'live-complete') { throw 'a live managed session must be kept even if last decision was Complete' }
  if ($deadRemaining -notcontains 'ext-complete') { throw 'external sessions are not the job of dead-managed cleanup' }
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
  if ($resumeCommand -notmatch '<watchdog-complete/>') { throw 'resume prompt must spell out the literal completion marker (ISSUES #3), or the executor guesses the syntax and loops to the cap' }
  if ($resumeCommand -notmatch '<watchdog-blocked>') { throw 'resume prompt must spell out the literal blocked marker (ISSUES #3)' }
  if ($resumeCommand -notmatch '历史工具结果') { throw 'resume prompt must tell the executor to ignore stale replayed tool_results and re-verify (ISSUES #2)' }
  if (@($resumeCommand -split "`n" | Where-Object { $_ -match '--resume' }).Count -lt 2) { throw 'managed resume must reopen an interactive window after the headless phase' }
  $passed++

  $launchWithTask = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-task' -SettingsPath 'C:\settings.json' -DisplayName 'demo' -Prompt '执行任务'
  if ($launchWithTask -notmatch '-p --session-id') { throw 'initial task must run headless first: interactive+positional prompt does not persist transcripts (v2.1.216)' }
  if ($launchWithTask -notmatch "--resume 'sid-task'") { throw 'after the headless phase the same window must resume interactive' }
  $launchPlain = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-plain' -SettingsPath 'C:\settings.json' -DisplayName 'demo'
  if ($launchPlain -match '\s-p\s') { throw 'plain managed launch must be interactive only' }
  $passed++

  # 窗口标题必须嵌入 sessionId 前 8 位短码，否则面板双击无法把多个「Claude 守护会话」区分到具体会话。
  $titleProbe = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'abcd1234-ef56-7890-abcd-ef1234567890' -SettingsPath 'C:\settings.json' -DisplayName 'demo'
  if ($titleProbe -notmatch '\[abcd1234\]') { throw 'managed window title must embed the 8-char sessionId short code so the panel can focus the right terminal on double-click' }
  # claude 运行时会持续改写终端标题，[短码] 会被冲掉——必须注入禁改写变量，聚焦功能才对真实会话成立。
  if ($titleProbe -notmatch "CLAUDE_CODE_DISABLE_TERMINAL_TITLE='1'") { throw 'managed launch must disable claude terminal-title rewriting, or the short-code title dies at startup and focus never matches' }
  $passed++

  # 会话结束由 exit 0 收尾：WT 窗格 closeOnExit=graceful 只在退出码 0 时自关；
  # 且无头阶段被杀/崩溃（非零退出）绝不能掉进交互 --resume 把刚关闭的会话复活成僵尸窗口。
  if ($titleProbe -notmatch '(?m)^exit 0$') { throw 'managed child command must end with exit 0, or killed sessions leave dead WT panes behind' }
  $resumeGuardProbe = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-guard' -SettingsPath 'C:\settings.json' -DisplayName 'demo' -Prompt '任务' -IsResume $true
  if ($resumeGuardProbe -notmatch '(?m)LASTEXITCODE -ne 0.*exit 0') { throw 'two-phase launch must bail out (exit 0) when the headless phase dies non-zero, or a killed session resurrects into an unguarded interactive window' }
  $passed++

  # 杀会话按 pid 链（claude 进程树），绝不按窗口标题杀进程：Windows Terminal 单进程承载
  # 所有终端窗口，按标题杀中的是 WT 本体＝团灭用户全部终端（2026-07-26 实测）。
  $killSnapshot = @(
    [pscustomobject]@{ ProcessId=100; ParentProcessId=1;   Name='claude.exe' },
    [pscustomobject]@{ ProcessId=110; ParentProcessId=100; Name='powershell.exe' },
    [pscustomobject]@{ ProcessId=120; ParentProcessId=110; Name='cmd.exe' },
    [pscustomobject]@{ ProcessId=130; ParentProcessId=100; Name='WindowsTerminal.exe' },
    [pscustomobject]@{ ProcessId=140; ParentProcessId=1;   Name='WindowsTerminal.exe' },
    [pscustomobject]@{ ProcessId=150; ParentProcessId=1;   Name='powershell.exe' }
  )
  $killPlan = @(Get-SessionKillPlan -ClaudePid 100 -Processes $killSnapshot)
  if (@($killPlan) -notcontains 100 -or @($killPlan) -notcontains 110 -or @($killPlan) -notcontains 120) { throw 'kill plan must cover the claude process and its descendants' }
  if (@($killPlan) -contains 130 -or @($killPlan) -contains 140) { throw 'kill plan must never include WindowsTerminal — killing the terminal host closes every terminal the user has open' }
  if (@($killPlan) -contains 150) { throw 'kill plan must not include unrelated processes' }
  if (@(Get-SessionKillPlan -ClaudePid 140 -Processes $killSnapshot).Count -ne 0) { throw 'a recycled pid now belonging to a non-claude process must yield an empty kill plan' }
  if (@(Get-SessionKillPlan -ClaudePid 0 -Processes $killSnapshot).Count -ne 0) { throw 'pid 0 must yield an empty kill plan' }
  if (@(Get-SessionKillPlan -ClaudePid 999 -Processes $killSnapshot).Count -ne 0) { throw 'a pid absent from the snapshot must yield an empty kill plan' }
  $passed++

  $externalResumeBlocked = $false
  try { Start-ResumeSession -Session ([pscustomobject]@{ managed=$false; name='ext'; sessionId='x'; cwd='C:\' }) } catch { $externalResumeBlocked = $true }
  if (-not $externalResumeBlocked) { throw 'external sessions must never be auto-resumed' }
  $passed++

  # 纳管守卫：只放行「外部会话」（managed=$false）且有正整数 pid；受管或无 pid 一律拒。
  if (-not (Test-CanAdopt ([pscustomobject]@{ managed=$false; pid=123 }))) { throw 'external session with a live pid must be adoptable' }
  if (Test-CanAdopt ([pscustomobject]@{ managed=$true; pid=123 })) { throw 'a managed session must not be adoptable (already guarded)' }
  if (Test-CanAdopt ([pscustomobject]@{ managed=$false; pid=0 })) { throw 'a session without a live pid must not be adoptable (no window to close)' }
  if (Test-CanAdopt $null) { throw 'a null session must not be adoptable' }
  $passed++

  # 关闭守卫：只对受管会话提供「关闭窗口」；外部窗口不代用户关。
  if (-not (Test-CanClose ([pscustomobject]@{ managed=$true }))) { throw 'a managed session window must be closable' }
  if (Test-CanClose ([pscustomobject]@{ managed=$false })) { throw 'external session windows must not be closed on the user behalf' }
  if (Test-CanClose $null) { throw 'a null session must not be closable' }
  $passed++

  # 卡住告警去重闸门：SuspectedStuck 每 5 秒复判一次，无闸门会刷屏；但也不能「提一次就永不再提」。
  # 这组断言守住 2026-07-25 修的核心缺陷：在此之前 SuspectedStuck 完全无动作，卡死 2.9 小时零告警。
  $stallNow = [datetime]::Parse('2026-07-25T20:00:00')
  if (-not (Test-ShouldNotifyStall -LastNotifiedAt '' -Now $stallNow)) { throw 'first stall detection must always notify' }
  if (-not (Test-ShouldNotifyStall -LastNotifiedAt $null -Now $stallNow)) { throw 'a null last-notified timestamp must notify' }
  if (-not (Test-ShouldNotifyStall -LastNotifiedAt 'not-a-date' -Now $stallNow)) { throw 'an unparsable timestamp must fail open and notify' }
  if (Test-ShouldNotifyStall -LastNotifiedAt '2026-07-25T19:59:00' -Now $stallNow) { throw 'must not re-notify within the repeat window (60s < 600s)' }
  if (-not (Test-ShouldNotifyStall -LastNotifiedAt '2026-07-25T19:45:00' -Now $stallNow)) { throw 'must re-notify once the repeat window elapses (900s >= 600s)' }
  $passed++

  # harness 默认只容忍 9 次连续 Stop Hook block，而本钩子设计上限是 20 次。不抬这个环境变量，
  # 第 9 次就会被强制结束回合、iterations 归零重数，20 次上限永远走不到（ISSUES #9）。
  $capProbe = Get-ManagedChildCommand -Cwd 'C:\demo' -SessionId 'sid-cap' -SettingsPath 'C:\settings.json' -DisplayName 'demo'
  if ($capProbe -notmatch 'CLAUDE_CODE_STOP_HOOK_BLOCK_CAP') { throw 'managed launch must raise the harness stop-hook block cap, or the 20-iteration budget is unreachable' }
  if ($capProbe -notmatch "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP='25'") { throw 'the raised cap must exceed the hook own MaxIterations (20), so the hook decides when to stop, not the harness' }
  $passed++

  # 转写存在性探测：无转写的会话 --resume 必然 exit 1，不能浪费 3 次恢复尝试（ISSUES #6）。
  $transcriptProbeId = [guid]::NewGuid().ToString()
  if (Test-TranscriptExists -SessionId $transcriptProbeId -CachedPath '') { throw 'a session that never ran a turn has no transcript and must not be reported resumable' }
  $tempTranscript = Join-Path $env:TEMP "wd-selftest-$transcriptProbeId.jsonl"
  Set-Content -LiteralPath $tempTranscript -Value '{}' -Encoding UTF8
  try {
    if (-not (Test-TranscriptExists -SessionId $transcriptProbeId -CachedPath $tempTranscript)) { throw 'a cached transcript path that exists must be honored without a full disk scan' }
  } finally {
    Remove-Item -LiteralPath $tempTranscript -Force -ErrorAction SilentlyContinue
  }
  if (Test-TranscriptExists -SessionId $transcriptProbeId -CachedPath $tempTranscript) { throw 'a stale cached path must fall back to the disk scan and report missing' }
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

if ($AdoptExternal) {
  $result = Invoke-AdoptExternal -SessionId $SessionId -SkipPermissions ([bool]$SkipPermissions)
  $result | ConvertTo-Json -Compress
  exit 0
}

if ($CloseManaged) {
  $result = Invoke-CloseManaged -SessionId $SessionId
  $result | ConvertTo-Json -Compress
  exit 0
}

if ($Refresh) {
  $result = Invoke-RefreshSessions
  $result | ConvertTo-Json -Compress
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
