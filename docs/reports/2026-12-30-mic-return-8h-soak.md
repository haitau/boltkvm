# 2026-12-30 主控端麦克风回传 8 小时长跑（v0.31.0 / 525，实时 GUI 会话被动观测）

## 背景与方法

v0.31.0 发布时麦克风回传只做过 10 分钟冒烟。为在夜间不熄屏窗口里验证更长时间，同时**不打断用户正在使用的 Pro → mini GUI 会话**，本轮不重启、不部署新构建，只做被动采样：

- Pro（主控端）客户端 GUI：`/Applications/BoltKVM.app/Contents/MacOS/BoltKVM --connect-last`（10:13 启动）；默认输入「外置麦克风」48 kHz 单声道；hosts.json 里 mini 的 `mic=true`，麦克风回传处于开启状态。
- mini（被控端）服务端：`boltkvm-server server --width 6016 --height 3384 --port 7474 --virtual-display builtin --virtual-display-size 3008x1692 --codec auto-hybrid-prores --audio --control-socket … --advertise --transport auto`；默认输出为包含 `BlackHole 2ch` 的多输出设备，服务端自动把回传 PCM 播放到默认聚合输出（进入 BlackHole）。
- 版本：Pro / mini 均为 **0.31.0 (525)** 本地构建（HEAD `842b5a0`，不含 2026-12-30 晚提交的 AUHAL 采集优化与剪贴板空清单修复）。
- 时间线：
  - 当前会话自 **10:14:43** 左右开始（Pro 日志行 18834 `connected to <mini>:7474`，行 18850 `mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)`）。
  - **19:02:51** 启动被动采样器（每 60 s 一行）；`caffeinate -isud`（PID 41367，18:35 启动）保持屏幕与系统不睡；`pmset` 断言 `PreventUserIdleDisplaySleep 1` / `PreventSystemSleep 1` 在 start/end 快照中均持有。
  - **03:02:45** 最后一次采样；**03:02:51** 采样窗结束（7h58m54s，473 行）；**03:03:47** 自动收尾：保存 Pro 会话日志切片 `client.log`（自 10:14，28,111 行）、mini 全量日志 `server.log`（132,787 行），运行 `analyze.py` 写入 `analysis.txt`。
  - 会话总连续时长：约 **16h48m**（10:14:43 → 03:02:45；Pro 端 1010 个 60 s 窗口）。其中夜间不熄屏采样窗 **7h58m54s（473 个采样行，19:03:43 → 03:02:45）**。

## 1. 结论【事实】

| 判定项 | 实测 | 结果 |
|---|---|---|
| 夜间 8h 会话连续 | 473/473 样本 Pro 与 mini 进程均存活；采样窗内 Pro 重连/关窗/读写错误 0、mini `client connected` 增量 0、`session ended` 0；整段 16h48m 会话仅 1 次 `connected to` / `auth ok` / `mic: capturing` | ✅ |
| 麦克风回传持续 | Pro `mic.win` 夜间 473 窗，每 60 s 2,883,328–2,885,056 帧；mini `audio.win` 夜间 473 窗，每 60 s 2,879,232–2,885,056 帧；rms 中位 −44.5 dBFS | ✅ 连续 48 kHz 回传/播放，0 次发送失败或 mic 错误（旧采集路径延迟见下） |
| 间隔（旧构建） | mini `audio.win` gap p50 中位 **96.1 ms**（96.0–96.2）、p95 中位 **106.8 ms**（106.7–107.0），473/473 样本 | 与 [2026-12-29 报告](2026-12-29-microphone-return.md) §3.3 的 `AVAudioEngine` 4,800 帧（≈100 ms）回调一致；属旧构建预期值 |
| 整段 16h48m 麦克风帧数 | Pro `mic.win` 1009 窗合计 2,910,758,208 帧；mini `audio.win` 1010 窗合计 2,910,816,000 帧；差 57,792 帧（≈0.002%，1 个窗口边界差） | ✅ 双端帧数一致 |
| 日志错误 | panic 0、`error:` 0、Pro 会话事件 0、Pro `error_matching_lines` 0；mini 夜间采样错误/WARNING 0（整段 52 条 WARNING 均在白天：32 条 `encode latency >12ms`、20 条 `drop ratio exceeds 1%`，均为视频路径） | ✅ mic/音频路径 0 错误 |
| 内存 | Pro RSS 143,584 → 134,064 kB（min 88,080 / max 159,536）；mini RSS 267,376 → 165,376 kB（min 36,880 / max 267,456） | 无单调增长；mini 从白天 267 MB 回落至夜间约 160–170 MB |
| 不熄屏/不休眠 | 473/473 样本 `capture throttle … asleep=false`；`caffeinate -isud` 断言在 start/end 快照中均持有 | ✅ |
| 视频负载 | 夜间 mini fps 中位 0.0、max 3.4（虚拟屏整夜近乎静止）；整段 fps 中位 1.0、p95 58.6、max 60 | 本轮只证明会话/回传/内存稳定，**不**证明高负载视频性能 |

## 2. 双端日志（整个 10:14 → 03:02 会话）

**Pro `client.log`（28,111 行）**

- `connected to 10.0.20.2` 1、`auth ok` 1、`mic: capturing default input` 1；`window: closed by user` / `reconnecting` / `client read error` / `client render error` 0；`error_matching_lines` 0。
- `mic.win` 1009 窗：帧/窗 2,879,232–2,885,056（48 kHz 名义 2,880,000），rms 中位 −44.5 dBFS（−46.5…−33.9）；末行 `mic.win frames=2885056 rms=-45.1 dBFS mbps=1.54`。
- `audio.win` 1010 窗（mini 系统音频 → Pro）：gap p50 恒 21.3 ms（n=3001/窗）；帧/窗 2,865,600–2,881,920；夜间 mini 静音，末行 rms −120.0 dBFS。
- `render.win` 1010 窗：fps 中位 1.0（p95 57.9、max 59.9）；p50 中位 3.2 ms（p95 29.4、max 90.0）；p95 中位 19.7 ms（p95 33.5、max 94.4）；WARNING 共 228 条，全部是 `window P95 … exceeds the 50ms GUI SLO`，其中 207 条发生在夜间 19:02 之后（见 §4 解读）。
- 旧构建的 `mic.win` 没有 gap 字段（本次采集优化后才追加）。

**mini `server.log`（132,787 行）**

- `client connected` 1、`session ended` 0、`session: client disconnected` 0、`auth ok` 1；`panic` 0、`error:` 0；`audio done` 0（会话未结束）。
- 麦克风回传播放 `audio.win` 1010 窗：gap p50 中位 96.1 ms（96.0–96.5）、p95 中位 106.8 ms（106.7–108.0）、max 中位 107.1 ms（max 133.5）；每窗间隔数 n 中位 600（598–601，即每 ~100 ms 一包）；帧/窗 2,875,136–2,885,056；rms 中位 −44.5 dBFS（与 Pro 端一致）。
- `audio: microphone return auto-selected BlackHole 2ch` / `audio: microphone return playing to BlackHole 2ch` 各 1。
- `capture throttle … asleep=true` 0 次；末行 `capture throttle: display=87 active=true asleep=false frames=808669`（帧计数滚到约 80.9 万）。
- WARNING 52 条（32 条 `encode latency … exceeds 12ms budget` + 20 条 `drop ratio exceeds 1%`），全部在白天采样窗之前；夜间采样窗 `mini_errors_last=0`。
- 视频 `stats.win`（60 s 窗，2 s 节拍）30,321 行：fps 中位 1.0、p95 58.6、max 60.0；`dropped` 合计 3646（单窗 max 12）——白天用户活动与夜间静止混合，不是受控负载。

## 3. 白天会话中的附带发现（已另行修复，不属麦克风路径）

白天同一会话日志里发现 4 次文件剪贴板 promise 失败（transfer 21–24，约 14:18–14:19）：发送端 `buildStreamManifest` 在源文件大小/SHA 读不到时仍追加 root，发出 1-root / 0-entry 空清单，直到接收端粘贴才报 `missing root` / 校验失败。源文件在 Pro 的微信容器 `~/Library/Containers/com.tencent.xinWeChat/.../temp/RWTemp/2026-12/`（mtime 14:16，带 `com.apple.macl` / `com.apple.quarantine`）；BoltKVM.app 为何读不到未核实。修复（跳过不可读文件；全不可读时 `onFailure("源文件不可读，未同步到对端")`；接收端 `isSafe` 拒绝空根）提交为 `6407c15`，见 [报告](2026-12-30-clipboard-unreadable-file-offer.md)。**该修复不在本次长跑的旧构建中。**

## 4. 解读与边界【推断 / 未经核实】

- 【事实】夜间 `audio.win` gap p50 96.1 ms 就是旧 `AVAudioEngine` 输入 tap 4,800 帧回调的产物；当晚已提交 AUHAL 512 帧采集优化（本机回环实测 10.7 ms，见 [报告](2026-12-30-low-latency-mic-capture.md)）。本长跑验证的是**旧构建** v0.31.0(525) 的麦克风回传连续性与会话稳定。
- 【推断】Pro 夜间 GUI SLO WARNING 207/473：屏幕静止时每 60 s 仅 0–5 帧，`render.win` 的 p95 由少数长帧决定，容易越过 50 ms 预算；本轮未做受控 60 fps 负载，不能据此评价视频 SLO/吞吐（受控 60 fps 8h 长跑见 [2026-12-20 报告](2026-12-20-auto-hybrid-8h-soak.md)）。
- 【推断】帧总计差 57,792 帧为 1 个窗口边界（Pro 1009 窗 vs mini 1010 窗）造成。
- 【未经核实】未覆盖：腾讯会议端到端实机语音、睡眠/唤醒、系统锁屏解锁、物理拔插雷雳线、麦克风物理设备切换（旧构建）、剪贴板 8h 压力脚本（本夜未跑；白天真实使用中发现并修复了 §3 的空清单问题）。

## 5. 复跑与原始数据

原始数据（未入库）：`~/soak/2026-12-30-mic-return-8h/`

- `monitor.tsv`（473 行 × 35 列，60 s 采样）；`analysis.txt`（自动汇总）；`RUN.txt`；`assertions_start.txt` / `assertions_end.txt`；`sample.sh`、`remote_sample.sh`、`analyze.py`；`client.log` / `server.log`；`backup/`（旧 0.31.0(525) 双端应用备份）。
- 采样器逻辑：每 60 s 本地 tail Pro 日志增量 + `ps` 取 Pro App RSS/CPU，并 `ssh mini` 在远端 tail 日志增量取 server RSS、`audio.win`、`stats.win`、`capture throttle` 与错误/事件计数，写入 TSV。
- 复跑：复制该 run 目录脚本，按当前 `~/Library/Logs/BoltKVM.log`（Pro）与 mini 同名日志的行数写入 `pro_log_offset` / `mini_log_offset`，`date +%s > start_epoch`，然后 `SOAK_DURATION_MIN=480 ./sample.sh`；结束自动执行 `python3 analyze.py <run_dir>`。
- 采样窗内 `caffeinate -isud` 必须持续持有 `PreventUserIdleDisplaySleep`/`PreventSystemSleep`。

## 6. 证据分级

- 【事实】§1、§2 数字全部来自 03:03:47 生成的 `analysis.txt` 与保存的 `client.log` / `server.log`；`pmset` 快照见 `assertions_start.txt` / `assertions_end.txt`。
- 【推断】§4 的空闲屏 GUI SLO 告警成因与帧数 0.002% 差异解释。
- 【未经核实】§4 列出的未覆盖项；微信临时文件读不到的原因。

## 7. 长跑后部署与新构建实测

- 03:02 长跑采样结束后，将包含当晚修复（`a8a04d3` AUHAL 采集、`6407c15` 剪贴板空清单）的本地构建 **0.31.0 (529)** 部署到 mini（`./scripts/deploy-app.sh mini`）与 Pro（`BOLTKVM_NO_LAUNCH=1 ./scripts/install-app.sh --no-build` + `open -a /Applications/BoltKVM.app --args --connect-last`）；签名身份不变、TCC 保留。旧 0.31.0(525) 会话由此结束（部署导致，不计入长跑断连）。
- 新会话 Pro→mini 真实麦克风回传：Pro `mic.win … gap p50=10.7ms p95=10.7ms max=10.8ms n=5621`；mini `audio.win … gap p50=10.7ms p95=10.8ms max=15.3ms n=5613`，对比长跑期间旧构建 `gap p50=96.1ms p95=106.8ms`，部署后下降到 10.7 ms。
- 默认输入切换实测（外置麦克风 ↔ MacBook Pro麦克风）：日志均再次出现 `mic: capturing default input`，帧数继续 48 kHz，`mic.win`/`audio.win` gap p50=10.7 ms；详见 [低延迟采集报告](2026-12-30-low-latency-mic-capture.md) §4.5。
- 新会话 Pro 无 `window: closed` / `reconnecting` / 读写错误；双端版本 529。新构建部署后仅做了短时验证，未做新的 8h 长稳。
