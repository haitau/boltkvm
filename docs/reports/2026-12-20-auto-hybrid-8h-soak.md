# 2026-12-20 auto-hybrid-prores 8h 连续长跑（6K / 60fps 动态 pattern）

- 起止：2026-12-19 19:57:48 → 2026-12-20 03:57:48 CST；客户端自报 `elapsed=28800.79s`（8h 整）
- 版本：两端 0.30.1 (474) @ `220f268`（含 12-18 三处渲染修复、滚动窗口 stats、钥匙串内存导入修复）；mini helper 参数 `--width 6016 --height 3384 --codec auto-hybrid-prores --audio --transport auto --advertise`
- 客户端：`.build/release/boltkvm client --host <mini> --port 7474 --transport tcp --render --input --reconnect --seconds 28800 --request-size 3008x1692 --request-quality 1`
- 负载：mini 虚拟屏（3008×1692 逻辑 / 6016×3384 背板）上运行 `/tmp/boltkvm-night pattern /tmp/pattern.png 29100`：384px 红块 X 10 s / Y 7 s 往返（约 2.5% 脏区，60 fps 持续）；**屏幕保持点亮且已解锁**（用户设置 `caffeinate -isud` 整晚不熄屏）。
- 原始数据（未入库）：`~/soak/2026-12-19-auto-hybrid-8h/` 下 `client.log`（11068 行）、`monitor.tsv`（485 行，60 s 一次）、`server.log`（57633 行，mini helper 日志 offset 79181 后的完整切片）、`sample.sh`、`RUN.txt`

## 1. 结论

| 判定项 | 实测 | 结果 |
|---|---|---|
| 单次连续 ≥8h | 28800.79 s（起止 19:57:48 → 03:57:48） | ✅ |
| 0 非预期断连 | 客户端 `connected to` 1 次、`auth ok` 1 次；475 条 `loop.win` 全部 `reconnects=0`；服务端 `client connected` 1 次、`session ended` 1 次（只在到点退出时） | ✅ |
| RSS 增长 <20% | 客户端 warmup 后 122.5 MB → 末 10 分钟 139.0 MB（**+13.5%**, 峰值 143.4 MB，后 6h 平台 ~139–141 MB）；服务端首 425.8 MB → 末 183.8 MB（**−57%**，steady 下降；会话结束回落到 35 MB） | ✅ |
| SLO / 延迟 | 客户端 **SLO windows hit=480/480（100%）**，budget 50 ms，`tierBreaches=0`；但 render p95 绝对值 36.7 ms（480 窗中位 32.7 ms）**高于** 3h50m 静置基线的 14.5 ms | SLO 通过；绝对值不可与静置基线直接比（见 §4） |
| 日志健康度 | error/failed/panic 0；两类 WARNING 均可归因（§5） | ✅（带说明） |

**判定：8h 连续窗口、断连、内存三项通过；SLO 100% 同基线。** 按 open-items §1.1 的「8 小时完整窗口」口径可标完成。**但「延迟不劣于 14.5 ms 静置基线」不能宣称**：本轮是同屏 60 fps 动态负载，基线是锁屏/静置 6.5 fps（详见 §4）。

## 2. 帧率与丢帧

- 客户端 `render.win` 480 个 60 s 窗：fps min 59.8 / median 60.0 / max 60.0；总帧 `render frames=1727770 elapsed=28800.79s fps=60.0`。
- 服务端 14400 个 `stats.win win=60s`：fps min 59.9 / median 60.0 / max 60.0；mbps median 32.0（max 43.1）。
- 到点退出前 legacy 累计（`stats captured=`，`session: client disconnected` 之前最后一条）：
  `captured=1727988 encoded=19 sent=1727984 dropped=4 key=19 fps=60.0 bitrate=32.0Mbps encLat=10.73ms tiles=1727969 sent/0 dropped/32.0Mbps autoProRes=15 anchor=1 noChange=0 frames=1727988 baseline=1727984 autoFallback=pct:5,bytes:0,lz4:13,queue:0 autoFallbackSuppressed=4 auto-hybrid-prores`
- **启动 4 丢**：第一条 legacy 行 `captured=120 ... dropped=4`，前一行日志 `dirty 98.4% (4902 tiles) exceeds 40% differ hard cap` → 首帧整屏走 ProRes 回退/准入丢弃；之后整个 8h `dropped` 不再增长（逐 2 s 窗的 `Stats` dropped 只在最后关停竞态出现 20）。**运行期（启动 2 s 之后到断连前）0 丢**。
- 关停竞态：`session: client disconnected` 之后 `tile enqueue congested; re-anchoring on next frame`，dropped 4→24、tiles sent/1 dropped；与 12-16 报告同一类「关停后迟到回调」噪声，不计运行期丢帧。
- 客户端 `decode` 最终行：`decoded=15 failed=0 elapsed=27948.254s fps=0.0 recv p50=47.2ms p95=110.8ms decodeLatency p50=56.1ms p95=120.0ms max=120.0ms tiles=1731681 applied`。8h 中仅 15 帧走 VT ProRes 解码（锚定/回退），其余 **1,731,681 次展示更新全部是 tile 路径**。

## 3. 延迟（遥测，单位 ms）

**服务端 stats.win win=60s：14400 窗（每 2 s 报一次的同窗切片）**

| 字段 | 窗中位 | 分布 |
|---|---|---|
| encLat p50 | 11.18 | 10.33–11.46 |
| encLat p95 | 12.38 | 12.27–12.94 |
| encLat p99 | 12.93 | max 20.88 |
| 单窗 encLat max | 30.31（中位） | 最大 136.14 |
| qwait p50 / p95 | 0.05 / 0.06 | — |
| send p50 / p95 | 0.18 / 0.25 | — |
| queue | 0（全程所有窗） | max 0 |
| inFlight（采样瞬时） | 0 / 1（所有窗） | 采样瞬间 always 0 |

**客户端 render.win 480 窗**

| 字段 | min | 窗中位 | p95 | max |
|---|---|---|---|---|
| fps | 59.8 | 60.0 | 60.0 | 60.0 |
| p50 | 13.7 | 31.0 | 36.3 | 37.2 |
| p95 | 20.7 | 32.7 | 37.7 | 38.5 |
| 单窗 max | 26.8 | 37.8 | 53.6 | 137.7 |
| gpu p50 | 3.8 | 18.1 | 33.3 | 33.3 |

收尾整段：`render frames=1727770 elapsed=28800.79s fps=60.0 drawable=6016x3384 latency p50=21.0ms p95=36.7ms max=39.9ms`；`SLO windows hit=480/480 (100%) budget=50ms tierBreaches=0`。

**解读**
- 服务端编码/入队/发送都很稳：p50 11.2 / p95 12.4 ms，qwait 0.05 ms，send 0.18 ms，队列永远 0。**问题不在 server 编码或发送排队。**
- 客户端 p95（中位 32.7）是 3h50m 静置基线 14.5 ms 的约 2 倍，且 GPU 时间随小时段锯齿变化（gpu p50 3.8↔33.3，p50/p95 同相）；整段小时桶 p95 中位 32.5 → 37.3 再在 7.5h 降到 22.3。**非单调增长**，不是泄漏；全部窗仍 <50 ms SLO。原因未验证：屏幕点亮+60 fps 动态 vs 基线锁屏静置（6.5 fps）是最可能条件差异，也可能是显示同步/功耗态；**不作为「同条件不劣于基线」证据**。收尾后同一屏另跑 60 s（未锁屏、60 fps pattern）`p50 21.6/p95 22.4`，说明该值会随状态变化（[未经核实]）。
- 客户端唯一 `WARNING: decode latency P95 120.0ms exceeds 33ms budget` 来自 15 个整帧解码样本（tiles 不经 VT 解码）；样本太小，不代表 tile 路，也不足以判断整帧回退性能。

## 4. 口径说明（为什么不直接与 14.5 ms 比）

- 3h50m auto-hybrid 基线（[2026-12-16 长验](2026-12-16-dual-machine-long-run.md) §2）是**夜间锁屏静置真实桌面**：fps 6.5，p95 14.5 ms。
- 本轮是**屏幕点亮 + 384px 移动 pattern 60 fps**：p95 36.7 ms，仍 <50 ms 预算且 480/480 SLO 通过。
- 两组负载条件不同，不能据此说「同条件延迟劣化」或「不劣于基线」；本轮只证明：**在 6K/60fps 动态下 8h 连续、SLO 100%、内存稳定**。同条件 A/B 未做。

## 5. 内存 / CPU（monitor.tsv，60 s 采样）

- 485 行，其中 480 行 client_alive=1（19:57:57→03:57:46）；行首尾都有，无采样中断。
- **client RSS (KB)**：首 122080 → min 121920 → max 143424 → 末 139040；warmup 后（第 5–15 分钟均值）122463 → 最后 10 分钟均值 139043 = **+13.54%**；30 min 桶：[123423, 135580, 135819, 136010, 136112, 140717, 140237, 139801, 138933, 138909, 139657, 140411, 138977, 139556, 139154, 139748]（1.5h 后平台 ~139–141 MB）。**<20% 红线**，后 6h 平。
- **server RSS (KB)**：首 425808（抓取时端口/warmup 高峰）→ min 183760 → 末 183760；5–15 分钟均值 332327 → 最后 10 分钟均值 183766 = **−44.7%**；30 min 桶单调下降：[339094, 332663, 289571, 228646, 231097, 227204, 218426, 216210, 208049, 207858, 200931, 196348, 193672, 191898, 191584, 188036]。会话结束后 helper 降到 35072 KB 后维持（空闲态）。
- **CPU**：client 平均 7.47%（max 10.0）；server helper 平均 31.16%（max 36.5）。

## 6. 日志健康度

| 计数 | 说明 |
|---|---|
| 14401 × `WARNING: drop ratio exceeds 1%` | **旧分母 bug**：`reportLine` 用 `d/(e+d)`，但 auto-hybrid 的 `encoded` 只计 ProRes 整帧（到点前 19）；累计 `dropped=4`（启动瞬态）→ 4/(19+4) 永远 >1%，现在 2 s 定时报告导致每 2 s 一条。非真实丢帧（逐窗 `stats.win dropped=0` 全程）。**已随后修复**：`dropRatioExceedsOnePercent(dropped:updates:)` 用 `displayUpdates` 做分母且只看短窗（并加测试）；本报告原始日志里的 14401 条仍是旧代码产物。 |
| 1 × `WARNING: decode latency P95 120.0ms exceeds 33ms budget` | 15 个整帧解码样本（>98% 输出走无 VT 解码的 tile 路），阈值 33 ms 是整帧解码预算；见 §3。 |
| error / failed / panic | 0（客户端 `decode ... failed=0`；server 无 error/failed/panic 行）。 |

## 7. 未验证 / 限制

- 负载是 virtual-display 上的 384px 移动方块（约 2.5% 脏区），**不是真实高频终端/满动态**；没有 6K ProRes 满动态、没有 QUIC、没有 hybrid444/gpu-raw。
- 未做睡眠/唤醒（用户整晚不熄屏）；未做物理拔雷雳线。
- 未启用 `BOLTKVM_STATS_JSONL`（用 `stats.win` 文本行 + `monitor.tsv`）；原始逐 2 s 日志在 `server.log`（57633 行）与 `client.log`（11068 行），未入 git。
- 「同条件（屏幕亮、60 fps）下是否劣于更早版本」未做 A/B；sawtooth GPU 时间的原因未核实。
- 需要后续：`drop ratio` 分母口径已在 `1250a72` 修复；有可信的同屏 60 fps 基线后再评估 render p95。

## 8. 复跑 / 分析命令（原始数据在 `~/soak/2026-12-19-auto-hybrid-8h/`，未入 git）

```bash
cd ~/soak/2026-12-19-auto-hybrid-8h
grep -c '^render\.win elapsed=' client.log     # 480 个 60 s 窗（不要用 ^render.win，会匹配 render window ready）
grep -c '^connected to ' client.log            # 1 → 0 次重连
grep '^loop.win' client.log | grep -vc 'reconnects=0'   # 0
grep '^SLO ' client.log                        # SLO windows hit=480/480 (100%) budget=50ms tierBreaches=0
grep '^render.win elapsed=' client.log | tail -1
grep -c 'stats.win win=60s' server.log         # 14400
grep 'stats.win win=60s' server.log | tail -1
grep -c 'WARNING: drop ratio' server.log       # 14401（旧代码产物，1250a72 已修）
grep -ciE 'error|failed|panic' server.log      # 0
# 服务端 encLat p95 的 60 s 窗中位数 → 12.38：
grep 'stats.win win=60s' server.log | sed -E 's/.*encLat p50=[0-9.]+ p95=([0-9.]+).*/\1/' | sort -n | awk '{a[NR]=$1} END{print a[int(NR/2)]}'
# 加减环境变量复跑这一轮（被控端 helper 或 boltkvm-server 启动前）：
# BOLTKVM_STATS_JSONL=/tmp/boltkvm-stats.jsonl ...  # 每 2 s 追加 win_s=2 与 win_s=60 两行 JSON
```

客户端 RSS：`awk -F'\t' 'NR>1 && $3==1 {print $4}' monitor.tsv | sed -n '1p;$p'` → `122080` / `139040`；server：把 `$4` 换成 `$6` → `425808` / `183760`。warmup 后增长与 30 min 桶由 Python（`statistics.mean`）在会话内计算；数字与 §5 一致。
