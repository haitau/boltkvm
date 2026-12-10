# 2026-12-10 下午会话交接：硬伤 1 大文件拆分全部完成

> 交接目的：承接 [2026-12-10-optimization-handoff.md](2026-12-10-optimization-handoff.md) 四项执行清单，本系列会话已完成 ①②③（硬伤 1 全部 5 个大文件外科式拆分收尾，零行为改动）。仅剩本地终端补跑一次 `./scripts/test.sh`（335 XCTest 全量复验）以及线下双端实验 C。

---

## 0. 已裁决边界（不得翻案）

- **硬伤 5：用户拍板「直接跳过，不再讨论」。** 维持 openssl 子进程 + QUICIdentityCache 现状。
- 硬伤 1 拆分原则：外科手术式、纯搬移零行为改动、**每个文件单独提交、单独验证**。
- 全程未 push（遵守仓库规则，push 必须用户显式要求）。

## 1. 已完成提交总览（`046fff9` → `80d8dd3`，共 18 个代码/阶段提交）

### 上半段（`046fff9` → `90467c5`，已在本地终端验证 `swift build -c release` + `./scripts/test.sh` 335 测试全绿）

| 提交 | 内容 |
|---|---|
| `046fff9` | fix(test)：修复 T12 分片 AEAD 用例计数器复用 bug，335 XCTest 全绿。 |
| `5e7640b` | docs(plan)：硬伤 5 用户拍板关闭。 |
| `9df931c`→`e71b4bb` | **Protocol.swift（~1,700 行）四分完毕并删原文件**：`WireFormat.swift`（493）、`Crypto.swift`（458）、`TCPConnection.swift`（471）、`NetworkInterfaces.swift`（252），`log()` 迁入 `Support.swift`。 |
| `f45a6ab`→`90467c5` | **Server.swift 4/5**：`Server+VideoOutput.swift`（247）、`Server+Audio.swift`（137）、`Server+Hybrid.swift`（236）、`Server+Input.swift`（170）。 |

### 下半段续作（`aadba65` → `80d8dd3`，每步均验证 `swift build --disable-sandbox -c release` + `selftest` + `cryptotest` 全绿）

| 提交 | 内容 |
|---|---|
| `aadba65` | **Server.swift（5/5）**：抽出 `Server+Session.swift`（195 行，心跳/时钟/命令/权限监控/断线），`Server.swift` 降至 **654 行**。 |
| `1bb6e86` | **Clipboard.swift（1/3）**：抽出 `ClipboardWireFormat.swift`（286 行，`PromiseFrame`/`IncomingPromise`/`FilePhase`/`ClipboardBundle`/`StreamManifest`）。 |
| `0b7f10a` | **Clipboard.swift（2/3）**：抽出 `Clipboard+StreamTransfer.swift`（396 行，文件与目录树流式收发与清单辅助）。 |
| `e010277` | **Clipboard.swift（3/3）**：抽出 `Clipboard+Pasteboard.swift`（166 行，粘贴等待、Promise 兑现与粘贴板写入），`Clipboard.swift` 降至 **454 行**。 |
| `5d90a93` | **App/ClientController.swift（1/3）**：抽出 `App/FullScreenHUDView.swift`（340 行，全屏 HUD 视图、悬停策略与触发条）。 |
| `93d663f` | **App/ClientController.swift（2/3）**：抽出 `App/ClientController+FullScreen.swift`（319 行，`ChromeLayout`/视频区布局/全屏切换与 HUD 调度；`fullScreenObservers` 与 `deinit` 保留主类）。 |
| `bd64519` | **App/ClientController.swift（3/3）**：抽出 `App/ClientController+Toolbar.swift`（194 行，工具栏与快捷键动作及 `NSToolbarDelegate`），`ClientController.swift` 降至 **470 行**。 |
| `4a649af` | **CLI.swift（1/3）**：抽出 `CLI+Diagnostics.swift`（443 行，`runInputProbe`/`runDoctor`/`runDisplays`/`runCryptoTest`/`runSelftest`/`runPattern`/`runClientRender`/`runClient`/`printUsage`/`runWatchdog`）。 |
| `49aaec5` | **CLI.swift（2/3）**：抽出 `CLI+ControlPlane.swift`（291 行，T6b 控制面类型 `HelperDisplayRequest`/`HelperServerControlContext`/`HelperDisplayRequestSerializer`/`SessionSlot` 与命令映射；`displayToRelease` 和 `installDisplayCleanup` 放宽为 `internal`）。 |
| `80d8dd3` | **CLI.swift（3/3）**：抽出 `CLI+ServerSession.swift`（221 行，`authenticateServerAsync`/`serveAcceptedSession`/`captureSize`/`allowsFallbackDisplay`），`CLI.swift` 降至 **477 行**。 |

## 2. 拆分后最终行数汇总

| 原大文件 | 拆分后主文件 | 抽出文件 |
|---|---|---|
| `Protocol.swift`（~1,700） | 已删除 | `WireFormat.swift`（493）、`Crypto.swift`（458）、`TCPConnection.swift`（471）、`NetworkInterfaces.swift`（252） |
| `Server.swift`（~1,591） | `Server.swift`（654） | `Server+VideoOutput.swift`（247）、`Server+Audio.swift`（137）、`Server+Hybrid.swift`（236）、`Server+Input.swift`（170）、`Server+Session.swift`（195） |
| `Clipboard.swift`（1,282） | `Clipboard.swift`（454） | `ClipboardWireFormat.swift`（286）、`Clipboard+StreamTransfer.swift`（396）、`Clipboard+Pasteboard.swift`（166） |
| `App/ClientController.swift`（1,303） | `App/ClientController.swift`（470） | `App/FullScreenHUDView.swift`（340）、`App/ClientController+FullScreen.swift`（319）、`App/ClientController+Toolbar.swift`（194） |
| `CLI.swift`（1,416） | `CLI.swift`（477） | `CLI+Diagnostics.swift`（443）、`CLI+ControlPlane.swift`（291）、`CLI+ServerSession.swift`（221） |

## 3. 验证状态与待办

- **已完成验证（沙盒内，每提交逐次通过，退出码 0）**：
  - `swift build --disable-sandbox -c release`（覆盖 `BoltKVMCore`、`BoltKVMApp`、`boltkvm` 全目标）
  - `.build/release/boltkvm selftest`（`SELFTEST OK`）
  - `.build/release/boltkvm cryptotest`（`cryptotest PASS`）
- **待本地终端补跑 1 次**：
  - 沙盒内无 `/Applications/Xcode.app` 访问权限（`Operation not permitted`），无法调用 Xcode 工具链运行 XCTest。请在本地终端执行 `./scripts/test.sh` 复验 335 个 XCTest 用例后再决定是否 `git push`。
- **拆分沉淀的技术规律**：
  1. Swift `extension` 不能声明实例存储属性或 `deinit`，但允许 `static var`；跨文件引用的 `private` 成员放宽为 `internal`（模块内可见，零行为变化）。
  2. 抽取/删行后必须核对文件首尾花括号匹配；严禁用 `grep … | tail -1 &&` 作为验证守卫。

## 4. 遗留事项（非本会话范围，等用户指示）

- post-merge hook 提示的 agent-toolkit 升级文件（`scripts/agent/`、`.agents/skills/agent-env-init`、`.gitignore`、`.githooks`）待 review 提交——未触碰。
- T12 双端 6K 实跑、新旧混连互操作、实验 C（需真人在场）——见 [2026-12-10-optimization-handoff.md](2026-12-10-optimization-handoff.md)。
