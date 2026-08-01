[CmdletBinding()]
param(
  [switch]$LibraryOnly,
  [switch]$MarkStart,
  [string]$InputJson = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$ManagedStateRoot = Join-Path $Root 'managed-state'
$HookLogPath = Join-Path $Root 'watchdog.log'

function Get-HookApiErrorAdvice {
  # 与 ClaudeWatchdog.ps1 的 Get-ApiErrorClass 同一套分类，但**有意各存一份**：
  # 两个脚本各自独立运行（Hook 由 claude 直接拉起，不经守护器），跨文件 dot-source
  # 会让 Hook 依赖守护器脚本存在且可解析，任何一方出问题就双双失效。
  # 注意：Hook 在 API 报错回合基本不会被调用（2026-07-31 实测，主检测在 Watchdog 侧），
  # 这里只覆盖「Hook 确实被调用了且转写里最后是报错」的少数情况。
  param([string]$Text)
  if ($Text -match 'TLS handshake failed|tls handshake eof') { return 'TLS 握手失败，多为转发代理未走 Clash 被 GFW reset；检查 CC Switch 全局出站代理是否为 http://127.0.0.1:7897' }
  if ($Text -match '所有供应商已熔断|无可用渠道') { return '本地熔断器拒绝请求（请求未发出），等 30 秒冷却；持续亮红需清 provider_health 并重启 CC Switch' }
  if ($Text -match 'No available accounts') { return '站方账号池为空，多为模型 id 带 [1M] 但站方未开 1M 池，换裸 id 或换档' }
  if ($Text -match '429|Request rejected') { return '撞上游限速，停止重试并间隔 20 秒以上' }
  return ''
}

function Get-ManagedHookDecision {
  param(
    [string]$Text,
    [int]$Iterations,
    [datetime]$StartedAt,
    [datetime]$Now = (Get-Date),
    [int]$MaxIterations = 20,
    [double]$MaxHours = 2,
    [int]$EmptyTurns = 0,
    [bool]$IsApiError = $false,
    [int]$MaxEmptyTurns = 2,
    [string]$ErrorText = '',
    [bool]$IsManaged = $true
  )

  # 暂停闸门必须排在所有判决之前：`managed=$false` 是用户通过面板「关闭窗口」/暂停下达的
  # 明确指令（Invoke-CloseManaged 写入），主循环认它（不再复活），Hook 也必须认（不再逼续行）。
  # 2026-08-01 实测：闸门缺失时，已暂停会话仍被 block 回去续行，phase 还被改写成 continuing——
  # 「停止」这个最基本的用户控制被系统单方面忽略。计数器一并不动：暂停态不该消耗续行预算。
  if (-not $IsManaged) {
    return [pscustomobject]@{ action='allow'; phase='paused'; reason='会话已暂停守护，放行本回合'; nextIterations=$Iterations; nextEmptyTurns=$EmptyTurns }
  }

  $hasOutput = (-not $IsApiError) -and (-not [string]::IsNullOrWhiteSpace($Text))
  if ($hasOutput -and $Text -match '<watchdog-complete\s*/\s*>') {
    return [pscustomobject]@{ action='allow'; phase='complete'; reason=''; nextIterations=0; nextEmptyTurns=0 }
  }
  if ($hasOutput -and $Text -match '(?s)<watchdog-blocked>(.*?)</watchdog-blocked>') {
    return [pscustomobject]@{ action='allow'; phase='needs_user'; reason=$Matches[1].Trim(); nextIterations=$Iterations; nextEmptyTurns=0 }
  }

  # 回合结束却没有任何有效助手输出，通常是接口/渠道故障（对齐用户 SOP：连续报错 2 次即停，不空转重试）。
  $nextEmptyTurns = if ($hasOutput) { 0 } else { $EmptyTurns + 1 }
  if ($nextEmptyTurns -ge $MaxEmptyTurns) {
    $reason = "连续 $nextEmptyTurns 个回合没有有效助手输出，疑似接口或渠道故障，已暂停自动续行"
    # 带上分类建议，用户看日志就知道该动哪里，不用再自己判断是代理问题还是熔断问题。
    $advice = Get-HookApiErrorAdvice -Text $ErrorText
    if (-not [string]::IsNullOrWhiteSpace($advice)) { $reason += "。建议：$advice" }
    return [pscustomobject]@{ action='allow'; phase='needs_user'; reason=$reason; nextIterations=$Iterations; nextEmptyTurns=$nextEmptyTurns }
  }

  $nextIterations = $Iterations + 1
  if ($nextIterations -ge $MaxIterations) {
    return [pscustomobject]@{ action='allow'; phase='needs_user'; reason="已达到 $MaxIterations 次连续续行上限"; nextIterations=$nextIterations; nextEmptyTurns=$nextEmptyTurns }
  }
  if (($Now - $StartedAt).TotalHours -ge $MaxHours) {
    return [pscustomobject]@{ action='allow'; phase='needs_user'; reason="已达到 $MaxHours 小时连续运行上限"; nextIterations=$nextIterations; nextEmptyTurns=$nextEmptyTurns }
  }
  $reason = if ($nextEmptyTurns -gt 0) {
    '上一回合没有产生有效输出，可能是临时接口故障。请核对原任务状态，只继续未完成的部分。'
  } else {
    '原任务尚未标记完成。先检查文件、测试和日志，只继续未完成部分。'
  }
  return [pscustomobject]@{ action='block'; phase='continuing'; reason=$reason; nextIterations=$nextIterations; nextEmptyTurns=$nextEmptyTurns }
}

function Get-LastAssistantOutcome {
  param([string]$TranscriptPath)
  $outcome = [pscustomobject]@{ text=''; isApiError=$false; errorText='' }
  if (-not (Test-Path -LiteralPath $TranscriptPath)) { return $outcome }
  $lines = @(Get-Content -LiteralPath $TranscriptPath)
  $lastHumanIndex = -1
  for ($index = $lines.Count - 1; $index -ge 0; $index--) {
    try {
      $candidate = $lines[$index] | ConvertFrom-Json
      if ([string]$candidate.message.role -ne 'user') { continue }
      $hasSourceTool = $null -ne $candidate.PSObject.Properties['sourceToolAssistantUUID'] -and $null -ne $candidate.sourceToolAssistantUUID
      $hasToolResult = $false
      foreach ($block in @($candidate.message.content)) {
        if ($null -ne $block.PSObject.Properties['type'] -and [string]$block.type -eq 'tool_result') { $hasToolResult = $true; break }
      }
      if (-not $hasSourceTool -and -not $hasToolResult) { $lastHumanIndex = $index; break }
    } catch {
      continue
    }
  }
  if ($lastHumanIndex -lt 0) { return $outcome }
  for ($index = $lastHumanIndex + 1; $index -lt $lines.Count; $index++) {
    try {
      $entry = $lines[$index] | ConvertFrom-Json
      if ([string]$entry.message.role -ne 'assistant') { continue }
      $entryIsError = $null -ne $entry.PSObject.Properties['isApiErrorMessage'] -and [bool]$entry.isApiErrorMessage
      foreach ($block in @($entry.message.content)) {
        if ([string]$block.type -ne 'text' -or [string]::IsNullOrWhiteSpace([string]$block.text)) { continue }
        if (-not $entryIsError -and [string]$block.text -match '^\s*API Error:') { $entryIsError = $true }
        if ($entryIsError) { $outcome.errorText = [string]$block.text; continue }
        $outcome.text = [string]$block.text
        $outcome.isApiError = $false
      }
      if ($entryIsError) { $outcome.isApiError = $true }
    } catch {
      # Ignore a malformed transcript line; other lines remain usable.
    }
  }
  return $outcome
}

function Get-ManagedStatePath {
  param([string]$SessionId)
  if (-not (Test-Path -LiteralPath $ManagedStateRoot)) { New-Item -Path $ManagedStateRoot -ItemType Directory -Force | Out-Null }
  return Join-Path $ManagedStateRoot "$SessionId.json"
}

function Read-ManagedState {
  param([string]$SessionId)
  $path = Get-ManagedStatePath $SessionId
  if (Test-Path -LiteralPath $path) {
    $state = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
  } else {
    # manifest 不存在 ⇒ 保守认定「不受管」。受管会话的 manifest 一律由 Start-ManagedClaude /
    # Invoke-AdoptExternal 在启动前写好（含 managed=true），不依赖这里的默认值；反过来，
    # manifest 可能被 Invoke-CloseManaged 或 tests/e2e-cleanup.ps1（无过滤清空 managed-state/）删掉。
    # 旧默认 $true 会让 Hook 在 manifest 缺失时自认受管、照常 block，并凭空写出一份
    # managed=true 的状态文件（2026-08-01 实测复现）——等于把一个没人守护的会话锁进续行循环。
    $state = [pscustomobject]@{ sessionId=$SessionId; managed=$false; iterations=0; emptyTurns=0; startedAt=(Get-Date).ToString('o'); phase='idle'; reason=''; updatedAt=(Get-Date).ToString('o') }
  }
  foreach ($property in @(
    @{Name='managed';Value=$true}, @{Name='iterations';Value=0}, @{Name='emptyTurns';Value=0}, @{Name='startedAt';Value=(Get-Date).ToString('o')},
    @{Name='phase';Value='idle'}, @{Name='reason';Value=''}, @{Name='updatedAt';Value=(Get-Date).ToString('o')}
  )) {
    if ($null -eq $state.PSObject.Properties[$property.Name]) { $state | Add-Member -NotePropertyName $property.Name -NotePropertyValue $property.Value }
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

function Write-ManagedState {
  param($State)
  $path = Get-ManagedStatePath ([string]$State.sessionId)
  $temp = "$path.tmp.$PID"
  $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $temp -Encoding UTF8
  Move-FileAtomic -Temp $temp -Destination $path
}

function Write-HookLog {
  param([string]$Message, [string]$Level='INFO')
  $line = '{0} [{1}] Hook: {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  Add-Content -LiteralPath $HookLogPath -Value $line -Encoding UTF8
}

function Invoke-ManagedPromptStart {
  param($HookInput)
  # 新用户任务提交即把 phase 翻出 complete/needs_user——否则新任务首回合中途崩溃时，
  # 残留的 complete 会让 Watchdog 误判「已完成、无需恢复」。
  $sessionId = [string]$HookInput.session_id
  if ([string]::IsNullOrWhiteSpace($sessionId)) { throw 'PromptStart input lacks session_id.' }
  $state = Read-ManagedState $sessionId
  # 暂停会话（含 manifest 已被删除的情形）不翻 phase、不落盘：否则会把一份已删除的状态文件
  # 凭空写回来。翻 phase 的必要性（见 CLAUDE.md 坑 #8）只针对受管会话，这里跳过不影响它。
  if ($null -ne $state.PSObject.Properties['managed'] -and -not [bool]$state.managed) { return $null }
  $state.phase = 'working'
  $state.reason = ''
  $state.iterations = 0
  $state.emptyTurns = 0
  $state.startedAt = (Get-Date).ToString('o')
  $state.updatedAt = (Get-Date).ToString('o')
  Write-ManagedState $state
  return $null
}

function Invoke-ManagedStopHook {
  param($HookInput)
  $sessionId = [string]$HookInput.session_id
  $transcriptPath = [string]$HookInput.transcript_path
  if ([string]::IsNullOrWhiteSpace($sessionId) -or [string]::IsNullOrWhiteSpace($transcriptPath)) { throw 'Stop Hook input lacks session_id or transcript_path.' }

  $state = Read-ManagedState $sessionId

  # 暂停会话直接放行并原样退出：不动计数器、不改 phase、不落盘。
  # 落盘也要跳过——否则 Read-ManagedState 的字段兜底会把 manifest 重写一遍，
  # 在「manifest 已被删除」这条路径上等于凭空造出一份状态文件（2026-08-01 实测见过）。
  $isManaged = $true
  if ($null -ne $state.PSObject.Properties['managed']) { $isManaged = [bool]$state.managed }
  if (-not $isManaged) {
    Write-HookLog "$sessionId 已暂停守护，放行本回合（不续行、不计数）。"
    return $null
  }

  if ([string]$state.phase -in @('complete','needs_user','idle')) {
    $state.iterations = 0
    $state.emptyTurns = 0
    $state.startedAt = (Get-Date).ToString('o')
  }
  $outcome = Get-LastAssistantOutcome $transcriptPath
  $decision = Get-ManagedHookDecision -Text ([string]$outcome.text) -Iterations ([int]$state.iterations) -StartedAt ([datetime]::Parse([string]$state.startedAt)) -EmptyTurns ([int]$state.emptyTurns) -IsApiError ([bool]$outcome.isApiError) -ErrorText ([string]$outcome.errorText) -IsManaged $isManaged
  $state.iterations = [int]$decision.nextIterations
  $state.emptyTurns = [int]$decision.nextEmptyTurns
  $state.phase = [string]$decision.phase
  $state.reason = [string]$decision.reason
  $state.updatedAt = (Get-Date).ToString('o')
  Write-ManagedState $state

  if ($decision.action -eq 'block') {
    Write-HookLog "$sessionId 第 $($state.iterations) 次续行。"
    return [pscustomobject]@{ decision='block'; reason=$decision.reason; systemMessage="守护续行 $($state.iterations)/20" }
  }
  if ($decision.phase -eq 'needs_user') { Write-HookLog "$sessionId 需要用户：$($decision.reason)" 'WARN' }
  return $null
}

if ($LibraryOnly) { return }

try {
  $raw = if (-not [string]::IsNullOrWhiteSpace($InputJson)) { $InputJson } else { [Console]::In.ReadToEnd() }

  # 输入验证：必须是合法 JSON，且包含必要字段
  if ([string]::IsNullOrWhiteSpace($raw)) {
    Write-HookLog "Hook 输入为空，放行当前回合。" 'WARN'
    exit 0
  }

  try {
    $hookInput = $raw | ConvertFrom-Json
  } catch {
    # 记录原始输入前 200 字符以便排查（避免日志爆炸）
    $rawPreview = if ($raw.Length -gt 200) { $raw.Substring(0, 200) + '...' } else { $raw }
    Write-HookLog "Hook 输入不是合法 JSON，放行当前回合。原始输入: $rawPreview" 'ERROR'
    exit 0
  }

  # 验证必要字段存在
  $sessionId = if ($null -ne $hookInput.PSObject.Properties['session_id']) { [string]$hookInput.session_id } else { '' }
  if ([string]::IsNullOrWhiteSpace($sessionId)) {
    Write-HookLog "Hook 输入缺少 session_id 字段，放行当前回合。" 'ERROR'
    exit 0
  }

  if ($MarkStart) {
    Invoke-ManagedPromptStart $hookInput | Out-Null
  } else {
    $result = Invoke-ManagedStopHook $hookInput
    if ($null -ne $result) { $result | ConvertTo-Json -Compress }
  }
} catch {
  Write-HookLog "Hook 执行异常并放行当前回合：$($_.Exception.Message)" 'ERROR'
  exit 0
}
