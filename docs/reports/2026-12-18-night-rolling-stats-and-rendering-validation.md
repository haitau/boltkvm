# 2026-12-18 夜间：服务端滚动窗口统计 + 6K 动态真机验证（部分）

- 时间：2026-12-18 23:30–23:58（Asia/Shanghai）
- 起点：`7642c3e`（本地 ahead 7，未 push；用户验收后才 push）
- 本轮新提交：`220f268 feat(stats): 服务端改 2s/60s 滚动窗口，输出 encLat 分位数/队列/在途与 JSONL`
- 结论：**可观测性交付完成并经真机 6K 动态会话验证；12-18 三处渲染修复在真机大量执行且 MTL debug 无 validation error，但屏幕锁定无法目视确认洋红块/行切半，不能算闭环。** QUIC / sendByteCap / hybrid encLat 的 A/B、8h 窗口未做（见 §4）。

## 1. 完成：服务端滚动窗口统计（`220f268`）

`Server.start()` 每 2 秒以 `DispatchSourceTimer`（挂 `sendQueue`）调用 `reportLine()`；删除 onEncoded `encoded % 120` 与 capture `captured % 240` 的旧触发（及已无用的 `shouldReportOnCaptureLocked` 协议要求）。空闲屏幕也会打点。

- `Sources/BoltKVMCore/RollingMetrics.swift`（新）：`LatencySummary`（nearest-rank p50/p95/p99/max/avg，按窗口过滤 sample）、`ServerStatsWindows`（short=上一份报告 delta；60 s=最近 ≤ now−60 s 的快照，带 `spanSeconds` 实际跨度）、`InFlightGate`（`DispatchSemaphore` 同形 API + `inFlight` 计数 + `budget`，替换 `Server.inFlight`）。
- 四条 encLat 记录路径（整帧 onEncoded、hybrid、gpu-raw、auto-hybrid）统一走 `recordEncodeLatencyLocked`（按时间戳 sample，最多 4096 条 ≈ 68 s@60fps）；`sendQueue` 的 6 个 `async` 站点统一经 `enqueueSend` 包装记录 `qwait`；整帧与三类贴片的发送记录 `send` 耗时。
- 日志新增 `stats.win win=2s ...` 与 `stats.win win=60s ...`：`encLat p50/p95/p99/max/n`、`queue`（pending）、`inFlight=used/budget`、`qwait p50/p95/n`、`send p50/p95/n`、`dropped`。旧 `stats captured=...` 行保留为**会话累计**口径（老解析器不动）。`onStats` 控制面回调改用短窗的 fps/mbps 与窗内 encLat 均值（冷启动仍为 0）。
- `BOLTKVM_STATS_JSONL=<path>`：每次 reportLine 追加两行 JSON（`win_s:2` 与 `win_s:60`），含上面全部字段 + `captured/encoded/sent/keyframes/bytes/display_updates/audio_packets/audio_bytes/queue_bytes/send_cap` 等；一条一行，`jq -c 'select(.win_s==60)'` 可消费。
- `docs/cli-and-ops.md` 补字段表、JSONL 字段与边界：客户端仍是既有 60 秒 `decode`/`decodeLatency`/`render.win`/`loop.win` 行；**未做跨进程逐帧串联**（服务端 encLat 与客户端 decode/present 是独立样本）；`send` 只覆盖 `connection.send` 调用本身，传输层内部等待未单列。

**验证【事实】**：`swift build -c release` 通过；`./scripts/test.sh` → **457 tests, 9 skipped, 0 failures**（新增 6 条 `RollingMetricsTests`，含一条 reportLine → JSONL 两行 / onStats 恰好一次 的回归）。9 skip = 1 条 `AudioRouteChangeTests`（需 `BOLTKVM_AUDIO_ROUTE_TEST=1`，一直如此）+ 8 条 `InputChromeRoutingTests`（当前屏幕锁定，测试无法把窗口设为 key；本轮之前是 451/1/0）。

## 2. 真机验证（mini 部署 0.30.1 (474) @ `220f268`）

用 `scripts/deploy-app.sh mini` 部署（签名身份未变，TCC 保留）；laptop 侧以同一 commit 的 `.build/release/boltkvm client` 跑（GUI app 临时退出，测完已重新 `open -a /Applications/BoltKVM.app`；未自动重连，需在主机列表点连接）。

### 2.1 120 秒基线（桌面基本静态，auto-hybrid-prores / tcp / 6K）

命令形态：`MTL_DEBUG_LAYER=1 boltkvm client --host <mini> --port 7474 --transport tcp --render --input --reconnect --seconds 120 --request-size 3008x1692 --request-quality 1`。

- 客户端：`render.win ... p50=9.6ms p95=10.8ms max=18.3ms ... fps=24.8`；`SLO windows hit=2/2 (100%)`；`tiles=8724 applied`，`decoded=1 failed=0`（唯一整帧=锚定）。
- 服务端 `stats.win win=60s span=60.19s fps=24.8 mbps=17.0 encLat p50=8.54 p95=9.63 p99=10.27 max=21.38 n=1490 queue=0 inFlight=0/1 qwait p50=0.03 p95=0.04 n=1487 send p50=0.15 p95=0.22 n=1486 dropped=2`。
- 客户端日志有 `Metal API Validation Enabled`；无 validation error。出现 1 条 `decode latency P95 109.1ms` WARNING，来自唯一整帧锚定（样本 1 条）——与既有报告同样的口径噪声。

### 2.2 300 秒 6K 动态（本轮主要真机证据）

负载：mini 上跑 `boltkvm-night pattern /tmp/pattern.png 330`（复制自 laptop `.build/release/boltkvm` 的独立 CLI，因 GUI app 的 bundle 二进制度假态被 single-instance 拒绝）；pattern = 384 px 红色方块在 3008×1692 虚拟屏上做 X 10 s / Y 7 s 往返（约 2.5% 脏区，60 fps 持续出帧）。客户端同上，`--seconds 300`，`MTL_DEBUG_LAYER=1`。

| 证据 | 值 |
|---|---|
| 客户端 `render.win`（5 个 60 s 窗） | fps 60.0；p50 10.1/9.9 ms，p95 13.3–13.4 ms，max ≤36 ms |
| 客户端 SLO | `SLO windows hit=5/5 (100%) budget=50ms tierBreaches=0` |
| 贴片路径 | `tiles=18036 applied`；`decoded=1 failed=0`（整帧仅锚定 1 帧） |
| 服务端 `stats.win win=60s`（末窗） | `span=61.97s fps=60.0 mbps=31.5 encLat p50=8.52 p95=11.83 p99=12.52 max=34.63 n=3598 queue=0 inFlight=0/1 qwait p50=0.04 p95=0.06 n=3598 send p50=0.16 p95=0.25 n=3598 dropped=0` |
| 服务端 legacy 累计行（末） | `tiles=17994 sent/0 dropped`、`autoProRes=1 anchor=1`、`autoFallback=pct:0,bytes:0,lz4:0,queue:0`（动态全程停在 tiles，**未触发回退/重锚定路径**） |
| Metal Validation | `Metal API Validation Enabled` 出现；grep 无 validation error / error:；`Metal API Validation Enabled` 窗口内 0 失败 |
| 服务端日志 | 本窗口 `error|failed|panic` 0 命中 |
| 退出 | 客户端 exit 0；`session ended; accepting next client`；无残留 pattern 进程 |

**判定**：三处渲染修复涉及的贴片大量执行（18036 applied）+ 整帧锚定 1 帧，约 300 s 内 60 fps 稳定、MTL debug validation 无告警。**不能宣称洋红块/行切半视觉闭环**：屏幕处于锁定状态，无法用肉眼看画面/截屏确认；也没做「高频终端」被控端窗口（无人值守下不可靠地开 GUI 终端）——用 384 px 移动 pattern 代替。

## 3. 夜间一次误操作与恢复（须如实记录）

- 23:35 我执行 `boltkvm server --help` 想确认用法；**该子命令不识别 --help，直接启动了真实 server**（约 60 s 后才被终止）。它创建了一块 3840×2160 的 `boltKVM` 虚拟屏（系统日志 23:36:09 有该 display 的 ColorSync profile 建立记录）。
- 进程退出后该虚拟屏一时残留（`boltkvm displays` 见 2 块：T3252U + boltKVM；尝试同 identity 重建被系统拒绝）。
- **恢复**：执行 `caffeinate -u -t 2` 模拟用户活动（当时屏幕已锁定），系统随即移除残留虚拟屏；`boltkvm displays` 回到 1 块（id=5 T3252U，main），`system_profiler` 无 boltKVM。**没有做过原地 mode-switch、没有换主屏、没有 WindowServer wedge/panic**。当前无残留 server 进程。
- 教训：`boltkvm server` 没有 `--help` 守卫；**夜间脚本不要跑这种事前探用法**（要读 CLI.swift）。另外锁定屏幕时 `caffeinate -u` 可用于让 WindowServer 回收残留的虚拟屏（本轮实测一次成功）。本轮没有把这一行为写进 AGENTS —— 可另行决定。

## 4. 未做 / 阻塞（明早需要继续）

- **QUIC 6K 高码率 A/B**（17.6% vs TCP 8.6%）：未跑；本轮 mini 会话是 TCP `auto` 发现后落地的现有连接；新 stats 已就绪。
- **sendByteCap 8 MiB A/B**：未做；需要 ProRes 动态 + 可改 cap 的 server build（未加 env 覆盖，没动常量）。
- **hybrid video HEVC encLat 32–43 ms 成因**：未做。
- **8 h 长跑、睡眠/唤醒、物理拔雷雳线、GUI `--render` 目视、hybrid444/hybridProRes/gpu-raw 真机、高频终端、洋红块/行切半目视**：未做（屏幕锁定 + 夜间时间）。
- **push**：按用户「明天验收过之后才 push」，未推；本地 `origin/main..main` 共 8 个提交（`220f268` 之上还有 `7642c3e`、`685a5d9`、`3285aef`、`1b866e0`、`11eea85`、`e28a5da`、`8940c72`）。
- 状态：GUI app 已重新 `open`（PID 91855）但停在主机列表未自动重连；mini helper 为新 build，`--codec auto-hybrid-prores --audio --transport auto --advertise`；屏幕仍锁定。
- 既有遗留：mini 上还有 12-16 长验留下的 sampler `bash -c ... sleep 1800 ...`（PID 81804）与一个 Terminal `pattern ... 30` 进程（PID 61253）；非本轮产生，未动。

## 5. 复现/证据文件（临时，未入库）

- `/tmp/night-client-120s.log`、`/tmp/night-client-dynamic-300s.log`（客户端）
- mini `~/Library/Logs/BoltKVM.log`（offset 290 / 757 之后的轮次）
- `/tmp/mini-dynamic-run.log`（本轮 dynamic 窗口拷贝）
- `/tmp/ghostfix.log`（误启动/重建被拒日志）
- `/tmp/deploy-mini-night.log`
