# Claude 守护器 — 待修问题记录

本文记录实盘暴露的问题。每条含：现象、复现证据、根因分析、修复方向、严重度。修复后移到「已关闭」节并注明 commit / 计划。

---

## 未关闭

> 以下三条均为 2026-08-01 那批修复的遗留，**用户决定按实际遇到再修**，不主动动手。每条都写清了「怎么确认真的碰上了」，遇到时照做即可。

### #20 `Dry Run` 守护进程残留未排查（低，但后果重）· 待用户遇到

**现象**：生产 `watchdog.log` 里有 3 行 `Dry Run：会话 … 已满足恢复条件，但未启动 Claude`（2026-07-31 13:59:26 一条、18:35:28 两条）。

**已知**：`-DryRun` 只由脚本参数经两处 `Invoke-WatchCycle -WhatIfOnly` 生效，`.cmd`/`.vbs`/`tests`/`docs` 全无传参处，故判断为手工运行残留而非固定入口误配。

**风险**：若真有一个 `-Watch -DryRun` 的守护进程常驻，它只记日志、**永不真正恢复**——守护完全失效却看不出来（日志照常滚动）。

**怎么确认碰上了**：发现会话崩溃后没被恢复、但日志里有 `Dry Run` 字样。查现存 watcher 的命令行：

```powershell
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'ClaudeWatchdog' } |
  Select-Object ProcessId, CommandLine
```

**修复方向（若确认）**：`WhatIfOnly` 时给日志打醒目前缀、面板显示演练态；另外 `Write-WatchState`（`Invoke-WatchCycle` 末尾）在 DryRun 下也无条件落盘，演练会改写真实 state、DryRun 分支还会递增 `channelRetryAttempts` 烧掉真实退避预算——一并处理。

### #21 端到端暂停验收未跑（低）· 待用户遇到

#13 的协议层与端到端 Hook 测试已覆盖（`tests/ManagedStopHook.Tests.ps1` 的 paused/orphan 两条），但真实窗口的完整闭环没跑过。

**怎么验**：起一个受管会话跑任务 → 面板右键「关闭窗口」→ 若该 claude 进程仍活着，看它后续回合**是否还出现**「第 N 次续行」日志。正常应为：不再出现，且 Hook 日志有「已暂停守护，放行本回合」。

**若发现仍在续行**：说明 #13 的修复在真实链路上没生效（协议层已验通过，优先查 manifest 的 `managed` 字段是否真的被 `Invoke-CloseManaged` 写成了 `false`）。

### #22 `iterations`/`startedAt` 连带归零，20 次/2h 双闸门实际约束力弱于文档（中）· 待裁决

**现象**：`Invoke-ManagedPromptStart`（`UserPromptSubmit` 触发）同时重置 `iterations`、`emptyTurns` **和 `startedAt`**。交互会话里用户只要偶尔说一句话，两道上限就被一起清零、永远咬合不上。日志表现为同一 sessionId 的续行计数反复「1,2,3,4 → 又回到 1」（2026-07-31 21:13–21:22 实录）。

**这不是 bug，是有意设计**：翻 phase 是为了让「新任务首回合就崩溃」能被恢复（见 CLAUDE.md「状态字段必须全量补全」一节与本文件 #9）。问题在于 `startedAt` 跟着归零属于**顺带的副作用**，使得设计承诺的「单任务 20 次 / 2 小时封顶」在交互场景下形同虚设——文档没有反映这一点。

**两个选项，待用户裁决**：
1. 接受现状，改文档措辞（把上限描述为「单次连续无人干预时段内」而非「单任务」）；
2. 让 `startedAt` 不跟着 `iterations` 归零，只在 phase 真正转终态时重置——2 小时闸门恢复原意，但长交互会话可能在中途被判超时。

**怎么确认碰上了**：一个长交互会话跑了远超 2 小时、续行次数也远超 20 次却从未触发上限提示。

---

## 已关闭

### #13 Stop Hook 完全无视「暂停」，用户点了停止仍被逼续行（高）· 已修

**现象（2026-08-01 实测坐实）**：`managed=false`（用户经面板「关闭窗口」暂停守护时写入）的会话，Stop Hook 仍返回 `decision:block` 把它打回去续行，并把 manifest 的 `phase` 从 `working` 改写成 `continuing`、`iterations` 递增。暂停对「不复活」有效，对「不逼续行」完全无效。

**复现证据**：造 `managed=false` 的 manifest + 「最后一轮未完成」的转写喂给 `ManagedStopHook.ps1`：
- 修复前：`{"decision":"block","reason":"原任务尚未标记完成…","systemMessage":"守护续行 1/20"}`，manifest 变成 `phase=continuing, iterations=1`
- 修复后：无输出（放行），manifest 三个字段原样保留

**根因**：`ManagedStopHook.ps1` 全文只有两处出现 `managed`（路径变量、新建默认值），`Invoke-ManagedStopHook` **从不读 `manifest.managed`**。判决只看完成标记 / 20 次 / 2 小时。暂停是主循环侧用 `managed=false` 表达的（`Invoke-CloseManaged` 写入，主循环读作「已暂停」）——两层对同一个开关的理解不一致：主循环认，Hook 不认。

**实害路径**：与 #14 叠加。关闭只杀旧 pid，若新窗口已拉起则杀不掉，那个活着的会话 Hook 仍挂着 → 用户以为停了，它还在自己跑。

**修复**：`Get-ManagedHookDecision` 增 `IsManaged`，暂停闸门排在所有判决之前，返回 `allow`/`phase=paused` 且原样透传计数器（暂停态不消耗续行预算）；`Invoke-ManagedStopHook` 与 `Invoke-ManagedPromptStart` 均在暂停时直接返回、不落盘。

### #14 manifest 缺失时 Hook 自认受管，并凭空造出状态文件（中）· 已修

**现象**：`Read-ManagedState` 在 manifest 不存在时默认 `managed=$true`，于是 Hook 对任何没有 manifest 的会话都照常 block，并写出一份 `managed=true` 的新 manifest。

**复现证据**：不预写 manifest 直接喂 Hook → 返回 `decision:block`，且 `managed-state/<sid>.json` 被凭空创建，内容 `"managed": true`。

**根因与影响面**：manifest 可能被 `Invoke-CloseManaged` 或 `tests/e2e-cleanup.ps1`（第 53 行无过滤清空整个 `managed-state/`）删掉。生产路径上受管会话的 manifest 一律由 `Start-ManagedClaude` / `Invoke-AdoptExternal` 在开窗**之前**写好，从不依赖这个默认值——所以默认值取 `$true` 只有坏处。

**修复**：缺失分支默认改 `$false`（保守放行）。集成测试同步改为显式预写 manifest，与生产「先写 manifest 再开窗」一致，不再依赖那个不安全的默认值。

### #15 无头阶段（-p）卡死时两层守护同时失明（高）· 已修

**现象**：恢复 / 渠道重开的无头 `-p` 阶段卡住时，窗口只印开头一行「守护任务执行中（无头阶段）」后再无输出，守护器日志也一片祥和。

**复现证据（2026-08-01 实跑两次探针）**：`claude agents --json` 对 `-p` 会话返回的键集恒为 `cwd/kind/name/pid/sessionId/startedAt`——**没有 `status` 字段**，且 `kind` 还错报成 `interactive`，无法据此区分。

**根因**：`$ClaudeStatus` 因此为空串，`Get-WatchDecision` 里 `busy` / `SuspectedStuck` 两条判据全不命中，直落 `Waiting`「等待输入」，零动作。子窗口那边是裸同步调用，没有任何超时。

**修复**：新决策 `HeadlessStuck`（判据放最前，无头阶段本就不该「等待输入」）；主循环靠**原始 status 属性是否存在**识别无头态（`Get-OptionalProperty` 会把缺失兜成 `'unknown'`，与真·未知混淆，不可用）；子命令加心跳（每分钟）+ 超时（30 分钟）。

**实现约束（改动前必读）**：心跳与超时必须放后台 runspace，主线程**保留 `&` 原生调用**——`--append-system-prompt` 传的是多行系统提示，改成 `Start-Process -ArgumentList` 手拼命令行会把换行/空格拆成多个参数（已实测生成脚本语法即崩）。超时杀与「被 `Stop-SessionProcess` 外部杀」都是非零退出但处置相反，靠超时 flag 分流：前者落到交互阶段交还控制权，后者 `exit 0` 防复活成僵尸窗。

### #16 外部会话进渠道故障重试，白烧预算后钉死 NeedsUser（中）· 已修

**现象**：外部（未受管）会话尾部有 API 报错时也被判 `ChannelError` 进入退避重试，而自愈动作 `Restart-ChannelErrorSession` 首行就要求受管、必抛「不是受管会话」。3 次预算白烧完后会话被永久钉在 `NeedsUser`。

**复现证据（2026-07-31 watchdog.log）**：外部会话 lks-88 于 20:33:33 / 20:36:38 / 20:43:40 连报三次「自动续跑失败：不是受管会话」，20:43:47 转 NeedsUser；state 里 `channelRetryAttempts=3`。

**修复**：`Get-WatchDecision` 增 `IsManaged`，`ChannelError` 要求受管；外部会话一并跳过 `Get-TranscriptTailError` 扫描（既然进不了该分支，每 5 秒读一次尾部纯属白读盘——受管转写实测可达 1.4 MB+）。

### #17 纳管 busy 会话导致源会话「莫名多出一段对话」（中）· 已修

**现象**：把正在运行的会话纳入管理后，源会话窗口里凭空出现大段文字。

**根因（2026-08-01 定位）**：那些文字**不是守护器写的**——全仓库 grep 无 `Continue from where you left off.`。纳管是重启式的，杀掉跑到一半的会话后 `--resume` 会对「被打断的回合」自动补一句继续指令让它接着跑，随后受管 Stop Hook 接力刷「原任务尚未标记完成…」。实测：lks-88 纳管于 20:45:48、转写 20:45:51 即出现该句（`isMeta=true`）；lks-33 同型（2026-07-29 16:40:56 → 08:40:59Z）。

**修复**：守护器无法抑制那句注入，唯一解是不打断（用户裁决：忙就拦下，不留旁路）。`Test-CanAdopt` 增 `ClaudeStatus` 参数，`busy` 一律拒绝（空状态不拦——agents 调用可能因 npm 自更新短暂失败，不能因此堵死纳管）；`Invoke-AdoptExternal` 杀进程前实时重扫 agents 取状态，不信可能已陈旧的 `lastStatus`；面板对 busy 行置灰并说明原因。确认框文案同步改为如实描述——旧文案说「未保存的工作可能丢失」与实测不符，真正的代价是被打断的回合会被自动接续。

### #18 graceSeconds 是死配置 / 恢复途中关闭会造出僵尸窗（低+中）· 已修

**graceSeconds**：state 里该字段从无任何读取点，真值硬编码在 `Get-WatchDecision` 的 `-lt 90`。同级的 `pollSeconds` / `stallMinutes` / `maxAttempts` 都是读 state 的，只有它不是——用户改了完全无效且无提示。已参数化并从 state 传入（缺失回落 90），实测设 30 时 45 秒即恢复、设 300 时 200 秒仍等待。

**恢复途中关闭**：`Start-ManagedConsole` 用 `WScript.Shell.Run` 拿不到新窗口 PID，恢复途中 state 里的 pid 仍是已死的旧进程。此时关闭只会把 manifest 置 `managed=false` 停掉守护，而刚拉起的新窗口既杀不掉、又从此无人守护。实测：2026-07-31 20:14:20 恢复第 2 次 → 20:14:32 关闭同会话报「未找到对应会话进程」。已加守卫：`lastDecision` 为 `Grace`/`Resume` 时拒绝关闭并说明等待条件。

### #19 SelfTest 污染生产日志（低）· 已修

`-SelfTest` 的假会话（`dead-complete` / `dead-needsuser`）经 `Remove-DeadManagedSessions` 会走 `Write-WatchLog`，每跑一次往生产 `watchdog.log` 追加两行假记录（已积累 54 行）。排查真故障时这些假行与真实记录混在一起，是本轮几个 bug 难以定位的噪音来源之一。已把 SelfTest 期间的 `$script:LogPath` 重定向到临时文件（实测运行前后生产日志行数不变）。历史 54 行保留不动。

---

### #11 渠道故障（502/503）检测与自动恢复 · 已实现，已现场验证

**现象（2026-07-31 实测坐实）**：受管会话累计 43 次 `isApiErrorMessage:true`，其中仅 6 次在 ±90 秒内有 Hook 日志且都是巧合撞上相邻回合；2026-07-30 那 10 次 502/503 的 Hook 日志一条没有。**API 错误终止回合时 Claude Code 不触发 Stop Hook**，`ManagedStopHook.ps1` 的 `emptyTurns` 空回合检测在这条路径上根本不会被执行到。主循环那边，报错后进程仍活着、status 转 idle → 误判成「等待输入」，两层守护同时失明。

**修复**：主循环扫转写尾部（`Get-TranscriptTailError`）检测报错 → 新决策 `ChannelError`；按 `Get-ChannelRetryPlan` 退避 1/3/7 分钟自动重开续跑（`Restart-ChannelErrorSession`，杀 pid 链 + 同 sessionId `--resume`）最多 3 次，耗尽才转 `NeedsUser` 通知用户。

**退避取值依据**：87 个样本，报错→下次成功回合中位 218s（p25=50s，含人类反应时间、真实更快）；用户手动打「继续」的中位延迟约 20 分钟、最长 8.5 小时。故 1/3/7 分钟覆盖实测 p75=844s 且仍快于人工。与用户全局 CLAUDE.md「连续报错 2 次即停」不冲突——那条针对盲目立即重试，退避重试有上限有升级路径。

**调试陷阱（已修）**：退避计时最初以「上次重试时刻」为基准，首轮该字段永远为空 → 永远停在 wait 一次都不重试。基准必须是「首次检出故障时刻」`channelErrorSince`。`-SelfTest` 有 40 分钟时序回归断言守。

**现场验证结论（2026-07-31 实盘）**：
- 受管会话 lks-f0 20:37:41 检出 `Upstream5xx` → 20:38:44「已自动重开会话续跑（第 1/3 次）」→ 20:38:52「已走出渠道故障（历时 9 秒，自动重开 1 次）」。自愈链路完整跑通。
- 同一批日志暴露 #16：外部会话不该进这条重试路径（已修）。

**仍未解决**：
- `Get-ChannelDiagnosis` 只能给配置开关（本地代理/failover/CCS 进程存活），**拿不到真实熔断状态**——本机未装 `sqlite3.exe`，WinPS 5.1 无内置 SQLite 驱动。要拿到需装 sqlite3（用户未确认，属系统级变更）。
- 面板不展示 `ChannelError`（避开按钮三处联动红线，仅经 `Get-StateLabel` 显示「渠道故障」文字）。

---

## 已关闭

### #12 交互模式带 positional prompt 进畸形路径（不写转写、不注册 agents）（中）· 已修

**现象**：v2.1.216 起，交互模式带 positional prompt 会进畸形路径——转写不落盘、agents 列表不注册，Stop Hook 拿空输出误判成「渠道故障」。带任务启动曾因此空转到耗尽恢复配额，且无转写时 `--resume` 注定失败（与 #6 同病）。

**根因**：v2.1.216 把「交互 + positional prompt」当成一条畸形代码路径；会话根本没有可恢复的持久化状态，Hook 也无从判断真实进度。

**已实施修复**：两段式是唯一稳妥解，不许改回——带任务启动和崩溃恢复都先 `-p` 无头跑完（Stop Hook 在 `-p` 内照常逼完成），同一窗口再 `--resume` 转交互常驻。

**关联**：CLAUDE.md「启动/恢复必须两段式」；项目记忆 `project_claude_watchdog`「改代码必守的坑」#1。

### #10 按窗口标题杀进程在 Windows Terminal 下会关掉用户所有终端（高）· 已修

**现象**（2026-07-26 上线前审计实测）：`Stop-SessionProcess` 旧实现按窗口标题 `[短码]` 匹配进程再 `Stop-Process`。Win11 默认终端是 Windows Terminal——单 WT 进程承载用户全部终端窗口。实测受管窗口落在 WT 里：① `Process.MainWindowTitle` 只反映活动窗口，同一探针窗口匹配时灵时不灵；② 一旦匹配上，杀的是 WT 本体，用户所有终端一起消失。另外 claude 启动后持续改写终端标题（实测变成 `claude`/`⠂ Claude Code`），`[短码]` 标题活不过 claude 启动，「聚焦窗口」对真实会话从未成立过（该功能 2026-07-24 落地时「纳管/关闭留手测未跑」，此次补测即命中）。

**根因**：把「会话」错当「窗口」建模。要终止的是 claude 进程树，窗口只是宿主；且进程级标题在多窗口单进程的终端宿主下不是稳定锚点。

**修复**（本 commit）：
1. 杀会话改 pid 链：新纯函数 `Get-SessionKillPlan`（根 pid 进程名必须像 claude 才放行，防 pid 复用误杀；子孙树绝不含 WindowsTerminal/explorer）；`Stop-SessionProcess` 改收 `-ClaudePid`。
2. 受管子命令注入 `CLAUDE_CODE_DISABLE_TERMINAL_TITLE='1'`：短码标题持久，聚焦功能才成立。
3. 子命令以 `exit 0` 收尾 + 两段式之间加 `if ($LASTEXITCODE -ne 0) { exit 0 }` 守卫：claude 树被杀后宿主自然退出、WT 窗格干净自关（graceful 只认退出码 0）；无头阶段被杀不再掉进交互 `--resume` 复活僵尸会话。
4. 面板聚焦改 `EnumWindows` 按 HWND 枚举标题（`FindTopLevelWindowByTitleSubstring`）。

**验证**：SelfTest 新增 kill-plan 断言（含「绝不含 WindowsTerminal」「pid 复用给空计划」）；真机 E2E：启动受管会话→标题 `[短码]` 在 claude 运行中仍存在→`Stop-SessionProcess` 后 claude 树亡、宿主 powershell 自退、WT 存活、窗口自关。

### #9 Harness 的连续 block 封顶（9）掐断 Hook 的 20 次预算（中）· 已修

**现象**：会话里频繁出现 `A hook blocked the turn from ending 9 consecutive times — overriding and ending turn. For Stop/SubagentStop hooks, check stop_hook_active in the input and return success while it's true. Set CLAUDE_CODE_STOP_HOOK_BLOCK_CAP to raise this limit.`。全库统计该消息 27 次，报告的次数**一律是 9**（`01511fbd` 22 次、`7915bd94` 5 次），无一例外。

**根因**：存在两个互不相干的计数器。

| | 谁在数 | 归零条件 | 上限 |
|---|---|---|---|
| harness 计数器 | Claude Code 自己 | 任一回合正常结束（该回合没被 block） | 默认 **9** |
| `iterations` | 我们的 `ManagedStopHook.ps1` | phase 变 complete/needs_user/idle，或 `UserPromptSubmit` 提交新 prompt | 20 |

Hook 的 20 次预算在默认封顶下走不满：每段连续 block 到第 9 次就被 harness 强行结束回合。之所以 `iterations` 仍能爬到 16（实测 <user>-dd），是因为 harness 掐断只是「结束这一个回合」，不改我们的 manifest，`iterations` 继续累加；下一段连续 block 又从 harness 的 1 数起。所以现象是锯齿而非硬顶。

**实验**（`H:/temp/cap-lab`，一个恒返回 `{"decision":"block"}` 的 Stop Hook，钩子每次调用往日志追加一行并记录 `stop_hook_active`）：

| 条件 | 钩子被调用次数 |
|---|---|
| 默认封顶 | **9**（第 1 次 `stop_hook_active=False`，第 2–9 次 `=True`） |
| `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP=15` | **16**（1 次初判 + 15 次 block） |

**已实施修复**：`Get-ManagedChildCommand` 的子命令注入 `$env:CLAUDE_CODE_STOP_HOOK_BLOCK_CAP='25'`（与 `$env:CLAUDE_WATCHDOG_MANAGED='1'` 同处）。取 25 是因为**必须大于 Hook 自己的 `MaxIterations`（20）**——否则「何时停」的决定权落在 harness 手里，我们设计的 20 次/2h 上限形同虚设。新增 2 条 SelfTest 断言锁住注入存在且数值 > 20。

**明确不采纳 harness 的建议做法**：提示里让「读 `stop_hook_active`，为 true 时返回 success」。那是给「没有自己上限、可能无限 block」的钩子防死循环用的。我们的 Hook 本来就有三重上限（20 次 / 2 小时 / 连续 2 个空回合），照做等于第 2 次续行就放行，续行功能直接废掉。故 `ManagedStopHook.ps1` 有意不读这个字段。

**严重度**：中（已消除。此前后果是续行被随机掐断，用户看到刷屏警告并以为守护失效）。

### #6 未跑过回合的会话进入恢复循环，3 次尝试全部注定失败（中）· 已修

**现象**：2026-07-25 14:22:38 启动的受管会话 `8cc596bc`（纯交互、无任务），14:22:49 注册成 idle，约 16 秒后进程消失。守护器在 14:24:40 / 14:26:15 / 14:27:49 连续 3 次恢复，全部瞬间失败，14:29:24 attempts=3 转 `NeedsUser`。

**根因**：`--resume` 的前提是存在已持久化的转写，而这个会话**从未跑过任何一个回合、因此从未生成转写文件**。证据：全盘搜 `8cc596bc*.jsonl` = 0 命中；`grep "Hook: 8cc596bc" watchdog.log` = 0 行（`UserPromptSubmit` 与 Stop Hook 一次都没触发）；manifest `phase` 全程 `idle`（只有 `Invoke-ManagedPromptStart` 会翻成 `working`，它从没被调用）。实测复现：纯交互 `--session-id <新sid>` 不提交回合则不写转写；`--resume <不存在的sid>` 无论 `-p` 还是交互都立即 exit 1 报 `No conversation found with session ID`。两段式恢复的 A、B 两段都依赖已有转写，故每次恢复窗口秒退关窗、从不注册，守护器只能干等满 90s grace 再试。

**缺陷位置**：`Start-ResumeSession`（`ClaudeWatchdog.ps1`）与 `Get-WatchDecision` 的 Resume 分支**假设受管会话一定可 `--resume`，从不校验转写是否存在**。根子在 `Start-ManagedClaude`：纯交互启动时会话立刻被标 `managed`/`autoResume=true`，而此时它还没有任何可恢复的持久化状态。次要放大因素：`Start-ManagedConsole` 用 `WScript.Shell.Run` 拿不到 PID 和退出码，恢复窗口 exit 1 秒退守护器完全感知不到，只能靠「90s 后还没注册」间接判失败。

**已实施修复**（2026-07-25）：取方向①而非②。②「等首回合之后才允许恢复」会牺牲真实场景——用户开窗、发第一条消息、首回合中途崩溃，此时转写已落盘、本该恢复，按②却因 phase 曾是 idle 而放弃。方向①直接判定「能不能 `--resume`」这个物理事实，不靠 phase 推断，覆盖面更准。

具体：新增纯函数 `Test-TranscriptExists`（先试 state 里缓存的路径，未命中再全量搜 `~\.claude\projects\**\<sessionId>.jsonl`），`Get-WatchDecision` 加 `-HasTranscript` 门，返回 `NeedsUser`。两个位置选择是要点：

- 门放在 **90s Grace 之后**——刚启动的会话还没写转写，抢在 Grace 前判会把正常启动窗口误杀成不可恢复。
- 探测只在**进程已退出**的分支做，且**每轮重查、绝不缓存 `$false`**——会话可能跑完首回合才崩，缓存住就永久误判。

同时把 `NeedsUser` 的日志理由具体化（区分「未产生转写」与「恢复已达上限」），并按③给 `Remove-DeadManagedSessions` 的移除日志补上 sessionId。

**验收**：`-SelfTest` 29→34 用例全过（新增 3 条决策矩阵：无转写不恢复 / 有转写照常恢复 / 无转写但仍在 Grace 期不抢判，加 `Test-TranscriptExists` 与 harness 封顶注入两组断言）；`ManagedStopHook.Tests.ps1` 10 例 + 集成过；布局测试 PASS。

**排除的误判**：14:27:42 那条「已移除终态受管会话 <user>（Complete）」**不是** `8cc596bc`——它的第 3 次恢复发生在 14:27:49，比移除晚 7 秒，若被移除就不可能还在数组里被恢复；且它 `lastDecision` 一路是 `Grace`、phase 全程 `idle`，不满足 `Remove-DeadManagedSessions` 的终态条件。被移除的是另一个同名 `<user>` 的旧终态会话（现存 6+ 个 phase=complete 的旧 manifest）。

**未定部分**：原始交互进程为何 16 秒内死掉无直接证据（可能用户手动关窗、启动即崩、或渠道在 idle 交互态报错退出）。旁证：同日 03:07:19 有一条 `claude agents --json 退出码 -1073741502`（0xC0000142，DLL 初始化失败），说明当天环境有过不稳定，但不能直接归因。

**严重度**：中（不丢数据，但无人值守场景下会静默耗尽恢复配额，用户以为有守护其实没有）。

---

## 已关闭

### #5 「无人值守」无法压过用户 `permissions.ask`，命令卡在弹窗上等人点（高）· 已确认为外部天花板，守护器侧无解

**现象**：2026-07-25 会话 `<user>-dd` 以 `--dangerously-skip-permissions` 启动（进程命令行实测带此参数，转写 48 条记录均为 `"permissionMode":"bypassPermissions"`），但 `rm` / `Remove-Item` / `Stop-Process` 类命令仍逐条弹窗等人确认。07:15:41 一条 `rm` 卡了 2 小时 54 分钟。

**根因**：拦截来自用户全局 `C:\Users\<user>\.claude\settings.local.json` 的 `permissions.ask` 列表（含 `Bash(rm:*)`、`PowerShell(Remove-Item *)`、`PowerShell(Stop-Process *)`）。`ask` 是权威规则，优先级高于 bypass 模式——bypass 只免掉「默认要问」的，免不掉用户显式声明「必须问我」的。注意 Claude Code 按 `&&` 拆分子命令逐条匹配，故 `python -m unittest ... && rm -f _tmp.log` 这类也会被拦。

**实验矩阵**（`-p` 无头模式不渲染弹窗，被 `ask` 拦会变成明确 denial，故可测）：

| 机制 | `rm` 结果 |
|---|---|
| 无害 `echo` + bypass（对照组，证明脚手架有效） | **执行了** |
| `--dangerously-skip-permissions` | 被拒 |
| `--settings` 写 `ask:[]` + `allow:["Bash"]` + `defaultMode:bypassPermissions` | 被拒 |
| `--permission-mode bypassPermissions` | 被拒 |
| `--allowedTools Bash` | 被拒 |
| `--settings` 挂 `PreToolUse` 返回 `permissionDecision: allow` | **被拒，且钩子确实触发并确实返回了 allow** |

denial 原文一律 `Claude requested permissions to use Bash, but you haven't granted it yet.`

**结论**：`--settings` 是**叠加语义，只能加不能减**，无法撤销 `settings.local.json` 里的 `ask` 条目；连 `PreToolUse` 的显式 allow 都压不过（最后一行给钩子加了文件日志，两次 `FIRED` + 明确 `EMIT` allow，命令照样被拒）。**守护器侧不存在任何可行绕法**，此条不作为守护器 bug 处理。唯一生效的改法是把那三条规则从用户全局 `ask` 移出，但那是全局安全取舍（影响所有会话，非仅无人值守），且与 2026-07-07 配置基线审计的门禁决策冲突，须由用户决定，守护器不代劳。

**已实施的缓解**：卡住不再静默——`SuspectedStuck` 接上真实告警（见 #7）。

### #7 `SuspectedStuck` 是死代码，「活着但卡住」全程零告警（高）· 已修

**现象**：2026-07-25 一条命中 `ask` 规则的命令卡了 2 小时 54 分钟，`watchdog.log` 全程一条 WARN 都没有。当日日志中 `SuspectedStuck` 出现次数为 0。

**根因**：`Get-WatchDecision` 会产出 `SuspectedStuck`（busy 且转写超 `stallMinutes` 无更新），但 `Invoke-WatchCycle` 里**唯一的动作分支是 `if ($decision -eq 'Resume')`**，引擎内不存在任何通知代码。故该决策只改一行日志标签，不触发任何行为。而卡在权限弹窗的会话恰好是「进程活着 + 状态 busy」，在守护器眼里与正常干活无从区分。

**已实施修复**：新增 `Test-ShouldNotifyStall`（纯函数去重闸门：首次立即告警，之后每 600s 复提一次，时间戳不可解析则 fail-open 照样告警）与 `Send-StallNotification`（写 WARN + `msg.exe` 桌面通知，通知失败静默降级绝不让守护循环崩）；watch 循环加 `SuspectedStuck` 分支，并在进展恢复后清闸门（否则 10 分钟窗口内的二次卡住会被吞掉）。新增 state 字段 `stallNotifiedAt` / `stallSeconds`，按红线在 `Read-WatchState` 与新建会话初始化两处都做兜底。**只告警不干预**——杀掉活着但卡住的会话会丢整个上下文，代价高于继续等。

**验收**：`-SelfTest` 28→29 用例全过；两个断言脚本直接执行全过；端到端实测告警落盘（log 93031→93276 字节）；模拟 30 分钟卡死 / 5 秒轮询共 360 次判定 → 正好 3 次通知（0/10/20 分钟）。

**严重度**：高（已消除）。

### #8 `Invoke-Pester` 跑本仓库测试是无效验收（中）· 已修文档

**现象**：`Invoke-Pester .\tests\ManagedStopHook.Tests.ps1` 报 `Passed: 0 Failed: 0`，退出码 0——看起来通过，实际一条用例都没执行。

**根因**：两个 `*.Tests.ps1` 是纯断言脚本，**不使用 `Describe`/`It`**（grep 计数 0）。本机装的是 Pester 3.4.0，找不到 `Describe` 块即报 0 用例并正常退出。此前 CLAUDE.md 与记忆中记录的验证命令一直是这个无效形式。

**已实施修复**：CLAUDE.md「改完必跑的验证」改为直接执行脚本，并写明各自的期望输出串，便于判断是否真跑了。

---

## 已关闭（2026-07-24 批次）

以下三条于 2026-07-24 按计划 `D:\一库\Project\plans\claude-watchdog-issues-plan-2026-07-24.md` 修复。修复前逐条到代码核实根因，与原始推断的出入已在各条「核实修正」标注。第 #4 条为同日实盘复盘另行发现并修复。

### #1 已完成 `/loop` 会话被当成崩溃重新恢复（严重）· 已修

**现象**：会话 `2bf24fa8`（西语语法成因树 `/loop`）2026-07-22 已正常收尾（29 张卡全部落盘，进度表附正式「停止总结」），进程于 2026-07-23 01:15 正常退出。但 2026-07-24 凌晨守护器仍将其重新拉起，注入「进程意外退出，已按原会话恢复」的续行 prompt，触发一整轮对已完成任务的无用重跑。

**复现证据**：
- `watchdog-state.json` 中 `2bf24fa8`：`hookPhase="complete"`、`lastDecision="Complete"`、`absentSince="2026-07-23T01:15:00"`，但 `autoResume=true`。
- `Resolve-ManagedDecision`（ClaudeWatchdog.ps1）确有 complete 防护，单元测试 `completed managed session must not resume` 也在，却仍发生恢复。

**核实修正的根因**：原推断归因于「`/loop` 定时唤醒经 `UserPromptSubmit` 把 phase 从 complete 翻回 working，防护失效」——该链路属实，但**更根本的 root cause 是 `Get-WatchDecision` 的「进程已死」分支完全忽略 `$HasLoop`**。`$HasLoop` 原本只在「活着」分支用（返回 `ScheduledSleep`），设计哲学「loop 空闲=定时休眠不推进」从未延伸到进程退出的情况。phase 翻转只是**触发条件**，真正缺的是 dead 分支缺 loop 感知。

**已实施修复**：`Get-WatchDecision` 进程已死分支加 loop 门——`if ($HasLoop) { return 'LoopEnded' }`，位置在孤儿礼让判断（`HasChild` + 240s）之后、`AutoResume`/`Resume` 之前，保证 loop 的后台命令仍享 240s 礼让，但 loop 会话进程退出即不恢复（其生命周期由自身 ScheduleWakeup 管理）。新增独立终态 `LoopEnded`（不复用 NeedsUser，语义区分），`Get-StateLabel`、GUI `$decisionLabels`、`Remove-DeadManagedSessions` 终态集合三处同步。**不改** `Invoke-ManagedPromptStart` 的 phase 翻转——它对「新任务首回合崩溃需恢复」仍必要，loop 门已从决策层中和其在 loop 场景的副作用。新增 4 个 `-SelfTest` 用例（loop 死会话不恢复 / 礼让期 loop 不抢跑 / 非 loop 恢复不变 / 活 loop 休眠不变）。

**严重度**：高（已消除）。

### #2 恢复上下文混入过时工具结果，据假状态重复劳动（高）· 已缓解

**现象**：恢复过程中第一次 `Bash` 核验读到「24 文件 / 57 行」半成品态，据此重写了一张 gustar 卡；紧接第二次核验（带 md5）却是「30 文件 / 113 行」已完成态。同一磁盘两次实时核验互相矛盾，导致误建重复卡 `gustar-construccion-dativa.md`（与已存在 `#25` 同主题），靠事后 md5 核验才发现删除。

**核实修正的根因**：`--resume` 装回上下文时重放上一会话的历史 `tool_result`（含 7-22 半成品态的旧磁盘快照），与本轮实时结果混在一起无时间标记。**这是 Claude Code `--resume` 自身行为，watchdog 无法机制性截断**——唯一可靠杠杆是恢复 prompt。

**已实施修复**：重写 `$ManagedResumePrompt`，加「状态判断」段，明确要求「本次恢复装回的上下文可能混有上一会话的历史工具结果（旧文件列表、命令输出、磁盘快照），可能已过时；任何『任务做到哪、某文件是否已写』的判断必须以本回合**重新执行**的核验为准，不要相信上下文里遗留的历史工具结果」。

**严重度**：高（已缓解，非根除——机制层不可控，靠 prompt 约束 + 执行方 Bash 核验纪律双保险）。

### #3 停止契约对执行方不透明，续行空转到 20 次上限（中）· 已修

**现象**：恢复 prompt 只说「按守护协议输出完成标记 / 阻塞标记」，未给确切语法。执行方试过 `[COMPLETE]`、`<promise>…</promise>` 均不匹配，Stop Hook 每轮 `block`，`iterations` 累加，直到读源码才发现真标记。

**核实修正的根因**：原推断怀疑「`--resume` 没重新注入系统提示」。**核实后纠正：恢复命令确实带 `--append-system-prompt $managedPrompt`（拼进 sharedArgs，resume 分支照用），标记语法已注入系统提示**。真正缺口是 `$ManagedResumePrompt` 正文没写明标记字面语法，执行方若没吃透系统提示就只能猜。

**已实施修复**：`$ManagedResumePrompt` 加「完成与阻塞标记·必须一字不差」段，直接给出 `<watchdog-complete/>` 与 `<watchdog-blocked>简短原因</watchdog-blocked>` 两个标记，要求放在回复最后一行。已核对与 `managed-system-prompt.txt`、Hook 正则逐字符一致（CLAUDE.md 三处同步红线成立）。

**严重度**：中（已消除）。

### #4 状态文件原子写偶发「文件已存在」，本轮更新丢失（低）· 已修

**现象**：`watchdog.log` 2026-07-24 16:08:06 一条 `[ERROR] 守护循环异常，本轮已跳过：Cannot create a file when that file already exists.`。三天运行仅此一次，本轮状态更新丢失、下一轮自愈，未漏恢复、未损文件。

**根因**：所有状态文件（`watchdog-state.json`、`managed-state/*.json`、`watchdog-settings.json`、`guard-ui.json`）走「写 `.tmp.$PID` → `Move-Item -Force` 覆盖」。`Move-Item -Force` 在 Windows 上不是原子操作——语义是「先删目标、再重命名」，两步间有缝。守护主循环、Stop Hook、面板 `ClaudeGuard.ps1` 是三个独立进程都会写这几个文件，当另一方持句柄或杀软/索引器瞬时锁定时，删除未落地、重命名撞上仍存在的目标，抛 Win32 183（ERROR_ALREADY_EXISTS）。16:08 即主循环 `Write-WatchState` 与另一方撞车。

**已实施修复**：三个 .ps1 各加一份本地 `Move-FileAtomic`（进程隔离，无共享库），替换全部 6 处状态写入的 `Move-Item -Force`。目标已存在时走 `[System.IO.File]::Replace`（底层单次 `ReplaceFile` syscall，无「先删后建」缝隙；WinPS 5.1/.NET 4.8 原生支持）；目标不存在时 Replace 会抛，退回 `Move-Item`；瞬时锁短退避重试 3 次（40/80/120ms）；仍失败兜底 `Move-Item -Force`——**最坏情况逐字等于旧代码**，且外层 `Invoke-WatchCycle` try/catch 照常接住跳过本轮。temp 恒与目标同目录同卷，满足 `File.Replace` 同卷要求。三分支功能实测通过（新建/覆盖/死锁兜底）。

**严重度**：低（已消除常见竞态，极端持久死锁行为不劣于旧代码）。
