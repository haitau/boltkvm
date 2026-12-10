# 2026-12-10 下午会话交接：硬伤 1 拆分进行中（Server.swift 断在 5/5 前）

> 交接目的：上一份 [2026-12-10-optimization-handoff.md](2026-12-10-optimization-handoff.md) 交待的四项执行清单，本会话完成了 ①②，③（硬伤 1 拆分）推进到一半断在这里。本档供下一个 agent 直接续做。
> 前情摘要见上一份交接文档；本文只写增量。

---

## 0. 本会话已裁决的事项（不得翻案）

- **硬伤 5：用户拍板「直接跳过，不再讨论」。** 维持 openssl 子进程 + QUICIdentityCache 现状。后续会话不得再提任何替代方案。
- 硬伤 1 拆分原则（用户已认可）：外科手术式、纯搬移零行为改动、**每个文件单独提交、单独验证**（`swift build -c release` + `./scripts/test.sh` 335 测试全绿后才 commit）。
- 全程未 push（遵守仓库规则，push 必须用户显式要求）。

## 1. 本会话已完成（提交 046fff9 → 90467c5，共 8 个）

| 提交 | 内容 |
|---|---|
| `046fff9` | fix(test)：T12 分片 AEAD 用例自身 bug——destination 复写断言复用了 fresh-Data 往返已消耗计数器的同一解密端，恒报 authenticationFailure；改为独立 `dstDec` 解密端。首次全量 XCTest 复验后 335 测试全绿。 |
| `5e7640b` | docs(plan)：硬伤 5 用户拍板关闭（§3 标注）。 |
| `9df931c`→`e71b4bb` | **Protocol.swift（~1,700 行）四分完毕并删除原文件**：WireFormat.swift 493（帧头/包类型/SessionConfig/InputEvent/大端 packet()）、Crypto.swift 458（认证 + SessionCipher 全部含分片 AEAD）、TCPConnection.swift 471（SessionTransport 一致性/TCPConnection/TCPListener/tcpConnect）、NetworkInterfaces.swift 252（BindTarget/网卡枚举/resolveBindAddress）。`log()` 移入 Support.swift。 |
| `f45a6ab`→`90467c5` | **Server.swift 5 步拆分完成 4/5**：Server+VideoOutput.swift 247（onEncoded/extractParameterSets/reportLine）、Server+Audio.swift 137（handleAudio/takeClientAudioState/setClientAudioActive）、Server+Hybrid.swift 236（startRefineTimer/pumpLosslessRefine/sendTileChunks/handleHybridFrame/sendDirtyRectTiles）、Server+Input.swift 170（releaseInjectedInput/performRemote/修饰键状态机/inject）。 |

每次提交均验证：build 通过 + test.sh 335 测试 0 失败（1 skip 既有）。

### 拆分中沉淀的关键技术事实（后续拆分必读）

1. **Swift extension 不能有存储属性**——实例存储属性必须留在主类声明文件；跨文件引用的 `private` 成员放宽为 `internal`（模块内可见，零行为变化）；`private static let` 表格可以留在 extension 文件里。
2. **Server.swift 已放宽 internal 的成员**（拆 Clipboard/ClientController 时同样操作）：`lock`、`sendQueue`、`sendCap`、`sendByteCap`、`queuedBytes`、`forceKeyframe`、`inFlight`、`FeedStamp`、`feedTimes`、`captured/encoded/sent/dropped/bytes/keyframes`、`latencySum/latencyCount`、`pending`、`formatKey`、`closed`、`startTime`、`dirtyState`、`tilesSent/tilesDropped/tilesBytes`、`audioPackets/audioBytes`、`signalDisconnect`、audio 系列、`clientAudio*`、`localMute`、`dirtyEncoder/refineEncoder`、`lastPixelBuffer/frameGeneration/refineInFlight/refineTimer/refineTimerQueue`、`encodeWithVideoToolbox`、`displayBounds/inputCount/lastMousePoint/injectedFlags/heldModifiers/pressedKeys/injectLock/keyCount/scrollCount`。
3. **4/5 曾两度出错（已修复并 amend 进 `90467c5`）**：① sed 删行段误删类收尾 `}`；② 三个实例存储属性（heldModifiers/pressedKeys/injectLock）被抽进 extension 且 Server.swift 侧声明一并丢失 → `cannot find 'pressedKeys' in scope`。教训：**sed 抽取/删除后必须人工核对文件首尾结构；删除 extension 内声明前先确认主类侧声明仍在。**
4. **验证纪律**：不要用 `grep … | tail -1 && commit` 做守卫——管道退出码取 tail（恒 0），曾因此把编译错误提交进历史。必须直接检查 test.sh 退出码。

## 2. 断点：Server.swift 拆分 5/5（下一步从这里开始）

- Server.swift 现剩 842 行，最后一坨未抽：**Session/控制面函数**。
- 当前行号（2026-12-10 17:57 验证，动手前重新 grep 确认）：
  - `startHeartbeat()` 533
  - `shareableContentWithTimeout(seconds:)` 554
  - `startClockResponder()` 573
  - `handleCommand(_:)` 634
  - `takeKeyframeRequest()` 660
  - `startPermissionMonitor()` 674
  - `sendNotice(_:)` 698
  - `isDisconnected` 计算属性 ~704
  - `signalDisconnect()` 710
  - 段落基本连续（533–717），`stop()` 从 721 开始**不抽**。
- 操作步骤（沿用 4/5 的模式）：
  1. `{ echo 'import Foundation'; echo 'import ScreenCaptureKit'; sed -n '533,717p' Server.swift; } > Server+Session.swift`，文件骨架：`extension Server { … }`（注意核对首尾，收尾 `}` 必须成对）；
  2. `sed -i '' '533,717d' Server.swift`；
  3. `startHeartbeat` 等是 `private func` → 抽出后改 internal 或按需放宽 Server.swift 中被引用的 private 成员（`heartbeatTimer`、`activity`、`lockState`、`disconnectedFlag` 等大概率要放宽）；
  4. 编译 + `./scripts/test.sh`（**直接看退出码**）→ 提交 `chore(core): 拆分 Server.swift（5/5）——会话控制面抽出 Server+Session.swift`。

## 3. 未开始（按序）

1. **Clipboard.swift（1,282 行）**——尚未通读结构，先 grep `// MARK` 与 class/enum 边界定切分线，再走同样流程。
2. **App/ClientController.swift（1,303 行）**——GUI 控制器（Sources/BoltKVMCore/App/ClientController.swift），注意 App 目录文件可能涉及 @MainActor，拆分时保持主类声明完整。
3. **CLI.swift（1,416 行）**——子命令分发结构，可按子命令（server/client/keygen/doctor/watchdog 等）抽文件。
4. 收尾：全量验证 + 更新本文档与 [2026-12-10-optimization-handoff.md](2026-12-10-optimization-handoff.md) §6 第 3 项为「已完成」。

## 4. 本会话验证状态

- `swift build -c release`：通过（warning 均为拆分前既有：HostListController 未用变量、CLI Sendable 捕获等）。
- `./scripts/test.sh`：**335 tests, 1 skipped（既有）, 0 failures**（2026-12-10 17:57，HEAD=90467c5）。
- 工作区干净，无未提交改动。

## 5. 遗留事项（非本会话范围，等用户指示）

- post-merge hook 提示的 agent-toolkit 升级文件（`scripts/agent/`、`.agents/skills/agent-env-init`、`.gitignore`、`.githooks`）待 review 提交——不主动推进。
- T12 双端 6K 实跑、新旧混连互操作、实验 C（冻结需真人）——见上一份交接文档。
