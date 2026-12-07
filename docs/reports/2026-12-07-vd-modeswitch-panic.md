# 虚拟屏模式切换压测致 WindowServer wedge 与内核 panic（2026-12-07）

## 结论（先行）

- **压测式原生热切在本机 macOS 27.2.1 上 NO-GO**。2026-12-07 18:38–18:40，运行中的 T5 模式切换探针会话（高频 CGVirtualDisplay 创建/销毁 + CGDisplaySetDisplayMode 循环 sweep）期间，WindowServer 两次 wedge 并触发 userspace watchdog 超时，18:40 watchdogd 引发内核 panic，整机重启。
- 这不是「部分档位退化 LoDPI」级别的问题，是系统级失稳。T5 生产代码因此改向保守设计：**默认路径保持既有的销毁重建**（T1 隐私门禁原样），热切 API 保留实现但仅在 `BOLTKVM_VD_HOT_SWITCH=1` 显式开启时可达，且日志打 EXPERIMENTAL 警示。
- **单次热切的真实行为（耗时、HiDPI 保持、稳定性）未经监督验证**，属未验证项；压测期间记录的各档耗时数据只作历史记录，不构成「热切安全」的证据。

## 时间线

| 时间 | 事件 |
|---|---|
| 18:05–18:23 | 编译并多轮运行 `tools/vd-modeswitch-probe.swift`：单屏注册 11–13 个模式后做 6 档预设往返 sweep（每档最多 3 次应用尝试：事务 API → 直接调用 → 重试），另跑 `--lodpi`、预设子集、顺序对照等变体 |
| 18:24–18:33 | 多轮 `boltkvm server` loopback E2E 尝试：每轮创建虚拟屏（HiDPI 轮询 + LoDPI 回退重建）+ main 分支对照实验，反复创建/销毁 |
| 18:35 | 最后一轮 E2E server 启动（10 次重试循环中反复创建失败），进程持续存活 |
| 18:38:38 | `WindowServer_2026-12-07-18*.spin`（userspace_watchdog_timeout）第 1 次 |
| 18:39:14 | 同类 spin 第 2 次 |
| 18:40:45 | `panic-base+socd-2026-12-07-184045.000.panic`：`userspace watchdog timeout: no successful checkins from WindowServer … in 120 seconds; WindowServer last exited with reason namespace: SIGNAL, code 6` |
| 18:40+ | watchdogd 触发内核 panic，整机重启；探针与 E2E 进程随重启消失 |

诊断文件（`/Library/Logs/DiagnosticReports/`）：panic 一份、WindowServer spin 两份、`log_2026-12-07-18*.diag` 一份。文件内容可能含机器序列号/地址，不做摘录。

## 探针当时的操作形态

- 单文件探针：创建一块 CGVirtualDisplay（注册全部预设的 1×/2× 模式，去重后 11 个），随后用 CGDisplaySetDisplayMode 在 6 档预设间往返切换并读回校验；为定位 1920x1080 拒绝问题做了多组对照（子集、顺序、bank 组成），合计约 15+ 次 display 创建/销毁、50+ 次模式切换应用尝试，集中在约 30 分钟内。
- E2E 侧另有 `boltkvm server` 反复启动：每次创建虚拟屏、HiDPI 协商轮询（最长 12 s）、LoDPI 回退重建，再随退出销毁。
- panic 时刻正有一轮 E2E server 在重试循环中连续创建虚拟屏失败。

## Spike 观测数据（仅作记录，不作为安全证据）

以下数据来自最终引发失稳的同一压测会话，可信度受失稳本身影响：

- 失稳前的多次 sweep 中，3008x1692 / 1728x1117 / 2560x1440 / 2880x1620 / 3840x2160 五档切换读回均保持 2× HiDPI，confirm 耗时 409–521 ms（门禁要求 <500 ms，1728x1117 一次采样 521 ms 超出）；1920x1080 每次均被拒绝（CGError 1001）。
- 1920x1080 的 1001 根因方向：其缩放目标 backing（3840x2160）同时是独立预设的原生模式，WindowServer 不肯把它重解释为另一档的缩放模式；两组 5/6 档可通过的 bank 组成里该档仍恒败。
- 枚举形态（macOS 27.2.1）：`CGDisplayCopyAllDisplayModes` 平表只报原始 backing 尺寸；缩放对（GetWidth==逻辑、PixelWidth==2×）必须带 `kCGDisplayShowDuplicateLowResolutionModes` 枚举才能看到。直接应用原始 backing 条目会以 1:1 生效（HiDPI 丢失）。
- 模式列表填充前提：进程需有 LaunchServices 身份（最小 .app bundle 内运行，`TransformProcessType` 才成功）且 NSApplication 循环激活；裸二进制拿到的是静态单模式显示（只有系统 filler 模式）。
- 环境事实（非 T5 引入，main 分支对照实验同样复现）：本机 27.2.1 上生产路径的 NSApp-free 创建（`runServerEventLoop` 的裸 runloop 泵）模式列表不填充、HiDPI 协商失败（对照实验输出 `no 1920x1080 HiDPI variant`）。这与 [2026-11-13 报告](2026-11-13-clipboard-echo-and-hang.md)记录的「NSApp 激活时创建致协商失效」方向相反——该排序约束的平台行为随版本/机型反转，**需要后续任务复核生产创建路径在 27.2.1 上的 HiDPI 协商**（GUI helper 与 CLI 均在影响面内）。

## 设计改向（T5 代码现状）

- `BKVVirtualDisplaySwitchMode` / `BuiltinVirtualDisplay.switchMode`：实现保留（preset 门禁 + 读回校验），供监督下的人工复验与注入式测试使用；**生产默认不可达**。
- `CLI.runServer`：分辨率变更默认走既有的销毁重建路径（T1 隐私门禁原样：builtin+preferredDisplayID 场景 `allowFallbackDisplay=false`，重建失败 `exit(3)`）；仅 `BOLTKVM_VD_HOT_SWITCH=1` 时尝试热切，开启时日志打 `EXPERIMENTAL hot switch enabled` 警示。
- 会话内热切（`Server.sessionConfigHandler` + `reconfigureCapture`：SCStream.updateConfiguration + VTCompressionSession 重建 + formatKey 重置）同样仅在上述 env 开启时安装/可达；未开启时会话内 `.config` 帧与 T5 之前一样被忽略。
- 采集管道改动的另一用途（quality/colour 变更的会话内 reconfigure）不涉及显示模式切换，但当前也只能经实验性 handler 到达。
- 测试约束：单测只覆盖纯逻辑，**不得对真实显示器做模式切换**。

## 未验证 / 待人工复验

- 【未经核实】单次热切在真实会话中的行为：耗时、HiDPI 保持、以及「单次」是否就足以诱发 WindowServer 失稳。压测数据（409–521 ms confirm、5/6 档保持 2×）不外推。
- 【未经核实】会话内 `reconfigureCapture` 全链（updateConfiguration + 编码器重建 + 新 format 包下发、客户端 SessionPump 无重连重配）在真实流上的表现；loopback E2E 因本机 CLI 环境 HiDPI 协商失败（见上「环境事实」）与事故暂停，未完成。
- 【未经核实】1920x1080 之外自定义尺寸的行为（无注册模式，预期直接走重建）。

## 若将来重新评估：人工复验流程

1. 断开外接显示器；不要通过远程方式操作这台机器（wedge 时会连人一起锁死）；
2. `BOLTKVM_VD_HOT_SWITCH=1` 启动 server，客户端会话内每次只请求切换一档，人工确认画面稳定 ≥60 s 再进行下一步；全程禁止循环或定时器驱动；
3. 首选档位：3008x1692 ↔ 2560x1440 各切一次；1920x1080 预期被拒绝（CGError 1001，走重建），属预期行为不算失败；
4. 准备恢复手段（见 [open-items.md §4.5](../plans/open-items.md) 的两级 remedy）：一级 `killall Dock`，二级注销重登；若出现 userspace watchdog 倒计时（120 s 无 checkin 即 panic），以止损优先；
5. 单档复验全部通过且无异常日志后，才允许讨论把实验开关转正；任何 wedge 迹象（光标卡死、窗口不刷新）立即停止并记录。

## 关联

- 任务书：`.ai/tasks/20261207-boltkvm-10x-upgrade/T5-virtual-display-multimode-spike-and-hotswitch.md`
- 探针：`tools/vd-modeswitch-probe.swift`（头部有运行警示；单文件 swiftc 构建，需在最小 .app bundle 内运行才能协商模式）
- 实现：`Sources/CVirtualDisplay/BKVVirtualDisplay.m`（`BKVHotSwitchablePreset` 门禁）、`Sources/BoltKVMCore/CLI.swift`（env 门控）、`Sources/BoltKVMCore/Server.swift`（`reconfigureCapture`）
- 同类 wedge 的运维记录：[2026-11-18-fullscreen-toolbar-macos272.md](2026-11-18-fullscreen-toolbar-macos272.md)、[2026-11-29-fullscreen-menubar-wedge.md](2026-11-29-fullscreen-menubar-wedge.md)
