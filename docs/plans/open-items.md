# 未完成事项与已知问题

> 更新日期：2026-12-16（v0.20.4 后审计修复链）。本清单聚焦**当前开放项**、**长期外部约束**与 **v0.19.0–v0.20.4 近期演进**；v0.10–v0.18.0 期间已完成的核心工程事项、历史排查备忘（B1–B20）、夜间处理（A-1–A-7）与外部评审记录已归档至 [`archive/history-2026-10-12.md`](archive/history-2026-10-12.md)。

## 1. 当前开放项（截至 2026-12-16）

| 事项 | 当前状态 | 说明与触发条件 |
|---|---|---|
| GUI 客户端防熄屏（T2） | 代码已落地 / 待实机验收 | `ClientSessionActivityPolicy` 去掉 `.idleDisplaySleepDisabled`（保留 `.userInitiated` / `.latencyCritical`），本机可正常熄屏且会话不断；三处保留点（Server / CLI render / pattern）加护栏注释。实机 4 项（静置自动熄屏、熄屏期间会话不断、唤醒 1–2 s 恢复、被控端持续供帧）尚未执行，未闭环 |
| gpu-raw 双机 10 分钟冒烟与夜间长验 | 待实机窗口 | 目前仅 M5 Pro 单机 4K/6K 实测与离屏/单测覆盖；需雷雳桥双机 60 fps 冒烟 + 夜间窗口，重点观察拥塞丢分片后的 ProRes 重锚定频率与客户端裸块队列溢出（[gpu-raw 报告](../reports/2026-12-15-gpu-raw-tile.md) §4） |
| gpu-raw GUI `--render` 窗口级渲染验证 | 未验证 | 测试红线禁止 MTKView/NSWindow，仅离屏纹理逐像素往返 + Metal 编码顺序契约覆盖；需实机 GUI 会话目视确认 `submitRawTiles` 与 ProRes 回退帧同 buffer 排序 |
| `auto-hybrid-prores` / 统一帧模型 | 代码已落地（opt-in，未验证双机） | `FramePipeline.swift` 统一 frameID/baselineID/kind/capturePTS/admission 账本；`Server+AutoHybridProRes.swift` 用 GPU 精确 diff + LZ4 脏块走 tileFrame，脏区占比/压缩字节/LZ4 耗时/队列压力超预算回退 ProRes 422 整帧，沿用 T6/T7 投递门禁与重锚定不变量；8 个本机单测（真实 Metal + 收集型传输替身）已通过。待补：双机 10 分钟 / 夜间长验、`--render` 窗口级验证、默认参数调优；在拿到证据前不设默认 |
| Unicode committed-text 输入注入 | 已落地（待双机验证） | `RemoteAction.unicodeText`(13) + `CGEventKeyboardSetUnicodeString`，UTF-16 分块避开代理对；主控菜单「粘贴为 Unicode 文本」。单测覆盖 wire 往返/分块/服务端分派，未做真实被控端注入的端到端验证 |
| GUI 编码器/配置收敛 | 已落地 | 被控端面板「会话档位」Auto/Quality/Latency 映射 codec+质量并写回偏好；实验性 codec（hevc/gpu-raw/auto-hybrid-prores）保留 `defaults write` 高级入口 |
| 剪贴板旧端兼容边界 | 文档已同步 | 内存条目仅发向宣告 Promise 能力的对端，旧 zip/flat 清单路径已删除；双端需 v0.19+ 互传（[user-guide](../user-guide.md) 兼容矩阵）；旧固定盐候选默认拒绝（`BOLTKVM_ALLOW_LEGACY_SALT=1` 显式开启） |
| 本轮审计修复边界 | P1×2 + P2×8 已修复（`3b090d8`–`48de181`），双机长验待跑 | 2026-12-16 6 个本地提交覆盖剪贴板多根流整批提交、Promise 指纹/重复粘贴、密钥保存失败、`Server.stop()` 先停采集再拆资源、裸块溢出重锚定、FPS 口径、QUIC readyQueue 清理；三轮审核待修清单已全部落地（全量 439/0），结论与取舍见 [2026-12-16 审核报告](../reports/2026-12-16-audit-fixes-review.md) §3/§6；双机长验按 [清单](dual-machine-long-run-checklist.md) 执行 |
| T12 双端实跑收益复测 | 待实机窗口 | 验证 0.20.2 双端升级后 6K 高内存压力下的客户端 RSS 曲线与新旧混连互操作（[T12 报告](../reports/2026-12-10-chunked-aead.md)） |
| QUIC 视频面高码率丢帧归因与调优 | 待实机窗口 | 6K ProRes 洪峰（0.6–2 Gbps）下 QUIC 丢帧率 17.6% vs TCP 8.6%，19h 长会话 render P50 62.7 ms / 1009 次 SLO 告警；同负载 TCP 仅 ~2% 丢帧（[归因报告](../reports/2026-12-11-quic-video-lag-triage.md) §1） |
| hybrid video 子模式编码成本 | 待查 | 6K HEVC encLat 32–43 ms（高于 ProRes 的 16.4 ms，疑似 BGRA 输入转换）且 `inFlight=1` 下动态期丢帧率偏高；tiles 路径 ~3 ms 已达标（同上报告 §5） |
| `sendByteCap` 6K 适配评估 | 待排期 | 8 MiB 上限对均帧 ~5 MB 的 6K ProRes 仅容 1–2 帧在途，拥塞丢帧触发过早（同上报告 §2） |
| GUI 编码器选项 | 三档已覆盖 / 实验项保留高级入口 | 常用组合走面板档位；gpu-raw/auto-hybrid-prores 仍需 `defaults write io.github.boltkvm server.codec <值>` + 重启 helper |
| 实验 C（6K 原生 Hybrid444 vs ProRes 422） | 部分完成 | 2026-12-11 用户实机切 hybrid：打字 tiles P50 ~3 ms、码率降 ~20 倍，主观"好不少"；动态 video 路径见上项。三场景系统对比仍待窗口（[门禁报告](../reports/2026-12-08-perf-slimming-gate.md) §3–§4） |
| 夜间长跑窗口（0.20.x） | 待排期 | 0.20.1 已完成 65s 6K 压测（410.9 MB / 0 Swap）；完整 8 小时夜间长跑待排期 |
| CI 时敏用例 `--skip` 恢复 | 观察中 | 2026-12-11 对 `macos-26` runner 高负载抖动的 **9 个时敏用例按家族临时 `--skip`**（QUIC 真实回环 8 个 + helper 真 socket 帧化 1 个；本地 `./scripts/test.sh` 仍全量 344/1/0）；待 runner 平稳或迁 `macos-26-large`/nightly 后移除 |
| R-2 HEVC 低延迟完整管线 | 待双端窗口 | 客户端丢帧→IDR 恢复已落地（P50 30 ms，[测量报告](../reports/2026-12-04-r1-r2-r6-measurements.md)）；`EnableLowLatencyRateControl` + 1 帧在途管线待搭 |
| 物理拔雷雳线实时落有线口整链验证 | 待人工窗口 | `--bind auto` 有线回退已落地并验证传输/认证 E2E；物理拔线实测待一次性人工拔插窗口（[有线回退报告](../reports/2026-12-06-wired-lan-fallback.md)） |
| R-5 基础款芯片（M1/M2/M3）ProRes 探针实测 | blocked（无硬件） | 探针失败回退路径已代码审查覆盖，待获得无 ProRes 引擎的基础款机器补测 |

## 2. 暂不实现或受限于外部条件的事项

| 事项 | 当前状态 | 原因与触发条件 |
|---|---|---|
| R3 远端锁屏自动输入登录密码 | 暂不实现 | `loginwindow` 处于 Secure Input 保护下，普通用户态进程的 `CGEventPost` 会被系统丢弃；自动解锁需引入 root 特权 helper 与私有认证接口，超出当前无公证单应用边界。当前锁屏解锁统一走系统 VNC |
| 多显示器同时采集与传输 | 不支持 | 被控端仅创建并采集单块虚拟屏；多屏需扩展多路 `SCStream` 与选屏 UI，当前无使用需求 |
| 睡眠/唤醒、物理拔插雷雳线、网络切换恢复 | 待人工实测 | 需人工在物理设备前执行合盖与拔插操作 |
| Glass-to-glass 高速相机延迟基准 | 待外部设备实测 | 需使用外部高速相机同时拍摄本地与远端显示器测量含面板响应的物理延迟 |
| macOS 大版本升级后 TCC 回归 | 按需执行 | 待系统升级时使用 `boltkvm doctor` 验证 |
| 蓝牙耳机物理断电/重连后音频恢复 | 修复后已用默认输出来回切换验证 | 需按原始步骤实际关闭耳机再连接复核；等价触发见 [B18 报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |

## 3. 近期演进汇总（v0.19.0–v0.20.4）

- **0.19.0（T1–T11）**：传输安全与零拷贝热路径、认证缓存与固定盐默认拒绝、全屏 HUD、门控虚拟屏热切、UDS 控制面、硬件光标同步、脏矩形混合编码（`--codec hybrid`）、QUIC 四流与 Bonjour 发现（`--transport quic/auto`，默认仍 TCP）、Promise 懒拉取剪贴板与流式文件传输（[M3 Spike 报告](../reports/2026-12-07-m3-spikes.md)）。
- **v0.20.0**：TCP `writev` 零拷贝、硬件 AES-256-GCM 协商（4 MiB 帧 8.66×）、QUIC TLS 1.3 单层去重、主控端三面板迁 SwiftUI（[发布记录](../reports/2026-12-10-v0.20.0-release.md)、[门禁报告](../reports/2026-12-08-perf-slimming-gate.md)、[ADR-0005](../adr/0005-quic-four-stream-transport.md)）。
- **v0.20.1**：修复 6K ProRes 会话客户端 autorelease 滞留导致的内存暴涨（15.9 GB → 410.9 MB，0 Swap）、每主机传输选择（TCP / QUIC / auto）与状态栏/HUD 传输层指示、QUIC 建连超时覆盖四流建流（[发布记录](../reports/2026-12-10-v0.20.1-release.md)）。
- **v0.20.2**：T12 分片 AEAD（256 KiB 分片密封 + `FrameBufferPool` 池化接收缓冲，自动向旧端回退整帧格式）、五大文件外科式拆分与 push 前三路独立审计（[发布记录](../reports/2026-12-10-v0.20.2-release.md)、[T12 报告](../reports/2026-12-10-chunked-aead.md)、[ADR-0006](../adr/0006-chunked-aead-and-buffer-pool.md)）。
- **v0.20.3**：修复 Promise 懒拉取 Offer 声明字节与实际传送不符导致的大条目（>256 KiB）粘贴必失败，双端大文本 E2E 双向验证（[发布记录](../reports/2026-12-11-v0.20.3-release.md)、[修复报告](../reports/2026-12-11-clipboard-promise-overflow.md)）；同日完成远程卡顿归因（QUIC 视频面 / ProRes 编码预算 / mini 资源）并落地 TCP + hybrid 运行基线（[归因报告](../reports/2026-12-11-quic-video-lag-triage.md)）。
- **v0.20.4**：全屏胶囊 HUD 触发带收窄为与定宽胶囊同宽的居中区域，顶边左右两侧不再误弹胶囊、不拦截远端菜单栏点击；悬停安全区同步收窄（[发布记录](../reports/2026-12-14-v0.20.4-release.md)）。
- **CI QUIC 回环超时修复（2026-12-10/11，三层递进）**：① `QUICListener` 连接处理器改为 `await engine.adopt(...)` 并在关闭时清理未交付引擎（`d2b5b5d`）；② `adopt` 处理器改等一次性 `AdoptGate` 避免取消滞后（`9b56228`）；③ 根因收口：`NetworkListener` 默认 `newConnectionLimit=1` 放宽至 16（`baca979`）。`ci.yml` 对 runner 高负载偶发超时的用例加 `--skip` 隔离（2026-12-11 用户拍板）：先按「实际失败过的 5 个」逐个隔离，第 8 轮 CI 抖到清单外（testWrongKeyHandshakeRejectedOverQUIC，纯文档提交亦复现），证明逐个点名是打地鼠，改为**按家族隔离**——QUICTransportTests 中全部经 prepareListener/makeAuthenticatedQUICPair 建立真实回环会话的 8 个用例 + helper 真 socket 帧化 1 个。本地 `./scripts/test.sh` 保持全量 344/1/0；确定性 QUIC 逻辑用例（路由/密钥派生/auth gate/归并队列/连接状态机/finish box/合成端点超时）仍在 CI 执行。恢复条件：runner 平稳后移除 skip，或迁 `macos-26-large`/nightly 工作流承载全量。

## 4. 历史记录与已完结计划归档

- [历史工程事项与排查归档（2026-10 至 2026-12-06）](archive/history-2026-10-12.md)：原第 1、3、4、5、6 节全文（P0/P1 核心事项、B1–B20 排查备忘、A-1–A-7 改进、外部评审与有线回退记录）
- [应用化与虚拟屏集成方案](archive/2026-10-22-app-and-vdscreen-integration.md)
- [连接管理器设计](archive/2026-10-22-connection-manager-design.md) · [连接管理器实施计划](archive/2026-10-22-connection-manager.md)
- [夜间长跑计划](archive/2026-10-22-night-run.md) · [输入连续性计划](archive/input-continuity.md) · [M0 验证计划](archive/m0-verification.md)
