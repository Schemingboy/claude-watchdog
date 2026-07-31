Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 测试脚本移入 tests/ 后，被测脚本与 managed-state 仍在仓库根，上跳一级定位。
$repoRoot = Split-Path -Parent $PSScriptRoot
$hookPath = Join-Path $repoRoot 'ManagedStopHook.ps1'
. $hookPath -LibraryOnly

function Assert-Equal {
  param($Actual, $Expected, [string]$Label)
  if ($Actual -ne $Expected) { throw "$Label expected '$Expected', got '$Actual'" }
}

$now = Get-Date
$cases = @(
  @{ Name='unfinished'; Text='still working'; Iterations=0; Started=$now; Action='block'; Phase='continuing'; ExpectNextEmpty=0 },
  @{ Name='complete'; Text='done <watchdog-complete/>'; Iterations=2; Started=$now; Action='allow'; Phase='complete'; ExpectNextEmpty=0 },
  @{ Name='blocked'; Text='<watchdog-blocked>需要登录</watchdog-blocked>'; Iterations=2; Started=$now; Action='allow'; Phase='needs_user' },
  @{ Name='iteration-limit'; Text='still working'; Iterations=19; Started=$now; Action='allow'; Phase='needs_user' },
  @{ Name='time-limit'; Text='still working'; Iterations=1; Started=$now.AddHours(-3); Action='allow'; Phase='needs_user' },
  @{ Name='empty-first'; Text=''; Iterations=0; Started=$now; Action='block'; Phase='continuing'; ExpectNextEmpty=1 },
  @{ Name='empty-second'; Text=''; Iterations=1; Started=$now; EmptyTurns=1; Action='allow'; Phase='needs_user'; ExpectNextEmpty=2 },
  @{ Name='api-error-ignores-marker'; Text='done <watchdog-complete/>'; Iterations=0; Started=$now; IsApiError=$true; Action='block'; Phase='continuing'; ExpectNextEmpty=1 },
  @{ Name='api-error-second'; Text='API Error: 503'; Iterations=1; Started=$now; EmptyTurns=1; IsApiError=$true; Action='allow'; Phase='needs_user'; ExpectNextEmpty=2 },
  @{ Name='output-resets-empty-count'; Text='still working'; Iterations=1; Started=$now; EmptyTurns=1; Action='block'; Phase='continuing'; ExpectNextEmpty=0 }
)

foreach ($case in $cases) {
  $emptyTurns = if ($case.ContainsKey('EmptyTurns')) { [int]$case.EmptyTurns } else { 0 }
  $isApiError = if ($case.ContainsKey('IsApiError')) { [bool]$case.IsApiError } else { $false }
  $decision = Get-ManagedHookDecision -Text $case.Text -Iterations $case.Iterations -StartedAt $case.Started -Now $now -MaxIterations 20 -MaxHours 2 -EmptyTurns $emptyTurns -IsApiError $isApiError
  Assert-Equal $decision.action $case.Action "$($case.Name) action"
  Assert-Equal $decision.phase $case.Phase "$($case.Name) phase"
  if ($case.ContainsKey('ExpectNextEmpty')) { Assert-Equal $decision.nextEmptyTurns $case.ExpectNextEmpty "$($case.Name) nextEmptyTurns" }
}

# 报错分类：needs_user 的 reason 必须带上可直接照做的建议，否则用户只看到「疑似渠道故障」，
# 还得自己判断是代理问题还是熔断问题（两者处置完全不同）。
$adviceCases = @(
  @{ Name='tls'; Text='API Error: 502 请求转发失败: TLS handshake failed: tls handshake eof.'; Expect='7897' },
  @{ Name='tripped'; Text='API Error: 503 所有供应商已熔断，无可用渠道.'; Expect='熔断' }
)
foreach ($adviceCase in $adviceCases) {
  $decision = Get-ManagedHookDecision -Text '' -Iterations 1 -StartedAt $now -Now $now -EmptyTurns 1 -IsApiError $true -ErrorText $adviceCase.Text
  Assert-Equal $decision.phase 'needs_user' "$($adviceCase.Name) phase"
  if ([string]$decision.reason -notmatch [regex]::Escape($adviceCase.Expect)) { throw "$($adviceCase.Name) reason should carry actionable advice, got: $($decision.reason)" }
}
# 无报错原文时不能凭空编建议，reason 保持原样。
$plainDecision = Get-ManagedHookDecision -Text '' -Iterations 1 -StartedAt $now -Now $now -EmptyTurns 1 -IsApiError $true
if ([string]$plainDecision.reason -match '建议：') { throw 'no advice should be fabricated when the error text is unknown' }

$testRoot = Join-Path $env:TEMP "claude-watchdog-hook-test-$PID"
New-Item -Path $testRoot -ItemType Directory -Force | Out-Null
$sessionId = [guid]::NewGuid().ToString()
try {
  $transcript = Join-Path $testRoot 'transcript.jsonl'
  $oldComplete = @{ message = @{ role='assistant'; content=@(@{ type='text'; text='<watchdog-complete/>' }) } } | ConvertTo-Json -Compress -Depth 5
  $newUser = @{ message = @{ role='user'; content='new task' } } | ConvertTo-Json -Compress -Depth 5
  $record = @{ message = @{ role='assistant'; content=@(@{ type='text'; text='still working' }) } } | ConvertTo-Json -Compress -Depth 5
  Set-Content -LiteralPath $transcript -Value @($oldComplete,$newUser,$record) -Encoding UTF8
  $input = @{ session_id=$sessionId; transcript_path=$transcript } | ConvertTo-Json -Compress
  $blockOutput = $input | & powershell -NoProfile -ExecutionPolicy Bypass -File $hookPath
  if (($blockOutput -join '') -notmatch '"decision":"block"') { throw 'integration block output missing' }

  $completeRecord = @{ message = @{ role='assistant'; content=@(@{ type='text'; text='<watchdog-complete/>' }) } } | ConvertTo-Json -Compress -Depth 5
  Set-Content -LiteralPath $transcript -Value @($oldComplete,$newUser,$completeRecord) -Encoding UTF8
  $completeOutput = $input | & powershell -NoProfile -ExecutionPolicy Bypass -File $hookPath
  if (-not [string]::IsNullOrWhiteSpace(($completeOutput -join ''))) { throw "integration complete output should be empty: $($completeOutput -join ' ')" }

  # 渠道故障场景：连续两个回合只有 isApiErrorMessage，第一次 block 重试，第二次转 needs_user。
  $errorSessionId = [guid]::NewGuid().ToString()
  $errorTranscript = Join-Path $testRoot 'error-transcript.jsonl'
  $apiErrorRecord = @{ isApiErrorMessage=$true; message = @{ role='assistant'; content=@(@{ type='text'; text='API Error: error_max_budget_usd' }) } } | ConvertTo-Json -Compress -Depth 5
  Set-Content -LiteralPath $errorTranscript -Value @($newUser,$apiErrorRecord) -Encoding UTF8
  $errorInput = @{ session_id=$errorSessionId; transcript_path=$errorTranscript } | ConvertTo-Json -Compress
  $firstErrorOutput = $errorInput | & powershell -NoProfile -ExecutionPolicy Bypass -File $hookPath
  if (($firstErrorOutput -join '') -notmatch '"decision":"block"') { throw 'first api-error turn should block and retry once' }
  $secondErrorOutput = $errorInput | & powershell -NoProfile -ExecutionPolicy Bypass -File $hookPath
  if (-not [string]::IsNullOrWhiteSpace(($secondErrorOutput -join ''))) { throw 'second consecutive api-error turn should allow (needs_user)' }
  $errorState = Get-Content -Raw -LiteralPath (Join-Path $repoRoot "managed-state\$errorSessionId.json") | ConvertFrom-Json
  if ([string]$errorState.phase -ne 'needs_user') { throw "after two api-error turns phase should be needs_user, got $($errorState.phase)" }

  # MarkStart：新任务提交把 complete/needs_user 翻成 working（否则新任务首回合崩溃不会被恢复）
  $markOutput = $errorInput | & powershell -NoProfile -ExecutionPolicy Bypass -File $hookPath -MarkStart
  if (-not [string]::IsNullOrWhiteSpace(($markOutput -join ''))) { throw 'MarkStart should produce no output' }
  $markState = Get-Content -Raw -LiteralPath (Join-Path $repoRoot "managed-state\$errorSessionId.json") | ConvertFrom-Json
  if ([string]$markState.phase -ne 'working') { throw "after MarkStart phase should be working, got $($markState.phase)" }
  if ([int]$markState.iterations -ne 0 -or [int]$markState.emptyTurns -ne 0) { throw 'MarkStart must reset iteration counters' }
} finally {
  Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
  # 只清理本测试产生的会话状态文件，不能动真实 managed-state 目录。
  Get-ChildItem -LiteralPath (Join-Path $repoRoot 'managed-state') -Filter '*.json' -ErrorAction SilentlyContinue |
    Where-Object { $_.BaseName -eq $sessionId -or ($null -ne (Get-Variable -Name errorSessionId -ErrorAction SilentlyContinue) -and $_.BaseName -eq $errorSessionId) } |
    Remove-Item -Force -ErrorAction SilentlyContinue
}

Write-Output "Hook self-test passed: $($cases.Count) protocol cases + integration (incl. api-error path)"
