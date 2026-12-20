# 2026-12-20 Transport / Renderer 模块拆分（纯搬移，行为不变）

- 背景：open-items 的「P3 — 工程 / 体验」：`Transport.swift`（1468 行）与 `Renderer.swift`（1451 行）过大，评审建议拆分（「重构」与「行为修复」分开提交）。
- 做法：只按类型边界搬移到同模块新文件，不改逻辑；编译器可见性最小调整（`QUICTransport.init(engine:)` `fileprivate` → 内部）。

## 文件变化

| 旧 | 新 |
|---|---|
| `Transport.swift` 1468 行（StreamClass/SessionTransport/LegacyTCPTransport/QUICTransport + QUICEngine + QUICListener） | `Transport.swift` 295 行（抽象 + LegacyTCPTransport + QUICTransport 门面）；`QUICEngine.swift` 993 行（QUICEngine + AdoptGate + ConnectAwaiter 等）；`QUICListener.swift` 188 行（QUICListener） |
| `Renderer.swift` 1451 行（DisplayModeSwitcher/ColorParams/ViewParams/RawTileBlitUploader/TilePatchBlitUploader + Renderer + RenderSession） | `Renderer.swift` 1044 行（Renderer）；`RendererUploaders.swift` 313 行（DisplayModeSwitcher/ColorParams/ViewParams/两个 uploader）；`RenderSession.swift` 105 行（RenderSession） |

- 无行为改动：没有改任何函数体、常量或调用顺序；只有 `QUICTransport.init(engine:)` 从 `fileprivate` 变 `internal`（跨文件调用需要）。
- 同模块同 target，无需改 `Package.swift`。

## 验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build` | Build complete（18.0 s） |
| `swift build -c release` | Build complete（16.0 s） |
| `./scripts/test.sh` | Executed 462 tests, with 1 test skipped and 0 failures（48.7 s） |

- 纯重构：单测覆盖与拆分前一致（462 / 1 skip / 0 fail）；未做真机复跑（编译 + 全量单测足够证明搬移等价）。
