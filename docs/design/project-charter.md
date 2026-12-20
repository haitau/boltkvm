# BoltKVM 项目设计文档

> 状态：已迭代至 **v0.30.1**（2026-12-18；文档同步至 2026-12-20）。M0 显示层、M1–M3、应用化、有线回退、QUIC 四流、硬件 AES-256-GCM、T12 分片 AEAD、SwiftUI 面板、Promise 懒拉取剪贴板、会话档位（Auto/Quality/Latency）、Unicode committed-text 注入、pre-0.17 固定盐逃生舱移除（v0.30.0）以及默认编码切换为 `auto-hybrid-prores`（v0.30.1 / [ADR-0007](../adr/0007-auto-hybrid-prores-default.md)）均已落地并通过双机长验；**2026-12-20 6K auto-hybrid-prores 8h 连续长跑完成**（[8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)）。M0 物理边界项（真无头拔线复测、睡眠/唤醒、物理高速相机延迟基准）及 6K QUIC / `sendByteCap` / hybrid video 调优仍在 [未完成事项](../plans/open-items.md) 持续跟踪。

## 1. 目标

在两台 macOS 设备之间，以接近本地直连的清晰度与低延迟操作对端完整桌面（被控端可为无显示器的无头 Mac）：

- **默认显示模式**：3008×1692 HiDPI @ 60Hz（背板像素 6016×3384，支持在设置中切换或自定义分辨率）；
- **延迟目标（SLO）**：解码链路（采集→解码）P95 < 33 ms；GUI 呈现（采集→上屏，不含输入反向上行）P95 < 50 ms；
- **音频隔离**：默认不采集、不传输音频，被控端声音由本机输出，不劫持主控端系统输出设备；仅在显式开启时转发音频；
- **单向控制**：控制方向固定为主控端 → 被控端，从拓扑上消除双向互控死循环；
- **直连优先**：优先使用雷雳网桥（Thunderbolt Bridge）点对点直连，不依赖公网、中继或外部账号。

核心体验指标是**像素等价**：被控端桌面在主控端上的文字与边缘清晰度，与本地直接以 HiDPI 驱动显示器一致。

## 2. 非目标

- 不做跨公网远程桌面或云端中继；
- 不做双向互控；
- 不采用物理 KVM 切换器切换显示器输入源（主控端显示器始终由主控端驱动）；
- 不支持 App Store 分发（依赖私有虚拟显示 API 与本地监听端口）。

## 3. 参考测试环境

文中的实测数据均采集自以下参考环境（工具本身适用于任意搭载 Apple Silicon、运行 macOS 15+ 的 Mac）：

| 项目 | 参考配置 |
|---|---|
| 被控端 | Apple M4 Pro Mac mini，无头运行 |
| 主控端 | Apple M5 Pro MacBook Pro，外接 32 英寸 4K（3840×2160）@ 60Hz 显示器 |
| 物理连接 | 雷雳 5 线直连（Thunderbolt Bridge，双向 80 Gbps 标称链路，TCP 实测约 60 Gbps） |
| 默认显示模式 | 逻辑 3008×1692 @ 60Hz，HiDPI 背板 6016×3384 |
| 网络配置 | 独立雷雳网桥子网，不经过局域网路由器或公网 |

## 4. 典型场景

- 被控端长期在线，承担常驻自动化任务与编译开发工作；
- 主控端为移动笔记本，按需接入并操作被控端完整 GUI 桌面；
- 自动化管理面（SSH / launchd）与远程桌面通道相互独立，GUI 通道启停或故障不影响后台任务运行。

## 5. 现有方案评估

### 5.1 macOS 系统自带屏幕共享

- 标准模式基于 VNC/RFB，帧率与画质受限；
- 高性能模式分辨率上限为 4K / 1080p HiDPI，不支持 3008×1692 HiDPI（背板 6016×3384），且强制回传音频；
- 原生支持锁屏解锁与系统级权限弹窗交互；
- **结论**：不作为日常主方案，保留为系统级 VNC 救援与锁屏解锁通道。

### 5.2 Sunshine / Moonlight

- macOS 宿主端成熟度较低，键鼠映射不符合 macOS 习惯；
- 客户端在 HiDPI 缩放模式下存在二次重采样导致文字发糊（`moonlight-qt #1185`）；
- **结论**：排除。

### 5.3 显卡欺骗器（Dummy Plug）与虚拟显示

- 普通 HDMI 欺骗器受限于固定 EDID，往往只能提供 LoDPI 的 3008×1692 或标准 4K；
- 无头场景下，通过 `CGVirtualDisplay` 创建软件虚拟屏可直接暴露 `3008×1692 @ 60Hz HiDPI`（背板 `6016×3384`），无需外接硬件欺骗器；
- ScreenCaptureKit 只能采集已存在的显示器，因此内建虚拟显示是无头被控端的前置基础。

### 5.4 Deskflow / RustDesk / 商业远控

- Deskflow 仅共享键鼠、不传输画面，且基于屏幕边缘切换，不适用于窗口化远控；
- RustDesk 客户端在 Retina 缩放下同样存在重采样模糊问题；
- Parsec、Jump Desktop 等商业工具依赖外部账号或付费订阅，不符合离线自治约束。

## 6. 技术事实与边界

以下结论区分 **【事实】**（已实测或有明确技术依据）与 **【推断】**：

1. **雷雳网桥带宽余量充足。【事实】** 雷雳网桥裸 TCP 双向吞吐实测达 60–64 Gbps（RTT < 1 ms）。即使采用 600–1400 Mbps 的 ProRes 422 码流，网络占比也不足 3%，端到端延迟完全取决于采集、编解码与渲染合成。
2. **ScreenCaptureKit 支持原生背板像素采集。【事实】** 针对 3008×1692 HiDPI 虚拟屏，按 `CGDisplayMode` 的像素宽高（6016×3384）配置 `SCStreamConfiguration`，可直接抓出 6016×3384 原生清晰图像。
3. **像素等价的两种传输路径。【事实】**
   - **α′（4K 缩放 + 全屏切 1× 模式）**：采集端缩放到 3840×2160，客户端全屏时将物理 4K 屏切为 1× 原生模式 1:1 显示；对应服务端「标准」画质档位及 CLI `--switch-mode`。
   - **β（2× 背板原画传输）**：直接采集并编码 6016×3384 像素（ProRes 422），由主控端合成器完成与本地一致的缩放，窗口化与全屏均清晰且无需切换显示器模式；对应服务端默认的「清晰」画质档位。
4. **ProRes 422 编码延迟在 M1 代显著低于 HEVC；后续芯片上的 HEVC 结论边界已改写。【事实】** 早期 M1 实测 4K HEVC 管线延迟约 22 ms、6K 下仅 23 fps；而 ProRes 422 在 4K 下编码延迟约 9 ms，在 6K（6016×3384）下约 12.5 ms 且能稳定满帧 60 fps（见 [ADR-0003](../adr/0003-prores-422-primary.md)）。2026-12-04 在 M5 Pro 上复测 6K HEVC（Main）**58.8 fps / 61.4 Mbps / encLat 20.6 ms**（[ADR-0003 注记](../adr/0003-prores-422-primary.md)）——「6K HEVC 不能 60fps」不适用于该芯片；默认回退仍用 ProRes 422（全 I 帧抗丢帧、encLat 更低），HEVC 低延迟完整管线见 open-items R-2。
5. **点对点直连无需 WebRTC。【事实】** 雷雳网桥无乱序且 RTT < 1 ms，默认采用裸 TCP（`TCP_NODELAY` + `writev`）配 20 字节帧头与发送队列丢帧控制即可实现最低延迟；在 1GbE 饱和或大文件并发场景下，macOS 26+ 可启用可选的 **QUIC 四流隔离**（TLS 1.3 单层加密），无需引入 WebRTC 的抖动缓冲与重型依赖。
6. **无头采集依赖已登录的 Aqua 图形会话。【事实】** ScreenCaptureKit 与 CGEvent 均需在已登录桌面会话中运行。被控端需关闭 FileVault 并开启自动登录（配合可信物理环境），若停留在锁屏界面则通过系统 VNC 救援解锁。
7. **GUI 进程直接创建虚拟屏不稳定，需由子进程持有。【事实】** 同一份 `CGVirtualDisplay` 代码在 CLI 进程中稳定创建 HiDPI 虚拟屏，但在 GUI 应用主进程或开启 Hardened Runtime 时会被拒绝或退化为 LoDPI。因此 `BoltKVM.app` 采用主进程管 UI、子进程 `boltkvm-server` 持有虚拟屏与采集管线的架构，TCC 权限按责任进程自动继承。

## 7. 验收指标与实测对照

> 各行实测以最近一次对应测量窗口为准（行内标注）；2026-10-23 为 v0.13 时代基线，
> 12 月数据来自 0.19–0.20.3 性能改造与排障实测。

| 维度 | 目标指标 | 实测结果 |
|---|---|---|
| 有效分辨率与画质 | 3008×1692 HiDPI，SSIM > 0.98 | 达标：支持 6016×3384 原画与 3840×2160 标准两档，测试图全图 SSIM 0.984（文字区 0.990）（2026-10-23） |
| 帧率 | 60 fps | 达标：6K ProRes 实机会话 **59.4 fps**（2026-12-10，[v0.20.1](../reports/2026-12-10-v0.20.1-release.md)）；v0.30.1 默认 `auto-hybrid-prores` 10 分钟双机冒烟 **59.8 fps**（2026-12-18，[评审报告](../reports/2026-12-18-pipeline-extraction-review.md)）；**2026-12-20 8h auto-hybrid 60fps 动态 60.0 fps、SLO 480/480**（[8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)）；GUI 到帧泵送渲染 60.0 fps（2026-10-23） |
| 解码链路延迟 | 采集→解码 P95 < 33 ms | 达标：实测 P95 25.4–27.0 ms（2026-10-23）；此后无专项复测。注意 3h50m/8h 长验的 14.5/36.7 ms 是 `render.win` **采集→上屏**，不是解码链路；见下一行 |
| GUI 呈现延迟 | 采集→上屏 P95 < 50 ms | 达标：实测 P50 31.0 ms、P95 33.2 ms（开启音频时 P95 46.2 ms，2026-10-23）；v0.30.1 10 分钟冒烟 p95 **31.5 ms** / SLO 10/10（2026-12-18）；v0.30.0 3h50m `auto-hybrid-prores` 静置长验 p95 **14.5 ms**（SLO 230/230，[长验报告](../reports/2026-12-16-dual-machine-long-run.md)）；**2026-12-20 8h `auto-hybrid-prores` 60fps 动态 p95 36.7 ms、SLO 480/480（100%）**（[8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)；负载不同，不与 14.5 ms 静置基线直接比） |
| 音频 | 默认零音频字节；可选转发 | 达标：默认完全不采集；`--audio` 开启后 48 kHz 双声道，协商 signed 16-bit PCM（1.54 Mbps）或 packed 24-bit PCM（2.30 Mbps），旧端回退 16-bit；路由切换与关窗暂停自 0.14+ 修复链后实测正常 |
| 控制方向 | 单向主控端 → 被控端，单输入源 | 达标：服务端同一时刻只服务一个客户端连接 |
| 稳定性 | 连续 8 小时无断连、无内存泄漏 | 达标：**2026-12-20 8h `auto-hybrid-prores` 60fps 动态：28800.79s、0 重连、SLO 480/480、client RSS 122.5→139.0 MB（+13.5%，后 6h 平台）、server RSS −57%、运行期 0 丢帧**（[8h 报告](../reports/2026-12-20-auto-hybrid-8h-soak.md)）；更早 8 小时 0 断连、0 解码失败、466 次输入转发 0 丢失（2026-10-23/28）；v0.30.0 夜间 3h50m 长验 SLO 230/230、RSS 46→96 MB 稳态无增长（[长验报告](../reports/2026-12-16-dual-machine-long-run.md)）；v0.20.1 65s 6K ProRes 410.9 MB / 0 Swap |

## 8. 系统分层与加固机制

### 8.1 核心分层

- **虚拟显示与控制面**：`Sources/CVirtualDisplay`（封装自开源 `vdscreen` 的 MIT 核心代码），由 `boltkvm-server` 子进程创建并持有（分辨率变更仅走空闲期销毁重建，严禁原地 mode-switch）；宿主 App 与子进程之间通过本地 UDS（`HelperIPC`）通信，UDS 连通后作为运行时状态单一事实源（`updateDisplay` / `shutdown` 实时生效，音频/剪贴板显式 `restart-only`）；
- **屏幕与音频采集**：ScreenCaptureKit，按 `displayID` 精确锁定目标屏，持有 `PreventUserIdleDisplaySleep` 防止无头显示器休眠冻屏；音频默认不采集，开启后协商 48 kHz 双声道 16-bit / 24-bit PCM，配合 `AudioOutputMute` 与 MediaRemote 实现本地静音与路由切换保护；
- **视频编解码（`VideoEncodingPipeline` 策略架构）**：VideoToolbox 硬件加速，通过 `PureVideoPipeline` / `SCDirtyRectHybridPipeline` / `GpuRawPipeline` / `AutoHybridProResPipeline` 四类策略对象隔离状态、重锚定与拆解。默认 `auto-hybrid-prores`（v0.30.1 起，[ADR-0007](../adr/0007-auto-hybrid-prores-default.md)：Metal GPU 64×64 精确差分 + LZ4 `tileFrame` + `FrameLedger`，超预算带两帧软滞回动态回退 ProRes 422 整帧），可选 ProRes 422（[ADR-0003](../adr/0003-prores-422-primary.md)，10-bit 4:2:2 硬解）、HEVC、Hybrid 4:4:4（`--codec hybrid` / `--codec hybrid-prores`）与 GPU 裸块直传（`--codec gpu-raw`，低动态场景 opt-in）；启动时显式探测硬编/硬解能力；解码端限制在途帧上限（2 帧）并对贴片/裸块队列施加双上限（32 帧 / 32 MiB）、在途整帧分区护栏（`partitionTiles`）与 300 ms 限流 `requestKeyframe` 重锚定。**色彩模式**分「标准」（8-bit 4:2:0 BT.709 / BGRA 8-bit）与「广色域」（10-bit 4:2:2 Display P3）；
- **传输与加密**：默认裸 TCP（`TCP_NODELAY`、`writev` 零拷贝、`SO_SNDTIMEO` 2s 发送超时 + 4 帧/8 MiB 发送队列上限，`gpu-raw` 为 16 MiB），可选 macOS 26+ **QUIC 四流隔离**（Control / Audio / Video / Bulk，TLS 1.3 单层加密 + Bonjour `_boltkvm._udp` 发现）；`--bind auto` 优先绑定雷雳网桥 `bridge*`，无桥时自动回退同网段有线以太网 `en*`（经 `SIOCGIFMEDIA` 严格排除 Wi-Fi）。认证采用每部署随机盐 + PBKDF2-SHA256（60 万次）或 256 位静态密钥（v0.30.0 起彻底移除 pre-0.17 固定盐逃生舱），经 X25519 临时密钥交换后协商硬件 AES-256-GCM（旧端回退 ChaCha20-Poly1305）及 T12 256 KiB 分片 AEAD（配 `FrameBufferPool` 池化接收缓冲）；
- **画面渲染与 HUD**：Metal（`MTKView`），持久 `baseTexture` + `RawTileBlitUploader`（GPU 裸块）/ `TilePatchBlitUploader`（LZ4 贴片，staging 池 + 逐贴片 blit）+ 4 顶点 Triangle Strip 等比缩放渲染，默认开启 `displaySyncEnabled` 并由解码/贴片回调直接泵送 `view.draw()`；支持硬件光标同步（`CursorSync`）与全屏顶边悬浮胶囊 HUD；
- **输入捕获、远端命令与剪贴板**：App 主控端使用窗口内 `NSEvent` 本地监听（免输入监控 TCC），CLI 使用 `CGEventTap`；被控端通过 `CGEvent` 注入并对齐修饰键掩码，支持 Unicode committed-text 注入（`CGEventKeyboardSetUnicodeString`，不覆盖远端剪贴板、不触发中文输入法组合态），语义命令通道支持调度中心、显示桌面、空间切换（⌃⌥←/→）、App Exposé（⌃⌥↓）、聚焦搜索（⇧⌘Space）与断开自动锁屏（`SACLockScreenImmediate`）。剪贴板支持文本/富文本/图片/文件夹双向同步，大条目走 Promise 懒拉取与流式文件直写（多根整批提交；仅向宣告 Promise 能力的对端发内存条目，旧 zip/flat 路径已移除，双端需 v0.19+ 互传）；
- **连接管理与界面**：v0.20.0 起主控端主机列表、主机编辑与被控端设置三面板迁至 SwiftUI；支持 Bonjour 附近发现同机去重合并，按主机保存地址、端口、分辨率、传输层（`TCP / QUIC / auto`）、色彩模式与键鼠/音频/剪贴板开关；断线自动退避重连（0.5–5 秒），错误密码立即失败。

### 8.2 运行护栏

- **防休眠与自愈**：服务端常驻持有防显示器休眠断言，虚拟屏被系统移除时子进程退出（退出码 3），由宿主 App 在 3 秒后自动重启重建；
- **单实例锁**：基于 `flock` 的进程锁（`app.pid` 与 `server.pid`），防止多实例争抢端口或创建多块虚拟屏拖垮帧率；
- **延迟与丢帧监控**：服务端每 2 秒由 `DispatchSourceTimer` 打点，输出旧累计行 + **`stats.win win=2s/60s` 滚动窗口**（encLat p50/p95/p99、queue、inFlight、qwait/send、dropped；`BOLTKVM_STATS_JSONL` 可落 JSONL，字段见 [cli-and-ops](../cli-and-ops.md)）；累计编码均值 > 12 ms 或短窗丢帧率 > 1% 告警；客户端每 60 秒输出窗口统计（解码 P95 > 33 ms 或 GUI P95 > 50 ms 告警）；
- **带外救援通道**：保留 SSH 与系统屏幕共享（VNC），可用 `scripts/rescue.sh` 随时核验连通性。

## 9. 参考资料

- [vdscreen（MIT，无头 HiDPI 虚拟显示）](https://github.com/lyonDan/vdscreen)
- [DeskPad（MIT，虚拟显示参考实现）](https://github.com/Stengo/DeskPad)
- [moonlight-qt #1185（macOS HiDPI 缩放重采样问题）](https://github.com/moonlight-stream/moonlight-qt/issues/1185)
- [Apple 屏幕共享高性模式说明](https://support.apple.com/zh-sg/guide/mac-help/mchl1883115d/mac)
