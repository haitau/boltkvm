# 2026-12-20 被控端面板：高级 codec 不再显示成「自动」

- 背景：open-items「高级 codec（gpu-raw 等）仍要 `defaults write`，面板对高级 codec 显示成 `Auto` 有误导」。
- 结论：面板以实际生效的 codec/quality 反推档位；三档之外显示「高级模式：codec / quality」+「改回自动档」按钮，不再把 gpu-raw/hevc 等显示成 Auto。
- 未验证：SwiftUI 面板的目视外观（无用户参与；只有编译 + 单元测试覆盖状态口径）。

## 根因

`ServerSettingsModel.reload()` 先看 `Prefs.serverSessionProfile`（上次选的档位），否则
`SessionProfileResolver.profile(codec:quality:) ?? .auto`——三档之外组合（如
`gpu-raw / pixel`）落回 `.auto`，Picker 于是显示「自动」，与 helper 实际运行的 codec
不符；若 `defaults write` 改了 codec 但旧 `serverSessionProfile` 还在，也会显示成旧档位。

## 改动

- `SessionProfile.swift`：新增 `SessionProfileResolver.display(codec:quality:) -> (profile, advancedLabel)`；
  三档之外返回 `advancedLabel = "codec / quality"`。
- `ServerSettingsController.swift`：
  - `ServerSettingsModel.reload()` 改为以实际 codec/quality 为准反推（不再信可能过期的
    `serverSessionProfile`），设置 `advancedCodecLabel`。
  - 新增 `resetToAutoProfile()`（显式点击才覆盖 codec/quality 为 auto-hybrid-prores + pixel）；
    `profileChanged()` 清空 `advancedCodecLabel`。
  - 面板：`advancedCodecLabel != nil` 时显示「高级模式：…」+「改回自动档」按钮，否则显示
    原三档 Picker 与档位说明；说明文案随之切换。
- `Packaging/Resources/{en,zh-Hans}.lproj/Localizable.strings`：新增
  `server.panel.profile.advanced` / `.advanced.detail` / `.reset` 三条。
- `SessionProfileTests`：新增 `testDisplayDoesNotPretendAdvancedCodecIsAuto`、
  `testModelShowsAdvancedCodecInsteadOfAutoAndCanReset`（含「过期 serverSessionProfile 不盖过实际 codec」）。

## 验证【事实】

| 命令 | 结果 |
|---|---|
| `./scripts/test.sh --filter SessionProfileTests` | Executed 11 tests, 0 failures |
| `./scripts/test.sh` | Executed 460 tests, with 1 test skipped and 0 failures（51.9 s） |
| `swift build -c release` | Build complete（15.5 s） |

**未验证**：面板在屏幕上的实际渲染（未打开 GUI 目视）；只验证了编译与状态口径单测。
