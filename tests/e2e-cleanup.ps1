# 历史验收产物：session id（58585400/fb60e8b5）已固化为 2026-07-22 那次 e2e 的实际值，
# 本脚本仅存档、不保证可重跑。移入 tests/ 后仓库根在上一级，路径按此定位。
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
$Lab = Join-Path $Root 'e2e-lab'
$Sid = '58585400-9c73-461e-af28-6706e857cfa1'
$Manifest = Join-Path $Root "managed-state\$Sid.json"
$Evidence = Join-Path $Root 'docs\e2e-evidence-2026-07-22.txt'

function Add-Evidence { param([string]$Text) Add-Content -LiteralPath $Evidence -Value $Text -Encoding UTF8 }

Set-Content -LiteralPath $Evidence -Value "=== Claude Watchdog e2e 收尾证据 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===" -Encoding UTF8

# 1. 等崩溃恢复的续行任务完成（phase=complete 且 step-5 存在），最多 15 分钟
$deadline = (Get-Date).AddMinutes(15)
$finalPhase = 'timeout'
while ((Get-Date) -lt $deadline) {
  $phase = ''
  try { $phase = [string]((Get-Content -Raw -LiteralPath $Manifest | ConvertFrom-Json).phase) } catch {}
  $step5 = Test-Path (Join-Path $Lab 'step-5.txt')
  if ($phase -eq 'complete' -and $step5) { $finalPhase = 'complete'; break }
  if ($phase -eq 'needs_user') { $finalPhase = 'needs_user'; break }
  Start-Sleep -Seconds 10
}
Add-Evidence "恢复结果: finalPhase=$finalPhase"
Add-Evidence "--- 步骤文件（mtime 证明 step-1 未被重做、2-5 为恢复后创建）:"
Get-ChildItem $Lab -Filter '*.txt' -ErrorAction SilentlyContinue | ForEach-Object { Add-Evidence ("{0}  {1}B  {2}  content=[{3}]" -f $_.Name, $_.Length, $_.LastWriteTime.ToString('HH:mm:ss'), (Get-Content -Raw $_.FullName).Trim()) }
Add-Evidence "--- 最终 manifest:"
if (Test-Path $Manifest) { Add-Evidence (Get-Content -Raw -LiteralPath $Manifest) }
Add-Evidence "--- watchdog.log 关键行:"
Get-Content (Join-Path $Root 'watchdog.log') | Where-Object { $_ -match '58585400|e2e-crash-demo|fb60e8b5' } | Select-Object -Last 15 | ForEach-Object { Add-Evidence $_ }
Add-Evidence "--- 恢复会话转写中的续行 user 消息（证明续行 prompt 自动提交）:"
$transcript = Join-Path $env:USERPROFILE ".claude\projects\C--Users-LKs-Documents-Codex-2026-07-21-new-chat-outputs-Claude-Watchdog-e2e-lab\$Sid.jsonl"
if (Test-Path $transcript) {
  $hit = Select-String -LiteralPath $transcript -Pattern '意外退出' | Select-Object -First 1
  Add-Evidence $(if ($hit) { "FOUND continuation prompt in transcript (line $($hit.LineNumber))" } else { "continuation prompt NOT found" })
  Add-Evidence ("transcript size: {0} bytes" -f (Get-Item $transcript).Length)
}

# 2. 面板布局测试（phaseLabels 小改后的回归）
$layout = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'ClaudeGuard.Layout.Tests.ps1') 2>&1
Add-Evidence "--- 布局测试: exit=$LASTEXITCODE"
$layout | Select-Object -Last 2 | ForEach-Object { Add-Evidence ([string]$_) }

# 3. 清理：杀 e2e claude、删 manifests、停守护器、删实验目录/转写/辅助脚本/配置备份
$stale = $null
for ($i = 0; $i -lt 3; $i++) {
  try { $stale = Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction Stop | Where-Object { $_.CommandLine -match 'fb60e8b5|58585400' }; break }
  catch { Start-Sleep -Seconds 3 }
}
foreach ($p in @($stale)) { if ($p) { Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue; Add-Evidence "killed e2e claude $($p.ProcessId)" } }
Get-ChildItem (Join-Path $Root 'managed-state') -Filter '*.json' -ErrorAction SilentlyContinue | Remove-Item -Force
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'ClaudeWatchdog.ps1') -Stop | Out-Null
Start-Sleep -Seconds 2
Remove-Item $Lab -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $env:USERPROFILE '.claude\projects\C--Users-LKs-Documents-Codex-2026-07-21-new-chat-outputs-Claude-Watchdog-e2e-lab') -Recurse -Force -ErrorAction SilentlyContinue
foreach ($f in @('e2e-trust.js','e2e-run3.ps1','e2e-run4.ps1','e2e-run5.ps1','e2e-run6.ps1','e2e-run7.ps1','e2e-diag.ps1')) {
  Remove-Item (Join-Path $Root $f) -Force -ErrorAction SilentlyContinue
}
Remove-Item (Join-Path $env:USERPROFILE '.claude.json.bak-watchdog-e2e') -Force -ErrorAction SilentlyContinue
Add-Evidence "cleanup done at $(Get-Date -Format 'HH:mm:ss')；守护器已停止（日常使用从面板启动）"
Write-Output "ALL DONE — evidence at $Evidence"
