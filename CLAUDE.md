# CLAUDE.md — Claude 守护器开发约定

改这个代码库前必读。面向用户的说明看 [README.md](README.md) 与 [使用说明.md](docs/使用说明.md)，本文件只放「不看就会写错」的红线。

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
`Get-ClaudeExecutablePath` 三层降级（Get-Command→where.exe→常见路径），**优先级 `.exe` > `.cmd/.bat` > 绝不用 `.ps1`**。避开 `.ps1` 是因为它在 npm 自更新时最先被删且被 PS 5.1 优先选中；`.exe`（真 PE 二进制）优先于 `.cmd`，是因为 `Invoke-ClaudeCli` 调 `.cmd/.bat` 必须经 `cmd.exe /d /s /c` 转发，从隐藏父进程派生控制台子进程会周期性闪 CMD 窗口——`.exe` 走 `Process.Start` + `CreateNoWindow` 直调，无闪窗。拿到 `.cmd/.bat` 候选时用 `Get-PreferredClaudeExecutable` 升级到同目录 `.exe`（存在才换）。调用失败要清 `$script:ClaudePath` 缓存重解析，守护进程不能因一次更新窗口报废。

### 完成/阻塞标记是硬编码字面量，改一处必须改全部三处
Stop Hook 只认两个字面正则（`ManagedStopHook.ps1`）：完成 `<watchdog-complete\s*/\s*>`、阻塞 `<watchdog-blocked>(.*?)</watchdog-blocked>`。执行方输出别的写法（`[COMPLETE]`、`<promise>` 等）一律不匹配，会无限续行到 20 次上限。改标记语法时，Hook 正则、`managed-system-prompt.txt` 完成协议、恢复续行 prompt 三处必须同步改，缺一处执行方就无从得知该输出什么（详见 `docs/ISSUES.md` #3）。

### 面板增删按钮必须三处联动
`ClaudeGuard.ps1` 的按钮被布局测试硬断言（`tests/ClaudeGuard.Layout.Tests.ps1` 里的 `visibleButtons -ne N`）。加/删一个按钮要同步：① 加进 `$script:ActionButtons`（否则 busy 期不禁用，并发写 `watchdog-state.json` 丢 session）；② 加进 `Get-LayoutReport` 的两个按钮数组；③ 改布局测试的 `visibleButtons` 期望值。缺任一处，要么并发丢 session，要么布局测试失败。

### 结束会话按 pid 链杀 claude 进程树，绝不按窗口标题杀进程
Win11 默认终端是 Windows Terminal：**单 WT 进程承载用户所有终端窗口**，按标题匹配到再 `Stop-Process` 杀中的是 WT 本体＝团灭用户全部终端（2026-07-26 实测）；且 `Process.MainWindowTitle` 只反映活动窗口，匹配本身时灵时不灵。统一走 `Get-SessionKillPlan`（纯函数：根 pid 进程名必须像 claude 才放行——防 pid 复用误杀；子孙树绝不含 WindowsTerminal/explorer）→ `Stop-SessionProcess -ClaudePid`。杀掉 claude 树后宿主 powershell 从 `&` 返回、走到 `exit 0`，窗口（含 WT 窗格）自行干净关闭——不需要也不允许碰任何终端宿主进程。

### 受管子命令必须注入 `CLAUDE_CODE_DISABLE_TERMINAL_TITLE='1'` 且以 `exit 0` 收尾
claude 运行时持续改写终端标题（实测变成 `claude` / `⠂ Claude Code`），宿主设置的 `[短码]` 标题活不过 claude 启动——面板「聚焦窗口」按短码找窗口就永远落空。注入该变量后短码持久。窗口收尾必须 `exit 0` 而非透传 `$LASTEXITCODE`：WT 窗格 `closeOnExit=graceful` 只在退出码 0 时自关，被杀/崩溃的 claude 非零退出会留一地死窗格。两段式启动里无头阶段与交互阶段之间必须有 `if ($LASTEXITCODE -ne 0) { exit 0 }` 守卫——无头阶段被 `Stop-SessionProcess` 杀掉后，绝不能掉进交互 `--resume` 把刚关闭的会话复活成无人守护的僵尸窗口。

### 面板找窗口用 EnumWindows 按 HWND 枚举标题
`Get-Process` + `MainWindowTitle` 在 WT 下不可靠（单进程多窗口，进程级标题只反映其一）。`ClaudeGuard.ps1` 的 `Focus-SessionWindow` 走 `FindTopLevelWindowByTitleSubstring`（EnumWindows P/Invoke）。匹配子串仍是字面 `.Contains("[短码]")`，不用 `-like`（`[]` 是通配符字符类会错配）。

### 「无人值守」压不过用户 `settings.local.json` 的 `permissions.ask`
`--dangerously-skip-permissions` 只免掉「默认要问」的，**免不掉用户显式写的 `ask` 规则**。`ask` 是权威的，`--settings` 是叠加语义（只能加不能减），连 `PreToolUse` 返回 `permissionDecision: allow` 都压不过（钩子确实触发、确实返回 allow，命令照样被拒）。实验矩阵见 `docs/ISSUES.md` #5。**别再尝试从守护器侧绕开**——想真无人值守，只能改用户全局 `ask` 列表，那是用户的安全取舍，不由守护器代劳。守护器能做的是卡住时告警（见下）。

### Harness 有独立的连续 block 封顶（默认 9），必须靠环境变量抬高
Claude Code 自己数「Stop Hook 连续 block 了几次」，默认第 9 次就强制结束回合并打印 `A hook blocked the turn from ending 9 consecutive times`。这个计数器**和 Hook 自己的 `iterations` 不是一回事**：harness 计数器在「任一回合正常结束（没被 block）」时归零，Hook 的 `iterations` 只在 phase 变成 complete/needs_user/idle 或新 prompt 提交时归零。所以 Hook 的 20 次预算在默认封顶下根本走不满——实测 lks-dd 的 `iterations` 能爬到 16，但每段连续 block 最多 9 次就被 harness 掐断一次。

修法是启动子命令里注入 `$env:CLAUDE_CODE_STOP_HOOK_BLOCK_CAP='25'`（实测 `CAP=15` → 钩子被调 16 次＝1 次初判 + 15 次 block，确认可抬）。**这个值必须大于 Hook 的 `MaxIterations`（20）**，否则「何时停」的决定权在 harness 而不在我们的 Hook，20 次/2h 的设计上限就成了空话。改 `MaxIterations` 时同步抬这个数。

不要改成「读 `stop_hook_active` 就放行」——那是 harness 给「防死循环」场景的建议，我们的 Hook 本来就有 20 次/2h/空回合三重上限，读它等于第 2 次续行就投降，续行功能直接废掉。

### 卡住检测只告警，不干预
`SuspectedStuck`（busy 且转写 `stallMinutes` 无更新）只写 WARN + 桌面通知，**不自动杀进程/重启**——活着但卡住的会话被杀会丢整个上下文，代价高于继续等，且卡住原因多需人看一眼才能判。改动作分支时保留 `Test-ShouldNotifyStall` 去重闸门（每 5 秒轮询会复判，无闸门必刷屏）。

### API 报错回合不触发 Stop Hook —— 渠道故障必须由主循环检测
**硬事实：API 错误终止回合时 Claude Code 不调用 Stop Hook**，`ManagedStopHook.ps1` 的空回合检测在这条路径上是死代码（实测证据见 `docs/ISSUES.md` #11）。报错后 claude 进程仍活着、status 转 idle，若不处理会被主循环误判成「等待输入」。检测靠 `Get-TranscriptTailError`（只扫转写尾部 60 行）+ `Get-ApiErrorClass`（归类+建议）→ 新决策 `ChannelError`。三条不能动的约束：
- **busy 优先于 ChannelError**：新回合在跑说明渠道通了，尾部旧报错不该再告警（否则告警永远清不掉）。
- **`Resolve-ManagedDecision` 必须让 ChannelError 短路返回**：报错不触发 Hook，manifest 的 `phase` 停在旧值，被 `complete`/`needs_user` 盖掉就又静默。
- **只扫尾部且只在非 busy 时扫**：受管转写可达 1.4 MB+，每 5 秒全读会拖垮老机器。

### 渠道故障退避重试自愈（用户 2026-07-31 裁决，不是只告警）
502/503 是中转站上游短暂抖动，能自愈的不该停下等人。`ChannelError` 是可自愈状态：`Get-ChannelRetryPlan` 退避 **1/3/7 分钟**，最多自动重开 **3 次**，耗尽转 `NeedsUser` 叫人（与该设计取值依据均见 `docs/ISSUES.md` #11）。关键规则：
- **退避计时基准 = 首次检出故障时刻（`channelErrorSince`），不是「上次重试时刻」**。以重试时刻为基准，首轮该字段永远为空 → 每轮重判「首次」→ **永远停在 wait、一次都不重试**（2026-07-31 实际踩到）。`-SelfTest` 有 40 分钟时序断言守这个坑。
- **自动续跑 = 杀进程 + 同 sessionId `--resume` 重开**（`Restart-ChannelErrorSession`）：报错后进程仍活着，但守护器**没有 stdin 通道**能注入「继续」，原地续跑架构上做不到。代价：重开瞬间未提交的键盘输入会丢（用户已接受）。
- `PromptTooLong` 不参与重试：重开一样超限，只会白烧配额，直接叫人。
- `Get-ApiErrorClass` 规则顺序即优先级：具体特征在前、`Upstream5xx` 兜底在后，否则 `502...TLS handshake` 被通用 5xx 吃掉，丢掉「检查 Clash 端口 7897」这条建议。
- `Get-ChannelDiagnosis` 有意**不读** `cc-switch.db` 的 `provider_health`：WinPS 5.1 无内置 SQLite 驱动、外部 `sqlite3.exe` 本机未装，硬写就是永远返回 `$null` 的死代码。日后想拿真熔断状态须先确认 sqlite3.exe 可用。

### 恢复前必须确认转写已落盘
`--resume` 的唯一前提是磁盘上存在 `~\.claude\projects\**\<sessionId>.jsonl`。从未跑过任何回合的会话没有转写，`--resume` 立即 exit 1 报 `No conversation found with session ID`，而 `Start-ManagedConsole` 用 `WScript.Shell.Run` 拿不到退出码，守护器完全感知不到失败，只能干等 90s grace 反复重试到耗尽配额（ISSUES #6）。故 `Get-WatchDecision` 有 `-HasTranscript` 门（`Test-TranscriptExists`），位置在 90s Grace **之后**——刚启动的会话要留够时间写转写，抢在 Grace 前判会把正常启动误杀成不可恢复。这个探测**不能缓存 `$false`**：会话可能跑完首回合才崩，缓存住就永久误判。

### 「加入受管」只能重启式，不能热挂 Hook
运行中的进程无法补挂 Stop Hook（Hook 只在启动时随 `--settings` 装配）。故「纳管外部会话」= 写受管 manifest → 结束旧会话进程（`Get-SessionKillPlan` pid 链）→ 同 `sessionId` 用 `--resume` 重开受守护窗口（`Invoke-AdoptExternal`）。别试图给活进程原地注入 Hook。取舍详见 `docs/设计.md`。

## 改完必跑的验证

两个 `*.Tests.ps1` 是**纯断言脚本，不用 `Describe`/`It`**。用 `Invoke-Pester` 跑它们会报「0 用例」且退出码 0——看着通过，其实一条没跑。必须直接执行：

```powershell
.\ClaudeWatchdog.ps1 -SelfTest                       # 决策矩阵 + 命令拼装 + 纳管/关闭/卡住闸门/转写守卫/kill-plan/渠道故障分类与退避时序，57 用例
powershell -NoProfile -File .\tests\ManagedStopHook.Tests.ps1      # 期望 "Hook self-test passed: 10 protocol cases"
powershell -NoProfile -File .\tests\ClaudeGuard.Layout.Tests.ps1   # 期望 "PASS: ... without clipping"
```

改到 claude 子进程调用时，额外实跑一次确认纯净 stdout：
```powershell
. .\ClaudeWatchdog.ps1 -LibraryOnly; (Invoke-ClaudeCli -Arguments @('agents','--json')).stdout
```

## 勿手动编辑

`watchdog-state.json`、`managed-state/*.json` 是运行状态，由脚本原子写入（写 `.tmp.$PID` → `Move-FileAtomic`：目标存在走 `[System.IO.File]::Replace`、否则 `Move-Item`，三进程并发写不撞 Win32 183）。手动改会被下一轮扫描覆盖或触发格式失效重置。

## 深入参考

- 机制设计与取舍：`docs/设计.md`
- 端到端验收结论与证据：`docs/验收报告.md`、`docs/e2e-evidence-2026-07-22.txt`
- 已知问题与待办：`docs/ISSUES.md`
