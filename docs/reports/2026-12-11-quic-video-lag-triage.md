# 远程全屏卡顿归因（QUIC 视频面 × 6K ProRes 编码预算 × mini 内存）

- 日期：2026-12-11
- 触发：用户报告远程全屏打字/切程序卡顿，"最近 1–2 天"加重；要求区分 boltKVM 与被控端资源因素
- 环境：主控端 Pro 与被控端 mini（M4 Pro / 64 GB / macOS 27.2.1），两端 v0.20.2（12-10 19:34 安装），虚拟屏 6016×3384 ProRes 422，会话 QUIC(auto)，音频开
- 结论先行：**卡顿主要是 boltKVM 侧两个因素叠加**——QUIC 视频面高码率丢帧率翻倍（近期恶化主因）+ 6K ProRes 硬编零余量（结构性）；mini 的 CPU/温度始终不是瓶颈，内存压力真实但为次要贡献。

## 方法

双端每 2 s 指标采样（进程 CPU/RSS、总 CPU、内存可用、swap/换页计数）+ 带时间戳的 BoltKVM 日志流，共约 1.5 h；另对两端 `~/Library/Logs/BoltKVM.log` 历史会话按连接分段做 TCP/QUIC 时代 A/B。采样脚本与原始 TSV 未入库（会话工作区 `docs/_scratch/`），关键命令如下。

## 发现

### 1. QUIC 视频面丢帧率约为 TCP 两倍（近期恶化主因）【事实】

对服务端日志按连接分段统计（`awk` 按 `client connected` 切段、取每段末条 `stats captured=…` 累计值）：

| 时代 | 会话数 | 平均编码 fps | encLat | 丢帧率 |
|---|---|---|---|---|
| TCP（12-10 前） | 90 | 29.6 | 16.23 ms | **8.6%** |
| QUIC（12-10 起） | 13 | 42.6 | 15.16 ms | **17.6%** |

12-10 19:34 两端安装 v0.20.2 后，主机发现对支持 QUIC 的被控端默认 `auto`（优先 QUIC），此后 19/19 连接全走 QUIC——与用户"最近 1–2 天变卡"的时间线吻合。最长 QUIC 会话（19 h）1152 个统计窗口中 1009 次 GUI SLO 告警，render P50 62.7 ms / P95 71.6 ms；单帧停顿 1.1–1.5 s。

同负载切回 TCP 实测（用户打字中采样）：丢帧 ~2%、RTT 0.6–1.1 → 0.3–0.4 ms、render P50 22–23 ms / P95 26 ms / 最差 148 ms、动态到屏 10–25 fps。**QUIC 视频面在 6K ProRes 0.6–2 Gbps 洪峰下的排水能力弱于裸 TCP writev 路径，归因修复移交开放项。**

### 2. 6K ProRes 硬编零余量（结构性，两种传输皆然）【事实】

- 硬编单帧 encLat 会话均值稳定 16.3–16.4 ms ≈ 60 Hz 帧周期（16.7 ms）的 98%，长期超 12 ms 预算（服务端日志累计 20,581 条该告警）；
- 编码并发预算 `inFlight=2`（ProRes）：额度满即丢帧（`Server.swift` 采集回调超时路径）；发送侧 `sendCap=4 帧 / 8 MiB`，而 6K ProRes 均帧 ~5 MB，1–2 帧即顶到字节上限；
- 内容驱动采集下打字期实际采集 10–17 fps，客户端到屏 P50 22–35 ms——**打字残延迟的主项是每帧 ~17 ms 编码成本**，切 TCP 后依然存在。

### 3. mini 资源画像：CPU/热无关，内存有压力【事实 + 推断】

- CPU 总占用 ~7%（boltkvm-server 均值 29.5%、峰值 ~44%），`pmset -g therm` 无热限记录；【事实】
- 内存可用 19–30%、压缩器存量 19.2 GB、swap 已用 5.6 GB、空闲页 ~400 MB；【事实】
- 常驻本地大模型服务（35B 4bit，`--idle-release off`，内存预算 25.2 GiB，12-09 晚启用）为 wired ~26 GB 的主要构成；空闲期无活跃换入，观测窗仅 3 次小规模 swap-in 跳变（≤488 页）；【事实】
- 200–500 ms 级单帧停顿与 swap-in 的相关性弱，更像管线侧抖动；释放该 26 GB 可作为对照实验（未执行）。【推断】

### 4. 桌面存在 ~12 Hz 持续动画源【事实】

用户零输入的 9 分钟里画面仍以 ~12 fps、600+ Mbps 持续更新（服务端 stats 与客户端 fps 双证）。来源未定位（嫌疑：浏览器或 IM 的某窗口）。hybrid 启用后该项的带宽代价下降约 20 倍。

### 5. 处置与 hybrid 实测【事实】

用户侧处置：主机传输切 TCP；`server.codec=hybrid` 启用（GUI 暂无编码器选项，经 `defaults write` + helper 重启生效）。hybrid 双模式实测（用户实际使用）：

| 场景 | 到屏 P50 | 备注 |
|---|---|---|
| 打字/小改动（tiles） | **~3 ms** | 无损脏矩形贴片，较 ProRes+TCP 的 22–23 ms 提升一个数量级；用户主观"好不少" |
| 大幅动态（video/HEVC） | ~60 ms | encLat 32–43 ms（高于 ProRes 的 16.4 ms，成因待查，疑似 6K BGRA→HEVC 输入转换）；`inFlight=1` 下动态期丢帧率升高 |
| 码率 | **23–35 Mbps** | 自 ProRes 的 600–700 Mbps 降约 20 倍 |

## 复现要点

```bash
# 服务端会话 A/B 分段（被控端日志）
awk '/client connected/ {if(s)emit(); t=/QUIC/?"QUIC":"TCPera"; s=1; cap=drop=0}
     /stats captured=/ {…取各字段…} END{if(s)emit()}' ~/Library/Logs/BoltKVM.log
# 双端 2 s 采样：ps -o %cpu=,rss= -p <pid>、memory_pressure、sysctl vm.swapusage、
# vm_stat（16K 页）、pmset -g therm；日志 tail -f 加时间戳后与指标对齐
```

## 开放项（已登记 open-items）

QUIC 视频面高码率排水归因、hybrid video 子模式 encLat 40 ms 成因与 `inFlight=1` 丢帧策略、GUI 编码器选项、`sendByteCap` 对 6K 帧的适配、动画源定位、mini 大模型常驻的停顿对照实验。
