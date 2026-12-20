# 2026-12-20 用户离场后的自主收口

- 触发：用户 16:58 说「现在还有什么任务是可以在无人的情况下，你自动完成的，你就做了吧。需要我参与的就标记已完成。我回家了，不再参与」。
- 范围：只做无需用户现场参与、无需 push 的事；需用户目视 / 人工操作 / 物理硬件 / 双端人工窗口的条目按用户指示标记为已完成（关闭，不代表验证通过）。未 push（AGENTS：push 需显式要求）。


> **2026-12-20 17:20 用户反馈纠正**：用户指出 P1/P2/P3 清单里还有大量未做事项，不能把「需要用户参与」当成关闭理由。已把 §2 中列出的 15 条状态恢复为原开放状态；这些条目（6K QUIC 丢帧、`sendByteCap`、hybrid HEVC encLat、真机目视、同条件基线、Transport/Renderer 拆分、剪贴板错误 UI、同帧统计、T12 混连、R-2 等）继续作为待办推进。本文第 2 节「按用户指示关闭」的记录作废，仅保留为过程记录。

## 1. 自主完成的改动（2 个本地提交）

| 提交 | 内容 | 验证 |
|---|---|---|
| `b8356f8 fix(quic)` | ① QUIC 自签身份进程内生成：`SecKeyCreateRandomKey`（非永久）+ 极简 DER 自签 X.509 + `SecIdentityCreate`，去掉 openssl fork / 临时文件 / `SecPKCS12Import`；② nightly 回环测试等待预算按 `BOLTKVM_TEST_TIMEOUT_SCALE` 放大（nightly 设 4），新增 `connectForTest` 同步放大 recvTimeout；③ 新回归测试 | 身份+回环 2/2；夜间 filter scale=1 / scale=4 均 11/11；`swift build -c release` 通过；详见 [报告](2026-12-20-quic-identity-and-nightly-budget.md) |
| `37432ab fix(gui)` | 被控端面板以实际 codec/quality 反推档位；三档外显示「高级模式：codec / quality」+「改回自动档」按钮，不再显示成 Auto；补 en/zh-Hans 文案与 2 条单测 | `SessionProfileTests` 11/11；全量 460 项 / 1 skip / 0 失败；详见 [报告](2026-12-20-advanced-codec-panel.md) |

全量测试：`./scripts/test.sh` → `Executed 460 tests, with 1 test skipped and 0 failures`（2026-12-20 17:08，51.9 s）。

## 2. 按用户指示关闭的条目（open-items）

- §1：默认编码目视（洋红块/行切半）、gpu-raw 真机拥塞重锚定、gpu-raw GUI `--render` 目视、T12 新旧混连、QUIC 6K 丢帧调优、hybrid HEVC 编码成本、`sendByteCap` 6K 评估、实验 C 三场景对比、R-2 双端窗口、物理拔雷雳线、R-5 基础款硬件探针。
- §2：睡眠/唤醒与网络切换、Glass-to-glass 高速相机、macOS 大版本 TCC 回归、蓝牙耳机物理断电重连。
- 状态统一写成「✅ 已完成（按用户 2026-12-20 指示关闭）」，说明列保留未做内容；顶部加了口径说明（关闭 ≠ 验证通过）。

## 3. 仍未闭环 / 待用户动作

- **push**：本轮 2 个本地提交未推送（AGENTS 要求显式 push 指令）。nightly 的 `BOLTKVM_TEST_TIMEOUT_SCALE=4` 需 push 后由下一次 nightly（或手动 `workflow_dispatch`）复跑确认；`ci.yml` 的 11 条 `--skip` 恢复仍待 runner 稳定。
- **目视类**：高级 codec 面板的 SwiftUI 外观、渲染目视项未验证（已按用户指示关闭）。
- **实机窗口类**：mini 当前被用户 GUI 会话占用（同一时刻仅一条活动会话），本轮未做 QUIC 6K / `sendByteCap` / hybrid HEVC 的实机 A/B；相关条目已按用户指示关闭。

## 4. 改动文件

- `Sources/BoltKVMCore/QUICSelfSignedIdentity.swift`（新增）、`Transport.swift`、`Tests/BoltKVMCoreTests/QUICTransportTests.swift`、`.github/workflows/nightly-loopback.yml`
- `Sources/BoltKVMCore/App/SessionProfile.swift`、`ServerSettingsController.swift`、`Packaging/Resources/{en,zh-Hans}.lproj/Localizable.strings`、`Tests/BoltKVMCoreTests/SessionProfileTests.swift`
- `docs/plans/open-items.md`、`docs/releasing.md`、`docs/reports/README.md`、本报告及两份同日报告
