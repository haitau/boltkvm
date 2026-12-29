# CLI 工具、运维脚本与故障恢复

`boltkvm` CLI 与 GUI 应用共享 `BoltKVMCore` 核心库，适用于无头部署、脚本化验证、诊断与长跑测试。

## 常用 CLI 命令

```bash
# 启动被控端服务
.build/release/boltkvm server --width 3840 --height 2160 --port 7474 --seconds 0

# 启动主控端（全屏 Metal 渲染 + 键鼠转发 + 自动重连）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 28800 \
  --render --switch-mode --input --reconnect

# 握手后发送一条语义命令后退出（1=调度中心 2=显示桌面 4=切左空间 5=切右空间）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 6 --remote-action 5

# 运行测试套件（XCTest 单元测试；仅装 CLT 时自动回退 CLI 自测）
./scripts/test.sh

# 协议与加密自测（无需任何系统权限）
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest

# QUIC 回环阶段诊断（默认关闭；输出 listener/accept/adopt/四流登记/waitConnection 轨迹）
BOLTKVM_QUIC_TRACE=1 ./scripts/test-loopback.sh 2>&1 | tee quic-trace.log

# 本地诊断与密钥工具
.build/release/boltkvm displays      # 查看当前显示器状态、逻辑与像素尺寸
.build/release/boltkvm doctor        # 检查 TCC 权限与 --bind auto 候选接口
.build/release/boltkvm keygen        # 生成连接密码并打印指纹
```

## 服务端与客户端参数

### 服务端常用参数

```bash
--virtual-display builtin          # 内建 CGVirtualDisplay（默认）；external 使用已有物理屏
--virtual-display-size 3008x1692   # 虚拟屏逻辑尺寸
--bind auto                        # 优先 bridge* 雷雳桥；无桥回退同机有线以太网 en*（绝不选 Wi-Fi）；本机回环传 127.0.0.1
--bind <ipv4>                      # 显式指定监听地址（不做回退）
--transport tcp|quic|auto          # 传输层（默认 tcp；quic 需 macOS 26+；auto 共存监听 TCP+QUIC）
--advertise                        # 开启 Bonjour 局域网广播（_boltkvm._udp，仅桥/有线链路）
--codec prores|hevc|hybrid|hybrid-prores|gpu-raw|auto-hybrid-prores   # 编码器（默认 auto-hybrid-prores=GPU 精确差分 + LZ4 脏块 + ProRes 动态回退；prores=像素完美整帧；hybrid=脏矩形 LZ4 + HEVC 回退；hybrid-prores=同脏矩形通路回退 ProRes 422；gpu-raw=Metal 裸块直传仅低动态）
--audio                            # 开启系统音频采集与转发（48 kHz 双声道，协商 16/24-bit）
--mic-output "BlackHole 2ch"       # 主控端麦克风回传播放到该输出设备（--audio 且存在 BlackHole 2ch 时自动选择）
--local-mute                       # 显式静音被控端默认输出（默认不静音）
--no-clipboard                     # 关闭剪切板同步
--clipboard-max-mb 512             # 非文件剪贴板单次上限（MB）
--clipboard-max-gb 0               # 文件传输额外上限（GB；0 表示按磁盘可用空间 − 20 GB 收紧）
```

### 客户端补充参数

- `--transport tcp|quic|auto`：默认 `tcp`；`auto` 优先尝试 QUIC，失败回退 TCP。
- `--mic`：采集本机默认麦克风并回传到被控端（需麦克风权限；GUI 对应主机编辑器的「麦克风回传」）。
- `--lock-on-exit`：正常退出前向被控端发送锁屏命令（默认不锁屏）。
- `--remote-action N`：握手后立即发送语义命令并退出。
- GUI 客户端可用 `open -a BoltKVM --args --connect-last` 启动：仅客户端角色生效，启动后自动连接列表中上次选中的已保存主机（供无人值守/脚本化恢复会话；正常启动仍停在连接列表）。

### GUI 应用偏好设置（`defaults write io.github.boltkvm ...`）

部分高级选项尚未暴露到 GUI 面板，可直接通过 `defaults write` 配置（修改 `server.*` 后需在被控端菜单栏重启服务生效）：

| 键名 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `server.codec` | `prores` / `hevc` / `hybrid` / `hybrid-prores` / `gpu-raw` / `auto-hybrid-prores` | `auto-hybrid-prores` | 被控端视频编码器（v0.30.1 起默认 `auto-hybrid-prores`，ADR-0007；`gpu-raw` 建议仅低动态） |
| `server.audio` | `bool` | `false` | 被控端启用音频采集与转发 |
| `client.mic` | `bool` | `false` | 主控端麦克风回传默认开关（主机编辑器按主机保存的 `mic` 字段优先） |
| `client.clipboard` | `bool` | `true` | 主控端剪切板同步总开关 |
| `client.clipboardMaxMB` | `int` | `512` | 非文件剪贴板单次上限（MB） |
| `client.clipboardMaxGB` | `int` | `0` | 文件剪贴板额外上限（GB，`0` 表示按可用磁盘 − 20 GB 收紧） |

## 服务端滚动窗口统计（2026-12-18 起）

`Server.start()` 起每 2 秒用 `DispatchSourceTimer`（挂在 `sendQueue`）调用 `reportLine()`，空闲屏幕也会打点——不再依赖「每 120 帧 / 每 240 捕捉帧」的旧节奏。日志里三种行并存：

- `stats captured=...`：**会话累计**口径（老解析脚本继续可用；`fps`/`encLat` 是自会话开始的平均值，看近期状态时不要用它）。
- `stats.win win=2s span=<实际跨度>s fps=... mbps=... encLat p50=... p95=... p99=... max=... n=... queue=<待发帧数> inFlight=<在途>/<预算> qwait p50=... p95=... n=... send p50=... p95=... n=... dropped=...`
- `stats.win win=60s ...`：同一时刻的 60 秒滚动窗口（窗口不足 60 秒时 `span` 为实际跨度）。

字段含义：`encLat` = 采集 `feedTimes` 到编码回调/贴片决策的耗时（ms，nearest-rank 分位数，样本保留 60 秒）；`queue` = `sendQueue` 里已准入但尚未发完的帧数（`pending`）；`inFlight` = 已持有编码许可的帧数 / inFlight 预算（`InFlightGate`）；`qwait` = 入队到 `sendQueue` 真正开始执行的等待；`send` = `connection.send(header:payload:)` 的调用耗时。`encLat` 样本由整帧、hybrid、gpu-raw、auto-hybrid 四条路径统一写入 `recordEncodeLatencyLocked`。控制面 `onStats` 改为最近窗口的 fps/mbps 与窗内 encLat 均值（冷启动仍为 0）。

JSONL（给 soak 脚本）：启动被控端/helper 前设 `BOLTKVM_STATS_JSONL=/path/stats.jsonl`，每次 `reportLine` 追加**两行**（`win_s: 2` 与 `win_s: 60`），字段含 `t, win_s, span_s, captured, encoded, sent, dropped, keyframes, bytes, display_updates, fps, mbps, enc_n, enc_p50_ms, enc_p95_ms, enc_p99_ms, enc_avg_ms, enc_max_ms, queue_depth, queue_bytes, in_flight, in_flight_budget, send_cap, qwait_n, qwait_p50_ms, qwait_p95_ms, send_n, send_p50_ms, send_p95_ms, audio_packets, audio_bytes`。例：`jq -c 'select(.win_s==60)' stats.jsonl | tail -5`。

客户端侧仍是既有的 60 秒窗口行：`decode ... decodeLatency p50/p95`（recv→decode）、`render.win ... p50/p95 ... gpu p50/p95`（呈现/GPU）、`loop.win`。**尚未做**跨进程逐帧串联（服务端 encLat 与客户端 decode/present 是各自独立样本），也暂未把传输层内部的「等待对端读」单独拆出来——`send` 只覆盖 `connection.send` 调用本身。

## 构建、部署与长跑辅助脚本

```bash
./scripts/install-app.sh                      # 编译 release、签名并安装到本机 /Applications 后启动
./Packaging/build-app.sh                      # 仅组装 dist/BoltKVM.app，不安装
./scripts/deploy-app.sh <被控端地址>            # 经 SSH 自动打包、上传、停旧进程并启动远端被控端

./scripts/soak-preflight.sh --host <地址>     # 长跑前检查 caffeinate、电源断言、端口与残留进程
./scripts/soak-monitor.sh --client-log <日志> # 每 5 分钟采样客户端存活与延迟指标到 monitor.tsv
./scripts/clipboard-soak.sh --peer <SSH主机> --interval 60 --minutes 480  # 双机剪贴板回归 + 长跑（含同值再复制与 300 KiB promise 文本）
./scripts/clipboard-soak.sh --peer <SSH主机> --images --interval 60 --minutes 480  # 再加双向约 530 KiB PNG 图片（promise 路径）
./scripts/quic-loopback-stress.sh --iterations 20  # 重复 11 项回环并带 BOLTKVM_QUIC_TRACE=1，失败保留逐轮日志
./scripts/rescue.sh --host <地址>             # 一键检查 SSH (22) / VNC (5900) / BoltKVM (7474) 连通性
```

## 被控端重启故障恢复

```text
重启 ──► SSH 就绪 ──► 自动登录进入桌面会话
                          ├─ 登录项启动 BoltKVM.app
                          ├─ 应用拉起 boltkvm-server，创建虚拟屏并监听端口 7474
                          └─ 若停留在锁屏界面 → 通过系统屏幕共享 vnc://<地址> 解锁
```

- 建议通过 `BoltKVM.app` 的「开机自动启动」托管服务端，不要用 `launchd` 直接运行 CLI 二进制（`launchd` 缺少 GUI 责任进程身份，无法获取屏幕录制 TCC 权限）。
- 重启后若失联，运行 `./scripts/rescue.sh --host <地址>` 快速定位 SSH / VNC / BoltKVM 哪一层中断。
