# ADR 0005：可选 QUIC 四流传输（macOS 26+，TLS 1.3 单层加密）

- 状态：已接受（TCP 保留为默认与兼容回退，QUIC 作为可选加速与拥塞隔离栈并存）
- 日期：2026-12-10（2026-12-11 补充实机 6K 长会话观测）
- 相关：[M3 Spike 报告](../reports/2026-12-07-m3-spikes.md)、[性能门禁报告](../reports/2026-12-08-perf-slimming-gate.md)、[v0.20.1 发布记录](../reports/2026-12-10-v0.20.1-release.md)、[QUIC 视频面卡顿归因报告](../reports/2026-12-11-quic-video-lag-triage.md)

## 背景

[ADR-0001](0001-thin-self-built-layer.md) 确定了点对点直连无需 WebRTC，最初仅使用单条裸 TCP 连接承载视频、音频、控制（键鼠/心跳/光标）与剪贴板大文件。在以下两类场景中，单 TCP 连接暴露出结构性瓶颈：

1. **1GbE 饱和或大文件并发时的队头阻塞（HOL Blocking）**：视频大帧（6K ProRes 单帧 1.2–5.7 MB）或剪贴板大文件与控制帧共享同一条 TCP 流，链路饱和时控制面 RTT 被串行化拖高，极端情况下还会导致光标小包 `SO_SNDTIMEO` 超时；
2. **雷雳网桥降级为有线局域网（v0.18.0）后**：需要一种在拥塞链路上优先保住控制面与音频、同时不需要引入第三方重型依赖的原生多流传输。

## 决策

在 macOS 26+ 上基于系统原生 `Network.framework`（`NWProtocolQUIC`）引入**可选 QUIC 四流传输**，并与 TCP 形成双栈并存：

1. **四条独立双向流隔离**：将流量按优先级拆分为四条独立 QUIC 双向流——**Control**（认证、心跳、键鼠、语义命令、光标）、**Audio**（PCM 音频）、**Video**（视频帧）、**Bulk**（剪贴板与文件传输），使大载荷与视频背压不再阻塞控制面；
2. **TLS 1.3 单层加密去重（T3）**：QUIC 链路强制使用 TLS 1.3 加密，保留既有 PSK 挑战-应答认证作为访问控制门卫，但移除应用层 `SessionCipher` 对视频/大载荷的重复 AEAD 封包，避免双重加密与客户端解密侧多 MB 整帧分配开销；
3. **共存监听与 Bonjour 发现**：GUI 被控端默认启用 `--transport auto --advertise`，同时监听 TCP 与 QUIC，并在雷雳桥/有线接口广播 `_boltkvm._udp`（严格排除 Wi-Fi）；主控端按主机选择 `TCP / QUIC / auto`（默认 `TCP`），旧系统（macOS 15–25）或旧版本对端自动使用 TCP。

## 实测依据

双端实测（2026-12-09，[性能门禁报告](../reports/2026-12-08-perf-slimming-gate.md) §2 实验 B，Pro M5 Pro ↔ mini M4 Pro，6K 满动态 ProRes 422 ~590 Mbps）：

| 链路与工况 | TCP（writev + AES-GCM） | QUIC（TLS 1.3 单层） | 结论 |
|---|---|---|---|
| 雷雳桥（干净稳态） | 590.4 Mbps @ 59.9 fps | 590.8 Mbps @ 59.9 fps | 两栈吞吐一致 |
| 雷雳桥（5.5 Gbps 洪泛） | Control RTT P95 **0.6 ms** | Control RTT P95 **1.3 ms** | 桥带宽充裕，两栈均不饿死 |
| 有线 1GbE（干净稳态） | 590.1 Mbps @ 59.8 fps | 590.8 Mbps @ 60.0 fps | 两栈吞吐一致 |
| 有线 1GbE（线速饱和） | Control RTT P95 **46.2 ms** | Control RTT P95 **11.7 ms** | **QUIC 控制面隔离优 3.7×**（主动丢弃 997 视频帧保控制） |

## 理由与取舍

- **为何不删 TCP 仅保留 QUIC**：① QUIC 需要 macOS 26+ SDK/运行期，TCP 承担 macOS 15+ 兼容底线；② 实测显示同负载下 QUIC 服务端 CPU 占用约为 TCP 的 2–3×（1GbE 饱和时冲至 41–45% vs TCP ~15%）；③ 干净雷雳桥上 TCP（配合 `writev` + 硬件 AES-GCM + T12 分片 AEAD）依然最轻量；④ **2026-12-11 长会话复测**：在 6K ProRes 满动态洪峰（0.6–2 Gbps）下，QUIC 视频面排水能力弱于裸 TCP `writev` 路径，丢帧率约为 TCP 两倍（17.6% vs 8.6%，19 h 会话 render P50 62.7 ms / 1009 次 SLO 告警；同负载切回 TCP 丢帧 ~2%、render P50 22–23 ms）。因此 2026-12-09 门禁裁决**保留双栈并存**的判断得到进一步印证，QUIC 视频面排水调优已登记开放项。
- **连接池与监听器约束（2026-12-10 复盘）**：`NetworkListener<QUIC>` 承袭 `NWListener` 默认 `newConnectionLimit=1`，在快速重连场景下会阻塞新连接派发，已在 `baca979` 显式放宽至 16；建连超时覆盖四流建流阶段，避免半开会话卡死。

## 后果

- 默认体验零破坏：现有用户与旧版本对端继续默认走 TCP；6K ProRes 重动态负载当前建议固定 `TCP` 或搭配 `--codec hybrid`；
- 在有线 1GbE 饱和、频繁剪贴板大文件传输或希望规避应用层大帧解密分配的场景下，用户可在主机编辑器一键切至 `QUIC` 或 `auto`；
- 维护成本增加一套传输实现与四流连接生命周期测试：确定性 QUIC 逻辑用例常驻 GitHub 托管 CI；11 个真实回环 QUIC / real-socket helper 用例因共享 `macos-26` runner 的 listener 交付不稳定，自 2026-12-25 起不再由 GitHub-hosted nightly 执行，改由本地 `./scripts/test-loopback.sh` 或自托管手动 workflow 兜底（名单集中在 `scripts/loopback-tests.sh`）。本地 `./scripts/test.sh` 仍可跑全量；见 [CI 分工报告](../reports/2026-12-25-ci-hosted-vs-loopback.md)。
