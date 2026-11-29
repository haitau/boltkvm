# 全屏菜单栏卡死再次复发：killall Dock 失效，注销解除，UU 远程排除（2026-11-29）

[2026-11-18 报告](2026-11-18-fullscreen-toolbar-macos272.md)同族症状的第二次系统级复发：全屏中主控端系统菜单栏弹出后不收回。本次运行 build 277 (0.14.0)，全屏逻辑与 274 相同（272 的 orderOut 实验代码已 revert），**复发时无任何 orderOut 因素**。

环境：主控端 MacBook（macOS 27.2.1，单内置屏 3008×1692@2x），mini 经雷雳桥连接；WindowServer 自 2026-11-27 12:09 起持续运行（此前从未注销），console 会话同期建立。

## 1. 时间线

| 时间 | 事件 |
|---|---|
| 16:01 | BoltKVM 进程启动（0.14.0 首次会话），重连 mini 并进全屏；日志中工具栏 shown/hidden 配对正常，app 内状态机健康 |
| ~16:2x | 用户报告全屏菜单栏收不回去 |
| 16:24 | `killall Dock`（11-18 实测有效的一级手段）→ **用户确认未恢复**（与 11-18 不同） |
| 16:26 | 被动探针实测：WindowServer 名下 layer-24 菜单栏窗口 3008×30 持续在屏 y=0，指针位于 y=686–1123（远离顶边） |
| 16:28 | UU 远程排查：5 进程自 11-27 23:00 常驻（GUI 累计 211 CPU 分钟）；系统 CGEventTap 无一属于 UU；UU 窗口仅 2 个且均 `onScreen=false` |
| 16:31 | UU 用户态进程全部退出 + LaunchAgent `bootout` → 20 s 采样坏态纹丝不动 |
| 16:33 | `killall Dock` + `killall ControlCenter` + `killall SystemUIServer` → 菜单栏窗口仍钉在 y=0 |
| 16:37 | 用户注销重登（`last` 显示 console 会话 11-27 12:09 – 16:37 结束重建）；**WindowServer 进程未换**（pid 428，启动时间 11-27 12:09 前后一致） |
| 16:41 | BoltKVM 重启重连；用户确认全屏菜单栏恢复正常 |

## 2. 证据

【事实】卡死判据（客观、可复跑）：`CGWindowListCopyWindowInfo([.optionOnScreenOnly])` 中 layer=24、宽 3008、高 30、y=0 的窗口，在指针远离屏幕顶边时连续 20 s 在屏；健康全屏形态是菜单栏窗口停在屏外 y=-30（11-18 探针 2 基线）。探针脚本：`docs/_scratch/fs-menubar-onscreen-probe-27.2.swift`，复跑 `swiftc -O -o /tmp/mbbar <脚本> && /tmp/mbbar`（输出中 `y=-30` 为健康、`y=0` 为滞留；指针坐标同步打印以排除顶边驻留假阳性）。

【事实】UU 远程排除，四条独立证据：

1. 系统全部活跃 CGEventTap 属于 BetterAndBetter、SiriNCService、iCopy、KeyClu、Siri、Type4Me、超级右键、universalaccessd、ViewBridgeAuxiliary——没有 UU 的钩子（探针：`docs/_scratch/fs-menubar-passive-sweep-27.2.swift`）；
2. UU 名下仅 2 个窗口（主窗口 920×680、悬浮球 500×500），均 `onScreen=false`，不在菜单栏层级（layer 24），不存在"窗口顶住菜单栏"的机制；
3. UU 用户态进程全部退出后，坏态不变（16:31 采样）；
4. **11-18 上次 wedge 发生时 UU 尚未安装**（本批进程 11-27 23:00 才启动），它不可能是两次卡死的共同根因。重登录时 UU 经 `/Library/LaunchAgents/com.netease.uuremote.agent.plist` 自动回归，回归后菜单栏正常——再次旁证无关。

【事实】注销解除但 WindowServer 进程未重建：pid 428 与启动时间 11-27 12:09:09 在注销前后一致，console 会话 16:37 重建。因此本次清除坏态靠的是**登录会话重建**，不是 WindowServer 进程重建。

【推断】11-18 的"坏状态 = WindowServer 运行态"应修正为"**登录会话级坏态**"：跨 app、跨 app 重启生效属实（11-18 实测 RDP 同卡），但清除它有深浅两档——`killall Dock` 只能清较浅的一层（11-18 有效、11-29 无效），注销重建会话必然有效。

【推断】27.x 全屏 chrome 的间歇性 wedge 独立于 orderOut 操作存在：本次无任何 orderOut 仍复发。FB25636635（macOS 27.x 全屏 chrome 脆弱）的判断进一步成立。

【未经核实】本次复发的诱因与进入坏态的确切时刻未定位（16:01 会话开始后工具栏配对一直正常，坏态何时出现未知）；会话中被清除的具体状态层未定位；注销后未重做全屏态离屏采样（健康基线沿用 11-18 探针 2 的 y=-30）。

## 3. 运维梯子（更新，取代 11-18 的单一 remedy）

1. 全屏菜单栏卡死（任何 app）→ `killall Dock`：一级手段，11-18 有效、**11-29 无效**，不保证够；
2. 一级无效 → **注销并重新登录**（仅主控端；远端被控端无需动作）：11-29 实测有效；
3. BoltKVM 产品代码维持 0 改动（build 277 与 274 全屏逻辑一致）。

## 4. 待办

- 「修复全屏菜单栏」按钮（11-18 遗留裁决项）若要做，必须两级设计：先 `killall Dock` 并用离屏探针自动复验，无效再引导注销（需明确告知会中断所有 GUI 会话并触发被控端 lock-on-disconnect）。仍待用户裁决。
- UU 远程与本案无关，自启无需处理；其 GUI 后台常驻的 CPU 占用是独立的观感问题，是否处理另行裁决。
