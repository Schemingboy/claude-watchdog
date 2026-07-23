# CLAUDE.md — Claude 守护器开发约定

改这个代码库前必读。面向用户的说明看 [README.md](README.md) 与 [使用说明.md](使用说明.md)，本文件只放「不看就会写错」的红线。

## 运行环境（决定一切写法）

纯 PowerShell，无外部依赖。目标环境是 **Windows PowerShell 5.1 / .NET Framework 4.8**（不是 PowerShell 7 / .NET Core）。这条约束是下面多数红线的根源——凡是只在 .NET Core 存在的 API 一律不能用。

## 红线（改代码必守）

### 子进程调用 claude —— 禁 `2>&1` 混流
WinPS 5.1 下 `& $exe ... 2>&1` 会把 stderr 每行包成 ErrorRecord 塞进 stdout，一行 npm/node warning 就污染 JSON 解析（历史事故 `Invalid JSON primitive`）。**统一走 `Invoke-ClaudeCli`**（`System.Diagnostics.Process` 严格分离 stdout/stderr，JSON 只从纯净 stdout 解析，失败清缓存重试一次）。新增 claude 调用不许绕开它另写 `& $claudeExe`。

### WinPS 5.1 两个 .NET Framework 坑
- `ProcessStartInfo` **只有 `.Arguments`（单字符串），没有 `.ArgumentList`**（后者是 .NET Core 独有）。参数拼接必须按 `CommandLineToArgvW` 规则转义。
- `.cmd`/`.bat` **无法被 `Process.Start` + `UseShellExecute=$false` 直接执行**，必须路由到 `cmd.exe /d /s /c`。本机 claude 解析结果就是 `claude.cmd`，这一步不可省。

### GUI 线程禁 `Start-Process -Wait`
`ClaudeGuard.ps1` 的按钮 handler 跑在 UI 线程。`-Wait` 走 Win32 `WaitForSingleObject` 会把线程硬挂起、消息泵停摆，整个窗口冻死（曾报修）。用 `-PassThru` + `while(-not HasExited){ DoEvents; Start-Sleep 30ms }` + 超时兜底。

### GUI 操作期间禁用全部按钮
上一条让 UI 在等待期保持可响应，反而放大并发面：等待期能点第二个按钮触发第二个 hidden powershell 同时写 `watchdog-state.json`（last-writer-wins 丢 session）。`Invoke-UiAction` 期间必须禁用**全部**动作按钮，不是只禁当前那个。

### 启动/恢复必须两段式
v2.1.216 起，交互模式带 positional prompt 会进畸形路径（不写转写、不注册 agents，Stop Hook 空输出误判渠道故障）。带任务启动和崩溃恢复都要：先 `-p` 无头跑完（Stop Hook 在 `-p` 内照常逼完成），同一窗口再 `--resume` 转交互常驻。不许改回「交互 + positional prompt」。

### 产可见窗口必须用 `WScript.Shell.Run(..,1,..)`
面板/守护器跑在隐藏 powershell 里，`cmd /c start` 与 `Start-Process` 会把 `SW_HIDE` 传染给新控制台（MainWindowHandle=0）。只有 `WScript.Shell.Run` 第二参数强制 `SW_SHOWNORMAL` 能从隐藏上下文弹出真实窗口。

### `Invoke-WatchdogCommand` 参数名不能加引号
面板拼后台命令时，`-LaunchManaged` 等参数名加引号后 PowerShell 会当成位置参数值，绑定静默失败。

### 状态字段必须全量补全
`Read-WatchState` 在 `Set-StrictMode` 下运行，旧格式 state 文件缺字段会崩。新增 session 字段时，`Read-WatchState` 里要同步加 `Add-Member` 兜底。

### claude 路径会被 npm 自更新短暂改写
`Get-ClaudeExecutablePath` 三层降级（Get-Command→where.exe→常见路径），优先 `.cmd/.exe`（`.ps1` 更新时最先被删且被 PS 5.1 优先选中）。调用失败要清 `$script:ClaudePath` 缓存重解析，守护进程不能因一次更新窗口报废。

## 改完必跑的验证

```powershell
.\ClaudeWatchdog.ps1 -SelfTest                    # 决策矩阵 + 命令拼装，20 用例
Invoke-Pester .\ManagedStopHook.Tests.ps1
Invoke-Pester .\ClaudeGuard.Layout.Tests.ps1      # GUI 布局不裁切
```

改到 claude 子进程调用时，额外实跑一次确认纯净 stdout：
```powershell
. .\ClaudeWatchdog.ps1 -LibraryOnly; (Invoke-ClaudeCli -Arguments @('agents','--json')).stdout
```

## 勿手动编辑

`watchdog-state.json`、`managed-state/*.json` 是运行状态，由脚本原子写入（`.tmp.$PID` + `Move-Item`）。手动改会被下一轮扫描覆盖或触发格式失效重置。

## 深入参考

- 机制设计与取舍：`设计.md`
- 端到端验收结论与证据：`验收报告.md`、`e2e-evidence-2026-07-22.txt`
