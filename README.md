<div align="center">
  <img src="docs/assets/app-icon.png" alt="BoltKVM" width="96" height="96" />
  <h1>BoltKVM</h1>
  <p><strong>两台 macOS 之间的超低延迟、像素等价直连 KVM 工具</strong></p>
  <p>
    <a href="https://github.com/haitau/boltkvm/releases"><strong>v0.30.1</strong></a> ·
    macOS 15+ (Apple Silicon) ·
    Swift 6 ·
    <a href="LICENSE">MIT License</a>
  </p>
  <p><strong>简体中文</strong> · <a href="README_EN.md">English</a></p>
</div>

**BoltKVM** 让你通过一根雷雳线（Thunderbolt Bridge）或同网段有线以太网，在主控 Mac 的窗口或全屏中以接近本地直连的清晰度与低延迟操作另一台无头 Mac。单应用内置**被控端**与**主控端**双角色，无需云端中继、外部账号或硬件欺骗器，两端凭连接密码即可建立端到端加密会话。

## 核心特性

- **像素等价 6K HiDPI**：内建 `CGVirtualDisplay` 虚拟屏（默认 `3008×1692 @2x` → `6016×3384` 原画），Metal 1:1 渲染，文字锐利无重采样发糊。
- **超低延迟管线**：Apple Silicon VideoToolbox 硬件编解码（默认 `auto-hybrid-prores`：GPU 64×64 LZ4 脏块直传 + ProRes 422 整帧回退，可选 ProRes 422 / HEVC / Hybrid 4:4:4 / `gpu-raw`）；2026-10-23 基线解码链路 P95 25–27 ms、GUI 采集→上屏 P95 33.2 ms；auto-hybrid 夜间 3h50m 静置长验 p95 14.5 ms，8h 60fps 动态长跑 p95 36.7 ms（SLO 480/480）。
- **高性能安全传输**：默认裸 TCP（`writev` 零拷贝 + X25519 前向保密 + 硬件 AES-256-GCM + T12 256 KiB 分片 AEAD 与池化缓冲），可选 macOS 26+ **QUIC 四流隔离**（TLS 1.3 单层加密 + Bonjour 零配置发现）。
- **零侵入音频与智能剪贴板**：默认零音频字节；开启音频后静音被控端本地输出、换耳机或关窗自动暂停对端媒体；支持可选的麦克风回传（Pro → 被控端 BlackHole，供腾讯会议等会议软件使用）；剪贴板支持文本/富文本/图片/文件夹 Promise 懒拉取同步（复制零流量，粘贴时按需流式拉取）。
- **原生体验与工程韧性**：单向控制拓扑、断线自动重连、硬件光标同步、远程系统快捷键（⌃⌥←/→ 切空间、⌃⌥↑/↓ 调度中心/应用窗口、⇧⌘Space 聚焦搜索）及断开自动锁屏。

## 实测结果

> 证据边界：各指标以**最近一次**对应测量窗口为准（行内标注日期），原始数据与
> 测量条件见所链报告；2026-10-23 为 v0.13 时代单窗口（45–60 s × 三轮，
> 低动态桌面）基线，其后 0.19/v0.20 系列性能改造的实测见 12 月各报告。

| 指标 | 目标 | 实测 | 测量窗口 |
|---|---|---|---|
| 像素等价 | SSIM > 0.98 | SSIM 0.984（文字区 0.990） | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)） |
| 解码吞吐 / 帧率 | 60 fps | 6K ProRes 实机会话 **59.4 fps**（render.win，TCP）；GUI 到帧泵送渲染 60.0 fps | 2026-12-10（[v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md)）/ 2026-10-23 |
| 解码链路延迟 | P95 < 33 ms | P95 **25.4–27.0 ms** | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)；后续版本无专项复测） |
| GUI 采集→上屏延迟 | P95 < 50 ms | P50 **31.0 ms**、P95 **33.2 ms** | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)；后续版本无专项复测） |
| 内存占用 | 有界、无病理增长 | 65s 6K ProRes 会话客户端物理内存 **410.9 MB、0 Swap**（修复前 15.9 GB）、活堆 24.8 MB | 2026-12-10（[v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md)） |
| 加解密吞吐 | — | 4 MiB 帧硬件 AES-256-GCM 整帧 seal **0.53 ms** / open 0.58 ms（分片 0.59 / 0.68）；相对 ChachaPoly 基线 8.66× | 2026-12-10（[T12 报告](docs/reports/2026-12-10-chunked-aead.md)）/ 2026-12-08（[性能门禁](docs/reports/2026-12-08-perf-slimming-gate.md)） |
| 传输（1GbE 饱和下控制面） | — | P95 **QUIC 11.7 ms** vs TCP 46.2 ms（干净稳态两栈一致） | 2026-12-08（[性能门禁](docs/reports/2026-12-08-perf-slimming-gate.md) 实验 B） |
| 稳定性 | 8 小时不断连 | **8h 长跑（2026-12-20，6K `auto-hybrid-prores` / TCP / 60fps 动态）：28800.79s、0 重连、SLO 480/480（100%）、client RSS +13.5%、server −57%、运行期 0 丢帧**；v0.30.0 `auto-hybrid-prores` 夜间 3h50m 静置长验 p95 14.5 ms / SLO 230/230；更早 8h00m01s 基线 0 断连 / 0 解码失败 | 2026-12-20（[8h 长跑报告](docs/reports/2026-12-20-auto-hybrid-8h-soak.md)）/ 2026-12-16（[长验报告](docs/reports/2026-12-16-dual-machine-long-run.md)）/ 2026-10-23 |
| 音频 | 默认零字节 | 默认不传；`--audio` 开启后 48 kHz 双声道，16-bit 1.54 Mbps 或 24-bit 2.30 Mbps（已实测，路由切换/关窗暂停见 0.14+ 修复链） | 2026-10-23 起持续验证（[音频路由报告](docs/reports/2026-10-26-audio-route-and-fullscreen-chrome.md)） |
| 输入连续性 | 8 小时不丢事件 | 8h 466 次转发、tap 失效 0（CLI）；GUI 客户端 8h 长跑用户确认（2026-10-28） | 2026-10-23/28 |

解码链路与 GUI 呈现链路分开统计：解码链路 P95 在 27 ms 以内；GUI 渲染采用到帧即时触发 `MTKView.draw()` 的泵送模式，消除了等待显示刷新周期的排队开销（`CAMetalLayer.displaySyncEnabled` 默认开启以保持 60 fps 呈现）。服务端每 2 秒的 `stats.win` 滚动窗口（encLat p50/p95/p99、queue、inFlight、qwait/send）与 `BOLTKVM_STATS_JSONL` 见 [CLI 与运维](docs/cli-and-ops.md#服务端滚动窗口统计2026-12-18-起)。0.19–0.20.3 的性能改造与排障实测（writev 零拷贝、硬件 AES-GCM、内存病理修复、分片 AEAD、剪贴板大条目修复与 QUIC/Hybrid 归因）见 [性能门禁报告](docs/reports/2026-12-08-perf-slimming-gate.md) 与各发布记录。

## 架构

![BoltKVM 系统架构](docs/assets/architecture-zh.png)

- **传输与安全**：默认裸 TCP + 20 字节大端帧头（启用 `TCP_NODELAY`，写路径 `writev` 零拷贝直发）。挑战-应答认证通过后，双方通过 X25519 交换临时公钥，结合预共享密钥经 HKDF-SHA256 派生会话密钥，具备前向保密能力。TCP 会话加密算法在 X25519 升级时协商：双端支持则用硬件加速 AES-256-GCM（4 MiB 帧实测比 ChaCha20-Poly1305 快 8.66×），任一端不支持自动回退 ChaCha20-Poly1305；帧头作为 AAD。双端支持分片 AEAD 时（同一能力协商），≥256 KiB 的大帧按 256 KiB 分片独立密封（逐片计数器 nonce 与 tag，帧头+分片序号作 AAD），配合主控端池化接收缓冲（`FrameBufferPool`），消除内存压力下整帧解密新分配触发的页错误风暴；任一端不支持则保持整帧密封格式。
- **可选 QUIC 四流传输（macOS 26+）**：通过 `--transport auto|quic` 或主控端主机编辑器按主机选择（默认仍为 TCP）。将控制、音频、视频、大载荷（剪贴板/文件）隔离到四条独立 QUIC 双向流，消除大文件传输对输入/心跳的队头阻塞；链路强制 TLS 1.3 单层加密（移除应用层重复 AEAD，保留 PSK 认证门卫）。GUI 启动的被控端默认开启 `--transport auto --advertise`，自动共存监听 TCP 与 QUIC 并广播 Bonjour。注：6K ProRes 满动态（0.6–2 Gbps）下 QUIC 视频面丢帧率目前高于 TCP，重动态场景建议将主机传输固定为 `TCP` 或搭配 `--codec hybrid`（详见[已知限制](docs/known-limitations.md)）。
- **视频编码**：默认 auto-hybrid-prores（0.30.1 起，[ADR-0007](docs/adr/0007-auto-hybrid-prores-default.md)）：GPU 精确差分检出 64×64 脏块，经 LZ4 压缩走 `tileFrame`，脏区占比/压缩字节/编码耗时/队列压力任一超预算即动态回退 ProRes 422 整帧（软预算 ≤20% / 1 MiB / 8 ms 带两帧滞回，可用 `BOLTKVM_AUTO_TILE_MAX_PCT` / `BOLTKVM_AUTO_TILE_MAX_BYTES` / `BOLTKVM_AUTO_LZ4_MAX_MS` 调整），并带统一帧账本（frameID/baselineID/kind/capturePTS/admission）；双机夜间长验通过（[长验报告](docs/reports/2026-12-16-dual-machine-long-run.md)：p95 14.5 ms、SLO 全命中）。`--codec prores` 保留像素完美整帧路径（[ADR-0003](docs/adr/0003-prores-422-primary.md)），`--codec hevc` 切换 HEVC，`--codec hybrid` 启用脏矩形混合编码（全屏 HEVC + 局部高频补丁），`--codec hybrid-prores` 为同一脏矩形通路改以 ProRes 422 作整帧回退，`--codec gpu-raw` 启用 GPU 裸块直传（实测 M5 Pro 4K diff+打包 1.1–1.6 ms，见 [gpu-raw 报告](docs/reports/2026-12-15-gpu-raw-tile.md)；裸块无压缩，仅适合打字/小更新等低动态场景）。防漏块/重锚定语义：锚定或回退的 ProRes 整帧只有在异步 `onEncoded` 确认**真正入队** `sendQueue` 后才推进基线（`seedBaseline(本帧)`/置基线有效；`.overflow`/`.ringBusy` 回退同此门禁），被拥塞丢弃或编码失败则不推进、下一帧重试整帧；一帧脏块的**全部分片**成功入队后才 `commitBaseline()`，任一分片被拥塞丢弃时置基线无效，下一帧以 ProRes 整帧重锚定（不再保留旧基线累积重发）。客户端贴片/裸块队列按帧数/字节双上限（32 帧 / 32 MiB）丢弃最旧批次，并经 300 ms 限流的 `requestKeyframe` 触发服务端整帧重锚定。服务端启动时会先用「必须硬件」参数探测编码器：确认拿到硬编才继续；ProRes 硬编引擎只在 M1 Pro/Max/Ultra 及之后的 Pro 级芯片上存在，基础款 M1/M2/M3 会得到明确的日志与客户端提示（回退软编，高分辨率丢帧），不再静默降级。客户端同样探测 ProRes 硬解并记录。客户端解码队列拥塞丢帧、解码失败或队列溢出的情况下，会向服务端请求重锚定（`requestKeyframe`，300 ms 限流）：HEVC 路径立即强制关键帧，把花屏窗口从「到下一个 IDR（约 1 s）」缩短到单帧；gpu-raw 与贴片路径使基线失效、下一帧以 ProRes 整帧重锚定；ProRes 帧间独立，不做此请求。

- **会话档位与文本注入**：被控端面板提供 Auto / Quality / Latency 三档会话配置（分别映射 `auto-hybrid-prores`+原生像素、`hybrid-prores`+原生像素、`hybrid`+限宽流），不再依赖 `defaults write` 设置常用组合；服务端通过 `VideoEncodingPipeline` 策略对象隔离四类编码管线（`PureVideo` / `SCDirtyRectHybrid` / `GpuRaw` / `AutoHybridProRes`）。主控菜单栏「粘贴为 Unicode 文本」把已提交文本经 `CGEventKeyboardSetUnicodeString` 注入远端，不覆盖远端剪贴板、不触发中文输入法 composition。`boltkvm doctor` 输出 Metal/codec/档位/权限与自动绑定判断，`boltkvm selftest` 覆盖新增线格式与分块边界。

## 快速开始

### 方式一：下载预编译版本

从 [Releases](https://github.com/haitau/boltkvm/releases) 下载 `BoltKVM-<版本>.zip` 与 `.sha256`（当前最新 **v0.30.1**），解压校验后直接打开 `BoltKVM.app`。

> 预编译包为 ad-hoc 签名，首次打开需在「系统设置 → 隐私与安全性」放行。长期使用建议按[使用指南](docs/user-guide.md)生成本地证书 `BoltKVM Local` 后从源码构建，以跨版本保留 TCC 权限。

### 方式二：从源码一键安装

克隆仓库后在项目根目录运行：

```bash
./scripts/install-app.sh   # release 编译、签名、安装至 /Applications 并启动
```

### 三步建立连接

1. **被控端**：打开 `BoltKVM.app` 选择「作为被控端」，授予**屏幕录制**与**辅助功能**权限；面板底部自动生成 8 位连接密码（可切换 256 位静态密钥）并显示监听地址。
2. **主控端**：打开 `BoltKVM.app` 选择「作为主控端」，从局域网「附近」列表一键添加或手动填写被控端雷雳桥/有线 IP、端口（默认 `7474`）与密码（macOS 15+ 需允许「本地网络」权限）。
3. **开始控制**：双击主机连接；按 `⌃⌘F` 进入 1:1 全屏模式，顶边停留呼出悬浮 HUD。

详细配置（色彩模式、音频路由保护、剪贴板与通用剪贴板防冲突、远程快捷键）见 **[使用指南](docs/user-guide.md)**。

## 环境要求

- **系统与芯片**：macOS 15+（Apple Silicon）；可选 QUIC 四流需 macOS 26+（旧系统自动使用 TCP）。
- **编解码硬件**：默认编码 auto-hybrid-prores（ProRes 422 整帧回退）需带 ProRes 硬编引擎的芯片（M1 Pro / Max / Ultra 及后续 Pro 级芯片）；基础款 M1/M2/M3 请使用 `--codec hevc`。
- **网络链路**：推荐雷雳网桥（Thunderbolt Bridge）直连；同网段有线以太网（含 USB 网卡）为兼容路径（建议 HEVC + 256 位密钥）；不支持 Wi-Fi。
- **源码构建**：Swift 6 / Xcode Command Line Tools（编入 QUIC 需 macOS 26+ SDK）。

## 文档导航

| 文档 | 内容 |
|---|---|
| [使用指南](docs/user-guide.md) | App 双角色、TCC 权限与签名、密码/密钥、Bonjour 发现、色彩模式、快捷键、音频与剪贴板 |
| [命令行与运维](docs/cli-and-ops.md) | `boltkvm` CLI 参数、部署与长跑脚本、重启故障恢复 |
| [已知限制](docs/known-limitations.md) | 带宽与安全边界、硬件限制、锁屏/音频/虚拟屏行为说明 |
| [项目设计文档](docs/design/project-charter.md) | 架构背景、技术边界、核心分层与验收指标 |
| [发布流程](docs/releasing.md) | 版本号管理、CI/Release 工作流与签名说明 |
| [未完成事项](docs/plans/open-items.md) | 演进记录、历史排查备忘与当前开放项 |
| [架构决策（ADR）](docs/adr/README.md) · [验证报告](docs/reports/README.md) | 关键技术决策与历次实测/发布报告全集 |

## 贡献与许可

提交代码前请阅读 [AGENTS.md](AGENTS.md)。本项目基于 [MIT](LICENSE) 许可开源，第三方代码声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
