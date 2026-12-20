# 2026-12-20 剪贴板失败接到客户端状态行（不再只写日志）

- 背景：open-items「剪贴板流传输失败等仍只写日志、无 UI 提示」。
- 结论：`ClipboardSync` 新增 `onFailure` 回调，在用户可感知的失败点触发；`ClientSession` 把它接到与服务器 `.notice` 共用的状态行（主线程、过期会话丢弃）；客户端日志前缀从 `server notice` 改为 `notice`。
- 未验证：GUI 状态行的实际渲染（无用户目视）；哪些提示会实际出现在真实使用中未逐条演练。

## 改动

- `Clipboard.swift`：`var onFailure: ((String) -> Void)?`；在以下失败点回调：
  - 文件结束帧/文件发送失败、Offer 发送失败、文件 Offer 发送失败；
  - 条目超 `maxItemBytes` 上限未发送、文件夹清单未通过安全校验；
  - 收到 malformed offer / malformed promise data、promise 数据越界或超出声明大小；
  - 粘贴懒拉取超时/失败、文件传输校验失败、对方中止、源文件不可读、文件清单未通过校验、流传输失败。
- `Clipboard+Pasteboard.swift`、`Clipboard+StreamTransfer.swift`：同上回调。
- `ClientSession.swift`：`link.onClipboardCreated` 里设置 `sync.onFailure`，主线程 `isCurrent(gen)` 守卫后调用 `onNotice?("剪贴板：" + message)`（与服务器 notice 同一状态行通道）。
- `ClientController.swift`：状态行注释同步；日志 `server notice:` → `notice:`（本地剪贴板提示也会走这里）。
- `ClipboardTests.swift`：新增 `testClipboardFailureCallbackFiresOnMalformedOffer`（malformed offer → onFailure 收到文案）。

## 验证【事实】

| 命令 | 结果 |
|---|---|
| `./scripts/test.sh --filter testClipboardFailureCallbackFiresOnMalformedOffer` | 1/1 通过 |
| `swift build -c release` | Build complete（16.1 s） |
| `./scripts/test.sh` | Executed 462 tests, with 1 test skipped and 0 failures（48.5 s） |
