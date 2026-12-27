# 2026-12-27 剪贴板双向同步卡死：根因、修复与验证

- 背景：用户实报长时间运行后出现「一边复制、另一边粘贴不到」，2026-12-27 登记为 `open-items` 开放项。
- 结论【事实】：发现并修复三个相互独立的剪贴板缺陷/加固点；修复后双端 0.30.1 (506) 真机 12/12 冒烟通过，**8 小时长跑 481 轮 / 5772 项检查全部通过（0 失败）**、当前会话 0 断开。

## 1. 修复前真机复现（0.30.1 / 494）

环境：主控端 macOS 27.2.1（26B131）arm64 + 被控端同版本；两端 BoltKVM 0.30.1 (494)，默认编码 `auto-hybrid-prores`，会话已连接，主控端 `client.lockOnDisconnect=0`。通过 SSH 在两端执行 `pbcopy` / `pbpaste` 驱动系统粘贴板，使用唯一测试标记 X、Y（不读取用户内容）：

| 步骤 | 操作 | 期望 | 实际 |
|---|---|---|---|
| 1 | 被控端复制 X，主控端粘贴 | 主控端为 X | ✅ 250 ms 内为 X |
| 2 | 主控端复制 Y，被控端粘贴 | 被控端为 Y | ✅ 250 ms 内为 Y |
| 3 | 被控端再次复制 X，主控端粘贴 | 主控端为 X | ❌ 主控端仍为 Y |
| 4 | 主控端再次复制 Y，被控端粘贴 | 被控端为 Y | ❌ 被控端仍为 X |

两端 `~/Library/Logs/BoltKVM.log` 在该序列期间均无新 offer / applied 记录、无失败日志：属于静默丢弃。此后只有复制第三种内容或重连才会恢复。

原始结果片段：

```text
step1: OK after 250ms
step2: OK after 250ms
step3 pro paste = 'BOLTKVM-CLIP-Y-…'   # 期望 X
step3 mini paste = 'BOLTKVM-CLIP-X-…'
step4 mini paste = 'BOLTKVM-CLIP-X-…'  # 期望 Y
step4 pro paste = 'BOLTKVM-CLIP-Y-…'
```

## 2. 根因

### 2.1 失效的内容指纹闸门【事实】

`ClipboardSync` 用两个内容指纹闸门做去重：

- `lastSentHash`：发送侧 `sendItemPromise` 只要内容指纹等于它（或等于 `lastAppliedHash`）就静默不发送；
- `lastAppliedHash`：接收侧 `applyOffer` 只要内容指纹等于它就静默丢弃 Offer。

两个值都只在对端写入或发送时更新，**本机剪贴板被新复制替换后不会失效**。于是：

1. 主控端收到被控端的 X 后 `lastAppliedHash=X`；随后本机复制 Y 不会清掉它。
2. 被控端再复制 X 时，主控端仍以「和上次对端写入相同」为由丢弃新的 X。
3. 该次 offer 被丢弃后，主控端的 `lastSentHash` 仍停在 Y；主控端再次复制 Y 又被发送侧跳过。
4. 两端各自停在 Y / X，双向卡死。

反回声本身已有 `io.github.boltkvm.peer-origin` 标记与 `changeCount` 防自读，内容指纹不应再跨本机复制周期复用。

### 2.2 同一大条目/文件连续复制时的 promise 断链【事实】

发送端每次复制都会用新 `transferID` 替换旧的 `promisedItems`；接收端若因粘贴板内容未变而丢掉重复 Offer，粘贴板占位项仍指向旧 ID，首次粘贴会请求已失效的旧 ID → cancel / 超时。该问题在真机长跑前的脚本审查与自动测试中确认。

### 2.3 粘贴板瞬时态被轮询游标吞掉【事实 + 推断】

- 0.30.1 (504) 的第一轮 8 小时验证在运行到第 104 轮时出现 **1 次**失败（166 轮累计 1980 通过 / 1 失败）：主控端复制 300 KiB 文本 → 被控端粘贴，25 s 超时仍为上一值（77 B）。主控端日志中该轮**完全没有发出这次 Offer**（只有随后同轮的 Big3a/Big3b Offer），网络、时间同步与下一轮同方向传输均正常。
- 0.30.1 (506) 增加诊断后，8 小时长跑期间主控端记录 6 次、被控端记录 5 次：
  `clipboard: pasteboard change had no supported payload (changeCount=…); will retry`。
  【事实】这证明分步写入/清空粘贴板的瞬时无载荷状态在真实运行中确实会出现，且新逻辑的「不推进游标、下一拍重读」将其吸收，全程 0 失败。
- 【推断】504 那次漏发与该竞争机制吻合：旧实现一读到 `changeCount` 变化就先推进 `lastChangeCount`，随后在分步写入的中间态读到空载荷而返回；最终内容可见时若没有第二次计数变化，该次复制就被永久漏掉。由于当时未记录逐毫秒时间戳，不能逐条证明 504 失败即此路径，但机制与诊断证据一致。

## 3. 修复

### 3.1 失效的指纹闸门（提交 `24a3eaa`）

- `Sources/BoltKVMCore/Clipboard.swift`：
  - `poll()` 检测到本机新内容（非 origin / 非自身写入）即清空对端写入指纹，并始终上报；
  - `sendItemPromise` 删除 `lastSentHash` / `lastAppliedHash` 发送拦截；
- `Sources/BoltKVMCore/Clipboard+Pasteboard.swift`：
  - 接收侧重复 Offer 去重改为「内容指纹相同 **且** 粘贴板 `changeCount` 仍等于上次对端写入时的计数」才跳过；本机只要复制过别的内容就重新应用。
- 回归用例：`testSamePeerContentReappliesAfterLocalCopyAndLocalCopyIsReoffered`（复现步骤 3、4）。

### 3.2 重复 Offer 的 promise 重绑定（提交 `c2638b4`）

- 接收侧收到重复 Offer 时保留粘贴板内容不动，但把 `dataProviderItems` / `fileProviderItems` 重绑到新 `transferID`，重建 `pendingDataPromises`，清理旧完成缓存与旧文件流；
- 替换粘贴板内容或本机复制后清理 provider 映射，避免 `ObjectIdentifier` 复用误命中。
- 回归用例：
  - `testDuplicatePromisedOfferRebindsLazyFetchToNewTransferID`
  - `testDuplicateStreamOfferRebindsFileProviderToNewTransferID`

### 3.3 轮询游标与诊断（提交 `2f1e947`）

- `poll()` 只在**有意跳过**（origin 标记、Universal Clipboard、concealed/transient、已在收件箱内的文件）时推进 `lastChangeCount`；
- 文本/图片条目为空时不推进游标并记录一次日志，下一拍重读；完整读取后再次核对 `changeCount` 未变才消费；
- 增加诊断日志：发送中延后本地复制、空载荷瞬时态、读取期间计数变化、并发 send pump；
- 回归用例：`testPollRetainsCursorWhenPasteboardHasNoSupportedPayload`。

### 3.4 配套改动

- `--connect-last` 启动参数（提交 `f31e976`）：无人值守部署/重启后，GUI 客户端恢复上次选中的已保存主机并连接一次；不传参数时行为不变。
- `scripts/clipboard-soak.sh`（提交 `60a20e8`，修复循环条件 `b706668`，新增大条目连续复制用例 `befa66c`）：通过 SSH 在两端跑 `pbcopy` / `pbpaste` 的剪贴板回归/长跑脚本，只记录长度与 SHA-256，不落剪贴板内容。

## 4. 验证【事实】

### 4.1 构建与自动测试（0.30.1 / 506）

```bash
swift build -c release
./scripts/test.sh
```

```text
Build complete!
Executed 468 tests, with 1 test skipped and 0 failures (0 unexpected) in 52.689 (52.722) seconds
```

### 4.2 真机冒烟（0.30.1 / 506，GUI 客户端 ↔ 被控端 App）

部署：`scripts/deploy-app.sh` 到被控端释放 506；主控端 `scripts/install-app.sh --no-build` 后以 `open -a BoltKVM --args --connect-last` 恢复会话。签名身份未变，TCC 授权保留。

```bash
./scripts/clipboard-soak.sh --peer <SSH主机> --iterations 1 --interval 1
```

```text
iter=1 peer copy A -> local                       ok
iter=1 local copy B -> peer                       ok
iter=1 peer re-copy A -> local                    ok
iter=1 local re-copy B -> peer                    ok
iter=1 local copy C -> peer                       ok
iter=1 peer copy D -> local                       ok
iter=1 local re-copy C -> peer                    ok
iter=1 peer re-copy D -> local                    ok
iter=1 local copy big promise -> peer             ok   (300 KiB)
iter=1 peer copy big promise -> local             ok   (300 KiB)
iter=1 local big twice before peer paste          ok   (300 KiB, 连续复制两次后首次粘贴)
iter=1 peer big twice before local paste          ok   (300 KiB, 连续复制两次后首次粘贴)
pass=12 fail=0 total=12
```

- 步骤 3/4 是修复前失败的原序列；本轮均通过。
- 300 KiB 文本（>256 KiB，promise 懒拉取）双向传输与「连续复制两次后再首次粘贴」均通过。

### 4.3 8 小时长跑（0.30.1 / 506）

```bash
./scripts/clipboard-soak.sh --peer <SSH主机> --interval 60 --minutes 480
```

- 运行时间（UTC）：`2026-12-27T13:26:49Z` → `2026-12-27T21:27:00Z`（约 8 小时 0 分 11 秒），双端均为 0.30.1 (506)。
- 每轮 12 项：8 个文本方向/重复值 + 双向 300 KiB promise + 双向 300 KiB 连续复制两次后首次粘贴。
- 原始汇总：

```text
finished_utc=2026-12-27T21:27:00Z
iterations=481
pass=5772
fail=0
total=5772
first_failure=none
```

- 本次长跑期间当前会话日志 `window: closed by user` / `session: … reconnecting` / `client disconnected` 计数为 **0**；长跑结束时两端进程与虚拟屏会话保持在线，GUI 保持连接。
- 本次长跑期间诊断日志：主控端 6 次、被控端 5 次空载荷瞬时态被重试吸收（合计 11 次）；未出现 `send pump overlap` 或 `"pasteboard changed while reading"` 日志。
- 对照：0.30.1 (504) 在同样脚本（无空载荷重试）下 166 轮累计 1 次失败，即上文 2.3 所述。

## 5. 未覆盖 / 后续【未经核实】

- 本次 8 小时长跑覆盖的是文本（小文本与大文本 promise）；图片、文件的真机新版本长跑未包含在脚本中（重复文件 Offer 重绑定由单元测试覆盖）。
- 未复测与旧版本对端的兼容（本次两端均为 0.30.1 (506)）。
- 未覆盖睡眠/唤醒、网络中断重连期间的剪贴板行为。
- 用户原会话日志未包含可回溯的剪贴板内容，无法逐条证明当时发生的就是本条序列；本次是确定性复现、机制修复与长跑验证，不能排除其它长跑触发条件。
- 并发 send pump 的 `overlap` 诊断日志在本次 8 小时运行中未出现；其队列化（若未来出现）仍属未实现事项。
