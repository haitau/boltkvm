# 未完成事项与已知问题

> 更新日期：2026-12-28（长时运行剪贴板双向同步失效完成排查、修复与 8 小时长跑验证）。本清单聚焦**当前开放项**、**长期外部约束**与 **v0.19.0–v0.30.1 近期演进**；v0.10–v0.18.0 期间已完成的核心工程事项、历史排查备忘（B1–B20）、夜间处理（A-1–A-7）与外部评审记录已归档至 [`archive/history-2026-10-12.md`](archive/history-2026-10-12.md)。

## 1. 当前开放项（截至 2026-12-28）

| 事项 | 当前状态 | 说明与触发条件 |
|---|---|---|
| 长时运行后剪贴板双向同步失效 | ✅ 已闭环（2026-12-27 夜间，0.30.1 / 506 8h 长跑） | 用户实报「一端复制、另一端粘贴不到」。根因：过期 `lastAppliedHash` / `lastSentHash` 闸门静默丢弃重复内容（`24a3eaa`）；重复 Offer 未把懒拉取 provider 重绑到新 `transferID`（`c2638b4`）；轮询在读取到完整载荷前推进 `lastChangeCount` 会吞掉分步写入瞬时态（`2f1e947`，诊断实证）。468 项 / 1 skip / 0 失败；真机 12/12 冒烟通过；8 小时 481 轮 / 5772 项检查全部通过、0 失败、0 断开，见 [剪贴板修复报告](../reports/2026-12-27-clipboard-stale-hash-sync-fix.md)。 |
| GUI 客户端防熄屏（T2） | ✅ 已闭环（2026-12-17 实机验收） | `ClientSessionActivityPolicy` 保留 `.userInitiated` / `.latencyCritical`；实机 4 项由用户确认通过（静置自动熄屏、会话不断、唤醒恢复、被控端持续供帧），见 [长验报告](../reports/2026-12-16-dual-machine-long-run.md) A.2.11 |
| 默认编码洋红块/行切半修复（2026-12-18 审计） | 部分真机验证（2026-12-18 夜）+ 截图目视（2026-12-20） | 三处 P1：TilePatch 改 GPU staging+blit、completion 前强持有 CVPixelBuffer/CVMetalTexture、持久纹理编码丢整帧走 300 ms 限流重锚定；无头全绿。2026-12-18 夜 0.30.1(474) 部署 mini 后：6K auto-hybrid-prores 300 s 动态 pattern（384px 移动方块）60fps、tiles 18036 applied、0 drop、`MTL_DEBUG_LAYER=1` 无 validation error，`stats.win` 60 s encLat p50 8.52/p95 11.83 ms；**屏幕锁定无法目视确认洋红块/行切半，高频终端未做**，见 [夜间报告](../reports/2026-12-18-night-rolling-stats-and-rendering-validation.md) 与 [原报告](../reports/2026-12-18-render-tile-race-fixes.md) 2026-12-20 CLI `--render` 截图目视：auto-hybrid-prores tiles（noise 红块）、Terminal 高速滚动（tiles 331 + ProRes 136）、ProRes、hybrid444/hybridProRes、gpu-raw 共 6 场景无洋红块/行切半；每场景单张截图，非连续目视；见 [报告](../reports/2026-12-20-6k-ab-and-visual.md) §4 |
| gpu-raw 双机冒烟与拥塞重锚定真触发 | 冒烟已过；2026-12-20 SIGSTOP 背压真触发中途重锚并恢复 | A4 双机 tcp 10 分钟过（rawTiles 33947/0 丢、无重锚风暴，[长验报告](../reports/2026-12-16-dual-machine-long-run.md)）；夜间窗以 auto-hybrid-prores 执行（B2）；「拥塞/溢出触发的真机重锚定」因真实桌面动态不足未自然发生，保持开放（低优先——溢出→重锚定已有单测覆盖；触发需高动态窗口或人工干预） 2026-12-20 gpu-raw + noise：rawTiles 99427 sent / 48 dropped，`gpu-raw: send queue congested, tile chunks dropped; re-anchoring on next frame` 出现在客户端断开后（收尾），`proresFallback` 未增；会话中途真触发仍未观察到 **2026-12-20 中途重锚真触发**：SIGSTOP 客户端 2s（gpu-raw + noise，6K）→ qwait p95 1837ms、dropped 106、proresFallback 2→4，随后 rawTiles 恢复、60fps；auto-hybrid 同法出现 queue-pressure fallback + keyframe 重锚（[报告](../reports/2026-12-20-gpuraw-congestion-reanchor.md)）。 |
| gpu-raw GUI `--render` 窗口级渲染验证 | 已做截图目视（2026-12-20） | 测试红线禁止 MTKView/NSWindow，仅离屏纹理逐像素往返 + Metal 编码顺序契约覆盖；需实机 GUI 会话目视确认 `submitRawTiles` 与 ProRes 回退帧同 buffer 排序 CLI `--render` 窗口 6016×3384 截图（gpu-raw + noise 红块，rawTiles 99427 sent）无异常；见 [报告](../reports/2026-12-20-6k-ab-and-visual.md) §4 |
| `auto-hybrid-prores` / 统一帧模型 | ✅ 已推为默认（0.30.1，[ADR-0007](../adr/0007-auto-hybrid-prores-default.md)） | A5 冒烟 + B2 夜间 3h50m 通过：SLO 230/230、p95 14.5ms（较 ProRes 改善约 2×）、tiles 0 丢、滞回防震荡实战有效（[长验报告](../reports/2026-12-16-dual-machine-long-run.md) §2）；Auto 档/CLI 缺省/Prefs 缺省三处同步切换，旧存储配置升级不被改写。剩余：`--render` 窗口级目视、默认参数调优 |
| Unicode committed-text 输入注入 | ✅ 已闭环（2026-12-17 实机） | 用户实机确认一次成字、远端剪贴板不被覆盖（IME 场景随批测覆盖）；同时闭环 2026-10-21 m2 报告遗留缺口 |
| GUI 编码器/配置收敛 | 已落地 | 被控端面板「会话档位」Auto/Quality/Latency 映射 codec+质量并写回偏好；实验性 codec（hevc/gpu-raw/auto-hybrid-prores）保留 `defaults write` 高级入口；2026-12-20 起面板对三档之外的实际 codec 显示「高级模式：codec / quality」+「改回自动档」按钮，不再把它显示成 Auto（[报告](../reports/2026-12-20-advanced-codec-panel.md)） |
| 剪贴板旧端兼容边界 | 文档已同步 | 内存条目仅发向宣告 Promise 能力的对端，旧 zip/flat 清单路径已删除；双端需 v0.19+ 互传（[user-guide](../user-guide.md) 兼容矩阵）；旧固定盐候选**已彻底移除**（2026-12-18 单人部署决策，逃生舱不再存在，见 [ADR-0004](../adr/0004-psk-over-pairing-code.md)） |
| 本轮审计修复边界 | ✅ 已闭环（双机 A 矩阵 + 夜间 B 轮全过） | 2026-12-16 6 个本地提交覆盖剪贴板多根流整批提交、Promise 指纹/重复粘贴、密钥保存失败、`Server.stop()` 先停采集再拆资源、裸块溢出重锚定、FPS 口径、QUIC readyQueue 清理；三轮审核待修清单已全部落地（全量 439/0），结论与取舍见 [2026-12-16 审核报告](../reports/2026-12-16-audit-fixes-review.md) §3/§6；双机长验按 [清单](dual-machine-long-run-checklist.md) 执行 |
| T12 双端实跑收益复测 | 8h 完整窗口已完成（2026-12-20）；新旧混连已实测（2026-12-20） | B1 夜间 RSS 46→96MB 稳态后 3.5h 零增长、会话结束回落（[长验报告](../reports/2026-12-16-dual-machine-long-run.md) §2）；**2026-12-19/20 8h auto-hybrid 60fps 动态长跑**：client RSS 122.5→139.0MB（+13.5%，后 6h 平台）、server 425.8→183.8MB（−57%）、0 重连、SLO 480/480，见 [8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)；新旧混连互操作仍待排 **2026-12-20 新旧混连实测**：v0.20.0 ↔ 当前 main（3c75b09）双向 TCP 6K ProRes：auth ok、解码 53/54 帧 0 失败、渲染 53 帧；大帧下分片 AEAD 双向回退整帧成立（[报告](../reports/2026-12-20-t12-mixed-version-interop.md)）。 |
| QUIC 视频面高码率丢帧归因与调优 | 已复测（2026-12-20）：合成负载未复现 | 6K ProRes 洪峰（0.6–2 Gbps）下 QUIC 丢帧率 17.6% vs TCP 8.6%，19h 长会话 render P50 62.7 ms / 1009 次 SLO 告警；同负载 TCP 仅 ~2% 丢帧（[归因报告](../reports/2026-12-11-quic-video-lag-triage.md) §1） 2026-12-20 真机同负载 A/B（mini M4 Pro ⇄ laptop，6K ProRes 60fps）：fullmotion 0.59 Gbps TCP/QUIC 均 0 丢；noise 2.6 Gbps 300s TCP dropped 1/17984、QUIC 2/17971，均 60fps、SLO 5/5；QUIC send p50 11.0ms vs TCP 5.3ms 但 <16.7ms 帧间隔。历史 17.6% 来自 12-10 真实桌面日志，本轮合成负载不复现，不能宣称已修；见 [报告](../reports/2026-12-20-6k-ab-and-visual.md) §1 |
| hybrid video 子模式编码成本 | 已实测（2026-12-20）：HEVC 6K 满动态 52–84ms + inFlight=1 是瓶颈 | 6K HEVC encLat 32–43 ms（高于 ProRes 的 16.4 ms，疑似 BGRA 输入转换）且 `inFlight=1` 下动态期丢帧率偏高；tiles 路径 ~3 ms 已达标（同上报告 §5） fullmotion 6K：hybrid444 video encLat 52.5ms、15 fps、dropped 2696/3600（inFlight=1）；纯 HEVC（inFlight=4）84ms 仍 43 fps；auto-hybrid-prores 走 ProRes fallback 15.9ms/53.5fps；hybrid444 tiles 模式 0.11ms/60fps。吞吐杠杆是 inFlight 预算（调大属延迟/吞吐取舍，未改）；见 [报告](../reports/2026-12-20-6k-ab-and-visual.md) §3 |
| `sendByteCap` 6K 适配评估 | 已实测（2026-12-20）：8 vs 16 MiB 无显著差异，未改默认 | 8 MiB 上限对均帧 ~5 MB 的 6K ProRes 仅容 1–2 帧在途，拥塞丢帧触发过早（同上报告 §2） 新增 `BOLTKVM_SEND_BYTE_CAP_MB` 阀门（`2a44054`）做同二进制 A/B：2.6 Gbps QUIC 300s，8 MiB 稳态 dropped 2/300s、16 MiB 0（另有启动/收尾瞬态 10 vs 25），send p50 均 ~11ms；无证据显示 8 MiB 造成显著丢帧，**不改默认常量**；见 [报告](../reports/2026-12-20-6k-ab-and-visual.md) §2 |
| GUI 编码器选项 | 三档已覆盖 / 实验项保留高级入口 | 常用组合走面板档位；gpu-raw/hevc 等仍需 `defaults write io.github.boltkvm server.codec <值>` + 重启 helper；面板显示「高级模式：codec / quality」并可一键「改回自动档」，不再把高级 codec 显示成 Auto（2026-12-20）；剪贴板发送失败/粘贴超时/数据异常等经 `ClipboardSync.onFailure` 接到客户端状态行，不再只写日志（[报告](../reports/2026-12-20-clipboard-failure-ui.md)） |
| 实验 C（6K 原生 Hybrid444 vs ProRes 422） | 部分完成；2026-12-20 补 hybrid444 video 实测 | 2026-12-11 用户实机切 hybrid：打字 tiles P50 ~3 ms、码率降 ~20 倍，主观"好不少"；动态 video 路径见上项。三场景系统对比仍待窗口（[门禁报告](../reports/2026-12-08-perf-slimming-gate.md) §3–§4） 2026-12-20：hybrid444 tiles 60fps/0.11ms；hybrid444 video 52.5ms/15fps（inFlight=1）；ProRes 13.7ms/60fps；auto-hybrid-prores fallback 15.9ms/53.5fps（[报告](../reports/2026-12-20-6k-ab-and-visual.md) §3） |
| 夜间长跑窗口 | ✅ 2026-12-20 8h 完成（0.30.1 / 474） | 2026-12-19 19:57→12-20 03:57 6K `auto-hybrid-prores`/tcp 60fps 动态 pattern 8h：0 重连、SLO 480/480、client RSS +13.5%、server −57%，见 [8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)；历史 0.20.1 的 65s 6K 压测 410.9MB / 0 Swap 仍在 2026-12-20 同条件 120s A/B（基线 `ce0749f` vs 当前 `3c75b09`，auto-hybrid-prores/TCP/noise 60fps/屏幕亮）：render p50 17.5→17.6 ms、p95 17.9→18.0 ms、SLO 2/2 两边，无回归；绝对值随状态波动（此前同版本 35s 31.6/32.4、8h 36.7），不能拿 36.7 与 14.5 直接比（[报告](../reports/2026-12-20-same-condition-baseline-ab.md)）。 |
| GitHub 托管 CI 与回环用例分工 | ✅ 已落地（2026-12-25） | GitHub-hosted `macos-26` 的 `ci.yml` 只跑确定性 XCTest、selftest/cryptotest 与打包；**11 个真实回环 QUIC / real-socket helper 用例**（名单集中在 `scripts/loopback-tests.sh`）由 `./scripts/test-ci.sh` 排除，不再由定时 GitHub workflow 复跑。这 11 项改走本地 `./scripts/test-loopback.sh` 或自托管手动 workflow `loopback-selfhosted.yml`（当前仓库未注册自托管 runner，需先接入并带 `boltkvm-loopback` label）。`ci.yml` 已加 `permissions: contents: read`、job/step 超时、`NSUnbufferedIO=YES`、失败也上传 `ci-test.log`，并升级 `actions/checkout@v7` / `actions/upload-artifact@v7` 消除 Node 20 警告。历史失败证据与验证见 [报告](../reports/2026-12-25-ci-hosted-vs-loopback.md)。恢复条件：先修/确认 macOS 26.7.3 Network.framework listener 交付问题，并在自托管或稳定 runner 连续全绿后再评估；不要直接删 `--skip`。 |
| nightly 回环门禁稳定化 | GitHub 托管 nightly 已停（2026-12-25）；根因仍开放 | 2026-12-21～24 连续失败：`50702013914`/`50942241604`/`51199985474`/`51685475463` 分别有 3/2/2/4 个用例失败；`51685475463` 中 handshake 60.6s 等服务端 `waitConnection` 60s 超时，3 个 30s `ECONNRESET` 与 `idleTimeout(30_000)` 对齐，失败块无 `auth:` 日志；`50422757939`（CI）唯一失败是 stale-cleanup 的 8s 交付超时。等待预算 ×4 无效，本地同提交 scale=4 定向 4 项 3.145s 全过；临时把 `inboundStreams` 订阅延迟 50ms/1s 也不复现。结论：不是 nonce/错密钥逻辑回归，具体卡在 accept handler / inboundStreams / listener 状态 / waitConnection 哪一步仍待阶段日志；见 [报告](../reports/2026-12-25-ci-hosted-vs-loopback.md)。 |
| QUIC 临时身份进程内化 | ✅ 已完成（2026-12-20） | 去掉 fork `openssl` + 临时文件 + `SecPKCS12Import`：进程内 RSA-2048（非永久密钥）+ 自签 X.509 + `SecIdentityCreate`，不写盘、不碰钥匙串；新增回归测试（生成前后钥匙串 `boltkvm-quic` 证书数不变）。见 [报告](../reports/2026-12-20-quic-identity-and-nightly-budget.md) §1。 |
| Transport.swift / Renderer.swift 模块拆分 | ✅ 已完成（2026-12-20） | 纯搬移：`Transport.swift` 1468→295 行，拆出 `QUICEngine.swift`(993) + `QUICListener.swift`(188)；`Renderer.swift` 1451→1044 行，拆出 `RendererUploaders.swift`(313) + `RenderSession.swift`(105)；唯一可见性调整 `QUICTransport.init(engine:)` internal；`swift build`/`swift build -c release` 通过，全量 462 项 / 1 skip / 0 失败（[报告](../reports/2026-12-20-transport-renderer-split.md)） |
| VideoPipelineStatsSnapshot 全策略字段并集 | ✅ 已完成（2026-12-20） | 改为每策略枚举（.none / .hybrid / .gpuRaw / .autoHybrid），formatStats 各自解构，stats 行逐字节不变；同帧 capture→recv/decode/present 延迟经 ptsMicros 已存在（核实，未改代码）；仍缺服务端逐帧分段与客户端按帧号 join（[报告](../reports/2026-12-20-stats-snapshot-per-strategy.md)） |
| 同帧跨进程逐帧 trace（采集→编码→入队→发送→收包→解码→上屏） | ✅ 已完成（2026-12-20） | `BOLTKVM_FRAME_TRACE=<path>` 默认关闭；服务端 encoded/sent/tile_sent/dropped + 客户端 recv/decoded/present 逐帧 JSONL，`scripts/frame-trace-join.py` 按 pts join；真机 prores 894 帧、auto-hybrid 1192 帧；tile 编码耗时未打点（[报告](../reports/2026-12-20-frame-trace-join.md)） |
| R-2 HEVC 低延迟完整管线 | 已实现（hybrid444 低延迟管线，2026-12-20 代码复核；纯 HEVC 仍按实测取舍不启用） | 客户端丢帧→IDR 恢复已落地（P50 30 ms，[测量报告](../reports/2026-12-04-r1-r2-r6-measurements.md)）；`EnableLowLatencyRateControl` + 1 帧在途管线待搭 2026-12-20 代码复核：`hybrid444` 已设 `kVTVideoEncoderSpecification_EnableLowLatencyRateControl`（`Server.swift`）且 `inFlightBudget=1`（T9 落地）；纯 HEVC 保持 `inFlight=4` 且不启用 LL rate control（M1 实测 57 vs 51 fps 的取舍）。hybrid444 6K 实测见 [6k-ab 报告](../reports/2026-12-20-6k-ab-and-visual.md) §3。 |
| 物理拔雷雳线实时落有线口整链验证 | 待人工窗口 | `--bind auto` 有线回退已落地并验证传输/认证 E2E；物理拔线实测待一次性人工拔插窗口（[有线回退报告](../reports/2026-12-06-wired-lan-fallback.md)） |
| R-5 基础款芯片（M1/M2/M3）ProRes 探针实测 | blocked（无硬件） | 探针失败回退路径已代码审查覆盖，待获得无 ProRes 引擎的基础款机器补测 |

### 1.1 下一批待实现（2026-12-18 评审确认，按优先级）

> 来源：[2026-12-18 VideoEncodingPipeline 抽取评审](../reports/2026-12-18-pipeline-extraction-review.md) §4。现状与明细见 §1 同名行；此处记录优先级与完成口径，不重复描述。

| 优先级 | 事项 | 完成口径 |
|---|---|---|
| P1 | 6K QUIC 视频面丢帧（§1「QUIC 视频面高码率丢帧归因与调优」） | **2026-12-20 复测：合成 0.59/2.6 Gbps 60fps 下 QUIC 0–2 丢/300s、SLO 5/5，历史 17.6% 未复现**（[报告](../reports/2026-12-20-6k-ab-and-visual.md) §1）；真实桌面复现仍需带 `stats.win` 的新日志 |
| P1 | `sendByteCap` 8 MiB 对 6K 偏小（§1「`sendByteCap` 6K 适配评估」） | **2026-12-20 实测：8 vs 16 MiB 稳态无显著差异（dropped 2 vs 0 /300s，send p50 ~11ms），未改默认常量**（[报告](../reports/2026-12-20-6k-ab-and-visual.md) §2） |
| P2 | GUI `--render` 窗口级目视（§1「gpu-raw GUI `--render` 窗口级渲染验证」） | **2026-12-20 已用 CLI `--render` 窗口 6016×3384 截图目视 6 场景**（auto-hybrid tiles、终端滚动、ProRes、hybrid444/hybridProRes video、gpu-raw）无异常（[报告](../reports/2026-12-20-6k-ab-and-visual.md) §4）；每场景单张截图 |
| P2 | 8 小时完整窗口（§1「T12 双端实跑收益复测」「夜间长跑窗口」） | ✅ 2026-12-20 完成：28800.79s、0 非预期断连、client RSS +13.5%、SLO 480/480（100%），[报告](../reports/2026-12-20-auto-hybrid-8h-soak.md) + 原始日志。注：60fps 动态 + 屏幕亮的 render p95 36.7ms 高于 14.5ms 静置基线（不同负载），未宣称同条件不劣；另见 §3 2026-12-20 |

当前仍缺真机覆盖：hybrid444 / hybridProRes 的 `forceVideoMode` 路径与 gpu-raw（2026-12-18 夜 300s 与 12-19 8h 只覆盖了默认 auto-hybrid-prores + TCP 60fps pattern；贴片溢出→重锚定由无头全链用例覆盖）。

## 2. 暂不实现或受限于外部条件的事项

| 事项 | 当前状态 | 原因与触发条件 |
|---|---|---|
| R3 远端锁屏自动输入登录密码 | 暂不实现 | `loginwindow` 处于 Secure Input 保护下，普通用户态进程的 `CGEventPost` 会被系统丢弃；自动解锁需引入 root 特权 helper 与私有认证接口，超出当前无公证单应用边界。当前锁屏解锁统一走系统 VNC |
| 多显示器同时采集与传输 | 不支持 | 被控端仅创建并采集单块虚拟屏；多屏需扩展多路 `SCStream` 与选屏 UI，当前无使用需求 |
| 睡眠/唤醒、物理拔插雷雳线、网络切换恢复 | 待人工实测 | 需人工在物理设备前执行合盖与拔插操作 |
| Glass-to-glass 高速相机延迟基准 | 待外部设备实测 | 需使用外部高速相机同时拍摄本地与远端显示器测量含面板响应的物理延迟 |
| macOS 大版本升级后 TCC 回归 | 按需执行 | 待系统升级时使用 `boltkvm doctor` 验证 |
| 蓝牙耳机物理断电/重连后音频恢复 | 修复后已用默认输出来回切换验证 | 需按原始步骤实际关闭耳机再连接复核；等价触发见 [B18 报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |

## 3. 近期演进汇总（v0.19.0–v0.30.0）

- **0.19.0（T1–T11）**：传输安全与零拷贝热路径、认证缓存与固定盐默认拒绝、全屏 HUD、门控虚拟屏热切、UDS 控制面、硬件光标同步、脏矩形混合编码（`--codec hybrid`）、QUIC 四流与 Bonjour 发现（`--transport quic/auto`，默认仍 TCP）、Promise 懒拉取剪贴板与流式文件传输（[M3 Spike 报告](../reports/2026-12-07-m3-spikes.md)）。
- **v0.20.0**：TCP `writev` 零拷贝、硬件 AES-256-GCM 协商（4 MiB 帧 8.66×）、QUIC TLS 1.3 单层去重、主控端三面板迁 SwiftUI（[发布记录](../reports/2026-12-10-v0.20.0-release.md)、[门禁报告](../reports/2026-12-08-perf-slimming-gate.md)、[ADR-0005](../adr/0005-quic-four-stream-transport.md)）。
- **v0.20.1**：修复 6K ProRes 会话客户端 autorelease 滞留导致的内存暴涨（15.9 GB → 410.9 MB，0 Swap）、每主机传输选择（TCP / QUIC / auto）与状态栏/HUD 传输层指示、QUIC 建连超时覆盖四流建流（[发布记录](../reports/2026-12-10-v0.20.1-release.md)）。
- **v0.20.2**：T12 分片 AEAD（256 KiB 分片密封 + `FrameBufferPool` 池化接收缓冲，自动向旧端回退整帧格式）、五大文件外科式拆分与 push 前三路独立审计（[发布记录](../reports/2026-12-10-v0.20.2-release.md)、[T12 报告](../reports/2026-12-10-chunked-aead.md)、[ADR-0006](../adr/0006-chunked-aead-and-buffer-pool.md)）。
- **v0.20.3**：修复 Promise 懒拉取 Offer 声明字节与实际传送不符导致的大条目（>256 KiB）粘贴必失败，双端大文本 E2E 双向验证（[发布记录](../reports/2026-12-11-v0.20.3-release.md)、[修复报告](../reports/2026-12-11-clipboard-promise-overflow.md)）；同日完成远程卡顿归因（QUIC 视频面 / ProRes 编码预算 / mini 资源）并落地 TCP + hybrid 运行基线（[归因报告](../reports/2026-12-11-quic-video-lag-triage.md)）。
- **v0.20.4**：全屏胶囊 HUD 触发带收窄为与定宽胶囊同宽的居中区域，顶边左右两侧不再误弹胶囊、不拦截远端菜单栏点击；悬停安全区同步收窄（[发布记录](../reports/2026-12-14-v0.20.4-release.md)）。
- **CI QUIC 回环超时修复（2026-12-10/11，三层递进）**：① `QUICListener` 连接处理器改为 `await engine.adopt(...)` 并在关闭时清理未交付引擎（`d2b5b5d`）；② `adopt` 处理器改等一次性 `AdoptGate` 避免取消滞后（`9b56228`）；③ 根因收口：`NetworkListener` 默认 `newConnectionLimit=1` 放宽至 16（`baca979`）。`ci.yml` 对 runner 高负载偶发超时的用例加 `--skip` 隔离（2026-12-11 用户拍板）：先按「实际失败过的 5 个」逐个隔离，第 8 轮 CI 抖到清单外（testWrongKeyHandshakeRejectedOverQUIC，纯文档提交亦复现），证明逐个点名是打地鼠，改为**按家族隔离**——QUICTransportTests 中全部经 prepareListener/makeAuthenticatedQUICPair 建立真实回环会话的 8 个用例 + helper 真 socket 帧化 1 个。本地 `./scripts/test.sh` 保持全量执行（当时基线 450 项 / 1 skip，2026-12-20 当前 464 项 / 1 skip）；确定性 QUIC 逻辑用例（路由/密钥派生/auth gate/归并队列/连接状态机/finish box/合成端点超时）仍在 CI 执行。恢复条件：runner 平稳后移除 skip，或迁自托管/`macos-26-large` 后承载全量；2026-12-25 起 GitHub 托管 CI 只跑确定性套件，11 项回环用例改本地/自托管门禁。

- **v0.30.0**：三轮审核修复闭环（P1×2+P2×8）+ 双机长验 A 矩阵与夜间三棒全过（[长验报告](../reports/2026-12-16-dual-machine-long-run.md)）；auth 逃生舱移除（持盐部署对 pre-0.17 MAC 无条件拒绝，[ADR-0004](../adr/0004-psk-over-pairing-code.md)）；渲染客户端 `--transport quic` 修复；hybrid 贴片队列上限；auto-hybrid 滞回/分桶统计；冗余清理（[发布记录](../reports/2026-12-18-v0.30.0-release.md)）。
- **v0.30.1**：auto-hybrid-prores 推为默认编码（Auto 档 / CLI 缺省 / Prefs 缺省三处切换，[ADR-0007](../adr/0007-auto-hybrid-prores-default.md)；[发布记录](../reports/2026-12-18-v0.30.1-release.md)）。
- **CI 时敏用例修复（2026-12-18）**：v0.30.1 后 CI 三连败（SessionPump 窗计数 3/3、QUIC stale-cleanup 交付 2/3、HelperIPC 重连事件 1/3）均为测试侧墙钟/时序假设，非产品回归；改为注入窗口时钟、放宽等待预算、等待 helper 侧接受连接，不新增 `--skip`，详见 [报告](../reports/2026-12-18-ci-flake-fixes.md)。
- **服务端滚动窗口统计（2026-12-18 夜，`220f268`）**：2 s 定时 `reportLine`，新增 `stats.win win=2s/60s`（encLat p50/p95/p99、queue、inFlight、qwait/send、dropped）与 `BOLTKVM_STATS_JSONL` 两行/报告；旧累计 `stats captured=` 保留。client 侧 60 s decode/render.win 仍在，跨进程逐帧串联未做。真机 120 s 静态 + 300 s 动态 pattern 已验（60fps、SLO 5/5、无 validation error），详见 [夜间报告](../reports/2026-12-18-night-rolling-stats-and-rendering-validation.md)。QUIC / sendByteCap / hybrid encLat A/B 仍待。

## 4. 历史记录与已完结计划归档

- [历史工程事项与排查归档（2026-10 至 2026-12-06）](archive/history-2026-10-12.md)：原第 1、3、4、5、6 节全文（P0/P1 核心事项、B1–B20 排查备忘、A-1–A-7 改进、外部评审与有线回退记录）
- [应用化与虚拟屏集成方案](archive/2026-10-22-app-and-vdscreen-integration.md)
- [连接管理器设计](archive/2026-10-22-connection-manager-design.md) · [连接管理器实施计划](archive/2026-10-22-connection-manager.md)
- [夜间长跑计划](archive/2026-10-22-night-run.md) · [输入连续性计划](archive/input-continuity.md) · [M0 验证计划](archive/m0-verification.md)
