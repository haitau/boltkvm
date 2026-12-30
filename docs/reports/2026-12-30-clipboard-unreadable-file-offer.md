# 2026-12-30 文件剪贴板：不可读源文件产生 1-root / 0-entry 空清单

## 1. 结论【事实】

- 2026-12-30 白天 v0.31.0 (525) 双端 GUI 会话（同一会话随后用于夜间麦克风回传长跑）日志中出现 **4 次文件 promise 失败**（transfer 21–24，约 14:18–14:19，连续 4 次复制/粘贴）。mini 端日志：

```text
clipboard: file promise 21 registered (1 root(s), 0 B)
clipboard: file promise received, 0 entr(y/ies), 0 B — bytes on paste
clipboard: requesting transfer 21 on paste
clipboard: staging /Users/<user>/Downloads/BoltKVM Clipboard/.incoming-<uuid> entries=0
clipboard: missing root d7fb5ad6723a6d847b667eb3f51a8301.jpg in staged transfer
clipboard: stream transfer failed verification; nothing pasted
clipboard: lazy fetch of transfer 21 failed or timed out
```

  22/23/24 同型（根文件名为 32 位 hash 的 `.jpg`）。Pro 端对应：

```text
clipboard: offered 0 entr(y/ies), 1 item(s), 0 B — bytes on paste
clipboard: stream transfer complete, 0 entr(y/ies), 0 B
```

- **根因**【事实】：`ClipboardSync.buildStreamManifest(urls:)` 对普通文件在 `leaf(url, root)` 返回 nil（`fileSize` 或 `fileHash` 读不到源文件）时仍无条件执行 `rootNames.append(root)` / `roots.append(url)`，于是生成 **1 个 root、0 个 entry、totalBytes=0** 的清单；`StreamManifest.isSafe` 只校验条目不越界/根名合法、不要求 root 被条目覆盖，发送端照常发出；接收端注册 0 条目 promise，用户粘贴时才在空 staging 上报 `missing root` 并校验失败。
- **源文件线索**【事实】：4 个根名在 Pro 的 `~/Library/Containers/com.tencent.xinWeChat/.../temp/RWTemp/2026-12/` 下找到（mtime 14:16，存在，当前 shell 可直接读取），带 `com.apple.macl` / `com.apple.quarantine` 扩展属性。BoltKVM.app 当时为何读不到这些文件【未经核实】（推测与跨 App 容器访问 / TCC 限制有关，未能以应用进程直接复现）；本次修复不改变系统权限。

## 2. 修复

- **发送端清单**（`Clipboard+StreamTransfer.swift` `buildStreamManifest`）：普通文件 `leaf` 失败时 `log("clipboard: skipped unreadable file <name>")` 并 `continue`，不再追加该 root；所有文件都不可读时返回 nil（不发空清单）。
- **发送端提示**（`sendStreamOffer`）：清单构建失败时记录 `clipboard: no readable file items; nothing offered` 并 `onFailure?("源文件不可读，未同步到对端")`（接到客户端状态行）；不再静默发送空 offer。
- **接收端校验**（`ClipboardWireFormat.swift` `StreamManifest.isSafe`）：每个声明的 root 必须至少被一个条目覆盖（root 自身或 `root/` 后代），否则拒绝。旧发送端或恶意对端的 1-root/0-entry 清单会在 offer 阶段被拒绝并 `sendFileAbort`，不再注册空 file promise。
- **测试**（`ClipboardTests.swift`）：新增 `testUnreadableFileIsNotOfferedAsEmptyManifest`（`chmod 000` 源文件旁放一个可读文件：仅不可读时返回 nil、混合时只含可读根；root 用户跳过）；`testStreamManifestSafety` 增加「声明 root 但无条目」必须被拒绝的断言。

## 3. 验证【事实】

```bash
swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build \
  --filter 'ClipboardTests|MicrophoneTests'
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build
```

```text
Build complete! (19.86秒)
clipboard: skipped unreadable file bad.txt
Executed 42 tests, with 1 test skipped and 0 failures (0 unexpected) in 19.502 (19.506) seconds
Executed 474 tests, with 3 tests skipped and 0 failures (0 unexpected) in 47.837 (47.869) seconds
```

（3 skip = 既有 `AudioDevicePlaybackTests` 硬件输出 2 项 + `MicrophoneTests` 硬件门控 1 项。）

## 4. 未验证 / 边界【未经核实】

- 新构建已随 2026-12-31 03:05 后的部署到双端（0.31.0 / 529）；**微信 → mini 文件粘贴未在新构建上复测**。若源文件确实受系统保护读不到，修复后会在**复制时**提示「源文件不可读，未同步到对端」（而不是虚挂 file promise、粘贴时才失败）；要真正跨容器传输仍需相应系统授权（完全磁盘访问 / App Data 等），本次未做也不建议默认开启。
- 旧发送端（v0.31.0 及以前）与新接收端的空根拒绝路径仅有单测/代码审查，未真机混连。
- 正常文件/目录/空目录流式传输仍由既有测试覆盖；文件剪贴板仍未纳入 8h 脚本（见 [2026-12-28 报告](2026-12-28-clipboard-media-soak.md) 的未覆盖项）。

## 5. 证据分级

- 【事实】§1 的双端日志、失败清单形状与源码路径；§3 的测试命令与输出。
- 【推断】微信临时目录中的 `.jpg` 因 `macl/quarantine` 或跨 App 容器 TCC 导致 BoltKVM.app 读取失败（未以应用进程复现）。
- 【未经核实】§4 列出的部署后实测、新旧混连与系统授权方案。
