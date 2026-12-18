# 2026-12-18 VideoEncodingPipeline 抽取评审与收尾

- 评审对象：HEAD `27fdb5b` 之上的工作树未提交改动（前序 agent 的「全面审核 / 修正 / 优化」）。
- 方法：通读 diff 与调用点；`swift build -c release`；`swift build --build-tests`；`./scripts/test.sh`；`selftest` / `cryptotest`。
- 结论：【事实】方向正确（策略对象 + 贴片重锚定护栏），但**交付状态不完整**：测试目标编译不过、提取有遗漏、协议默认实现与「不能静默漏 hook」的目标相矛盾。已在本轮收尾修复并复跑。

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
- 原两个 GpuRaw admission 用例改为新 API 后保留原语义（非 0 未知 pts 不得兜底结案唯一信箱；`pts==0` 仅在唯一存留时兜底）。

## 3. 复跑验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build -c release` | Build complete（14.27s，无新增 warning） |
| `swift build --build-tests`（收尾前） | 失败：`type 'Server' has no member 'GpuRawEncodeBox'` / `'gpuRawEncodeBoxes'`（`GpuRawServerTests.swift`） |
| `./scripts/test.sh`（收尾后） | `Executed 445 tests, with 1 test skipped and 0 failures`（53.188s） |
| `.build/release/boltkvm selftest` | `SELFTEST OK` |
| `.build/release/boltkvm cryptotest` | `PASS`（2000 frames，6 + 8 tamper cases） |

## 4. 仍未验证 / 建议

- 本轮**没有**真机/双机验证：`partitionTiles`、`forceVideoMode` 等只有纯函数/无头单测；`2026-12-16` 长验的 p95 14.5 ms 是改动前数据，不能当作本轮之后的测量。合入默认路径前建议跑 10 分钟双机冒烟。
- nightly 工作流目前只是仓库里的定义；不 push 则 CI 的 9 项仍是盲区。
- `VideoPipelineStatsSnapshot` 仍是全策略字段并集 + 字符串 detail，规模小可接受；若策略继续增加，可换成每策略自有快照类型。
- 权限监控 timer 的 `permissionMonitorTimer` 读写未加锁（与既有 `heartbeatTimer` 同风格）；如需严格并发可统一收口。
