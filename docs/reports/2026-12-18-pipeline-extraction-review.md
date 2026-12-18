# 2026-12-18 VideoEncodingPipeline 抽取评审与收尾

- 评审对象：HEAD `27fdb5b` 之上的工作树未提交改动（前序 agent 的「全面审核 / 修正 / 优化」）。
- 方法：通读 diff 与调用点；`swift build -c release`；`swift build --build-tests`；`./scripts/test.sh`；`selftest` / `cryptotest`。
- 结论：【事实】方向正确（策略对象 + 贴片重锚定护栏），但**交付状态不完整**：测试目标编译不过、提取有遗漏、协议默认实现与「不能静默漏 hook」的目标相矛盾。已在本轮收尾修复并复跑。
- 补记（同日）：新增贴片溢出→重锚定→重入 tiles 的无头全链回归（`7bc3ad6`），并完成默认路径双机 10 分钟冒烟；见 §2–§4。

## 1. 发现的问题

| 级别 | 位置 | 问题 | 处理 |
|---|---|---|---|
| P1 | `Tests/BoltKVMCoreTests/GpuRawServerTests.swift` | 重构删除了 `Server.GpuRawEncodeBox` 与 `Server.gpuRawEncodeBoxes`，但两个回归用例仍引用它们。`swift build --build-tests` 直接报错，`./scripts/test.sh` 无法运行 —— 说明该轮重构未在全量测试上收尾 | 测试改为直接访问 `GpuProResAdmissionGate`（`gate.boxes` / `EncodeBox`） |
| P1 | `Server+Hybrid.swift` `sendTileChunks`、`Server+AutoHybridProRes.swift` `enqueueAutoTileChunks` | 提取不彻底：统计仍经 `Server.tilesSent/tilesBytes/tilesDropped` 这类按运行时类型分派的兼容属性写入；对不匹配的 codec 会静默无效，正是本次抽取想消灭的「漏一条路径」风险 | 两个发送函数显式接收当前 pipeline，写 `pipe.*` 计数器 |
| P2 | `VideoEncodingPipeline.swift` | 协议扩展为全部 hook 提供默认空实现，新增策略可静默继承 no-op，与「新增编码模式不能静默漏掉生命周期/重锚定护栏」的注释相矛盾 | 删除默认实现；4 个 pipeline 逐一显式实现每个 hook |
| P2 | 三个 `Server+*.swift` | 约 20 个**仅测试使用**的转发属性留在生产 `Server` 扩展里（约 80 行） | 移到测试目标 `ServerPipelineTestAccessors.swift`，生产代码不再暴露 |
| P3 | `Renderer.swift` | `pendingTileMicros` / `pendingRawTileMicros` 在条目自带时间戳后只被维护、从不读取 | 删除死字段与全部赋值 |
| P3 | `App/ServerAppController.swift` | `pushRuntimeSettings()` 无任何调用者且改为恒返回 `false` | 删除 |
| P3 | 整体 | 机械重构与行为修复混在同一个未提交 diff 中，难以独立审查/回滚 | 未拆分；建议后续同类工作按「重构（无行为变化）+ 行为修复」分提交 |

行为修复中已验证合理、予以保留的项：

- `Renderer.partitionTiles` + `onTileOverflow → requestKeyframe`：在途整帧分区护栏补齐到 LZ4 贴片路径，且贴片队列溢出会限流重锚定（`auto-hybrid-prores` 没有 refine timer，此前丢块会永久缺块）。
- hybrid 收到 `requestKeyframe` 时 `forceVideoMode()` 退出 `.tiles`，下一帧由视频编码器消费 `forceKeyframe`；`onEncoded` 的丢帧重锚定改用 `videoSubCodecIsHEVC`，覆盖 `hybrid444`。
- gpu-raw 的 in-flight ProRes 排空超时分支补 `feedTimes.removeValue`（修延迟采样泄漏）。
- 权限监控由 `Thread.sleep` 轮询改为 `DispatchSourceTimer`，`stop()` 取消。
- `FrameBufferPool.deinit` 释放 idle 缓冲；控制面 UDS 连通后以 UDS 事件为唯一状态来源（覆盖了 `ingest` 的全部分支）；音频/剪贴板开关明确为 restart-only。
- `.github/workflows/nightly-loopback.yml`：把 CI `--skip` 的 9 个真实回环/真 socket 用例每日低峰 + 手动复跑（仅默认分支生效，**需 push 后才有意义**）。
- 文档同步（README / AGENTS / known-limitations / open-items / ADR 索引 / releasing）。

## 2. 本轮新增的回归

- `VideoEncodingPipelineContractTests`：对全部 6 个 `VideoCodec` 钉住「codec → pipeline 类型 / `inFlight` 预算 / `sendByteCap` / BGRA 色彩模式强制 / `requestKeyframe` 委托」；新增 codec 时该测试必须显式补齐。
- `HybridReanchorChainTests`（无头全链，`7bc3ad6`）：用生产 `Renderer.trimRawTileQueue` 制造 33 批 > 32 批上限的溢出 → `VideoDecoder.noteRawTileOverflow`（含 300 ms 限流）→ `onRequestKeyframe` 发线上同一个 `RemoteAction.requestKeyframe` 字节 → `Server.handleCommand` 退出 tiles / armed `forceKeyframe` → `handleHybridFrame` 走真实状态机 + 真实 ProRes VideoToolbox 编码，断言 `forceKeyframe` 被消费、`.frame` 带 key 标志、静默保持后重入 `.tiles` 并恢复 `.tileFrame`。不构造 `MTKView` / `NSWindow` / 虚拟屏。反向验证：临时去掉 `forceVideoMode()` 后该用例 4 处断言失败。
- 原两个 GpuRaw admission 用例改为新 API 后保留原语义（非 0 未知 pts 不得兜底结案唯一信箱；`pts==0` 仅在唯一存留时兜底）。

## 3. 复跑验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build -c release` | Build complete（14.27s，无新增 warning） |
| `swift build --build-tests`（收尾前） | 失败：`type 'Server' has no member 'GpuRawEncodeBox'` / `'gpuRawEncodeBoxes'`（`GpuRawServerTests.swift`） |
| `./scripts/test.sh`（收尾后） | `Executed 445 tests, with 1 test skipped and 0 failures`（53.188s） |
| `./scripts/test.sh`（新增全链用例后） | `Executed 446 tests, with 1 test skipped and 0 failures`（54.451s） |
| `./scripts/test.sh --filter 'HybridReanchorChainTests'` | 1 test passed（0.50s）；去掉 `forceVideoMode()` 的反向验证在 4 处断言失败 |
| `.build/release/boltkvm selftest` | `SELFTEST OK` |
| `.build/release/boltkvm cryptotest` | `PASS`（2000 frames，6 + 8 tamper cases） |

### 双机 10 分钟冒烟【事实】

- 环境：主控 MacBook Pro（`shawn-pro`）+ 被控 Mac mini（`shawn-mini`），雷雳桥 `bridge0`（10.0.20.1 ↔ 10.0.20.2），两端 macOS 27.2.1。
- 版本：两端均部署 **0.30.1 (463)**（`7bc3ad6`，含本轮全部修复 + 全链用例）。
- 配置：mini 默认 `auto-hybrid-prores` + TCP；mini 虚拟屏上运行 `boltkvm-server pattern /private/tmp/pattern.png 700`（动态 384px 红点）；主控 CLI `boltkvm client --host 10.0.20.2 --port 7474 --transport tcp --render --input --reconnect --seconds 600 --request-size 3008x1692 --request-quality 1`。11:07:09 → 11:17:11，600.65s。
- 结果（client）：35,930 帧，**59.8 fps**，p50 **29.8 ms** / p95 **31.5 ms** / max 102.8 ms，**SLO 10/10（100%）**，0 重连；手动 3 点采样的 client RSS 188–193 MB。
- 结果（server 最后一条 stats）：captured 35,989、sent 35,982、encLat **9.71 ms**、`tiles=35980 sent/1 dropped`、`autoProRes=2 anchor=1`、`autoFallback=pct:0,bytes:0,lz4:1,queue:0`。运行期 tiles 0 丢；唯一的 encode-time 回退（`tiles=48 bytes=59992 lz4=8529us`）后下一帧恢复。
- 告警：客户端 1 条 `decode latency P95 131.8ms` —— 来自 2 个整帧（`decoded=2`），tile 路不经 VT 解码（`tiles=36021 applied`），是样本口径噪声；服务端 `dropped=5` / `tiles dropped=1` / `drop ratio exceeds 1%` 与 `tile enqueue congested` 均出现在 `session: client disconnected` 之后（关停竞态，不是运行期丢帧）。
- 说明：10 分钟冒烟期间**没有自然触发**贴片队列溢出→`requestKeyframe`（动态量不足）；该段由上面的无头全链用例覆盖。也未覆盖 hybrid444/hybridProRes/gpu-raw 与 GUI `--render` 目视。
- 原始日志：主控 `~/soak/2026-12-18-pipeline-smoke/`（client.log / monitor.tsv / install-local.log / deploy-mini.log），被控端本次窗口 `/tmp/smoke-window.log`（均未入库）。

## 4. 仍未验证 / 建议

- 上述剩余风险（6K QUIC 丢帧、`sendByteCap` 6K 适配、GUI `--render` 目视、8h 完整窗口）已登记为 [open-items §1.1](../plans/open-items.md) 的「下一批待实现」。
- 已做默认路径（auto-hybrid-prores + TCP）双机 10 分钟冒烟（§3）；仍未真机验证：hybrid444 / hybridProRes 的 `forceVideoMode` 路径、gpu-raw、GUI `--render` 窗口目视与 8 小时窗口。`2026-12-16` 长验的 p95 14.5 ms 仍是改动前数据。
- 贴片队列溢出在 10 分钟冒烟中未自然触发；该链路目前由 `HybridReanchorChainTests` 无头覆盖。
- nightly 工作流目前只是仓库里的定义；不 push 则 CI 的 9 项仍是盲区。
- `VideoPipelineStatsSnapshot` 仍是全策略字段并集 + 字符串 detail，规模小可接受；若策略继续增加，可换成每策略自有快照类型。
- 权限监控 timer 的 `permissionMonitorTimer` 读写未加锁（与既有 `heartbeatTimer` 同风格）；如需严格并发可统一收口。
