# Claude 守护器 (Claude Watchdog)

让 Claude Code 长任务**不半途而废、崩溃能自恢复**的 Windows 守护工具。纯 PowerShell，无外部依赖。

## 解决什么问题

Claude Code 跑长任务时有两种「掉链子」：

1. **活着但提前停** —— 任务没做完就结束了当前回合，需要人到场敲「继续」。
2. **进程崩了** —— 终端意外退出，会话上下文还在，但没人重新拉起。

守护器用两层机制分别兜住：

- **Stop Hook**：回合结束时检查是否有完成标记，没有就打回让它继续（上限 20 次 / 2 小时；连续 2 回合无有效输出判为渠道故障，转交用户）。
- **Watchdog 后台进程**：每 5 秒扫描一次，会话失联 90 秒后按原 `sessionId` 恢复（崩溃时若有未跑完的后台命令，礼让最多 240 秒）。

## 快速上手

1. 双击 `打开 Claude 守护器.cmd`
2. 点「启动受管 Claude」，选工作目录 —— 弹出一个受守护的 Claude Code 终端
3. 以后主要从这个面板启动 Claude，才能获得完整守护

关闭面板不会停后台守护。要停时点「停止守护」或双击 `停止守护.cmd`。

完整操作说明见 **[使用说明.md](使用说明.md)**。

## 受管 vs 外部会话

| | 受管会话 | 外部会话 |
|---|---|---|
| 来源 | 从本工具面板启动 | 普通 CMD 自行启动 |
| 提前停 | Stop Hook 逼继续 | 不干预 |
| 崩溃 | 按原 sessionId 自动恢复 | 只观察，**不恢复** |

外部会话不恢复，是因为工具无法区分「你主动关掉」和「它崩了」，误恢复会把你刚中止的工作重跑一遍。

## 文件结构

| 文件 | 作用 |
|---|---|
| `ClaudeWatchdog.ps1` | 守护主逻辑（扫描、判活、恢复） |
| `ManagedStopHook.ps1` | Stop / UserPromptSubmit Hook，管「活着但提前停」 |
| `ClaudeGuard.ps1` | 控制面板 GUI |
| `managed-system-prompt.txt` | 注入受管会话的守护协议提示 |
| `watchdog-settings.json` | 仅受管 Claude 使用的 Hook 设置 |
| `watchdog-state.json` / `managed-state/` | 运行状态（勿手动编辑） |
| `watchdog.log` | 追加式运行日志 |
| `*.Tests.ps1` | 决策逻辑与 Hook 的单元测试 |

## 测试

```powershell
# 决策逻辑自检（内置用例）
.\ClaudeWatchdog.ps1 -SelfTest

# Pester 测试
Invoke-Pester .\ManagedStopHook.Tests.ps1
Invoke-Pester .\ClaudeGuard.Layout.Tests.ps1
```

## 已知局限（有意为之）

覆盖**小时级**任务：单任务续行封顶 20 次 / 2 小时，加上同会话上下文膨胀。**天级**任务仍走「计划落盘 + 新会话冷启动」的 SOP，两者互补不替代。首次在新目录启动可能需人工点一次目录信任框。
