# AGENTS.md

在本仓库里工作的 agent（以及人类贡献者）的约定。文档写作规范见 [docs/README.md](docs/README.md)。

## 核心模块地图

| 路径 | 职责 |
|---|---|
| `Sources/CVirtualDisplay/` | Objective-C 私有 `CGVirtualDisplay` 封装（提取自 `vdscreen` MIT），负责 HiDPI 虚拟屏创建、模式核验与失效回调 |
| `Sources/BoltKVMCore/WireFormat.swift` · `Crypto.swift` · `FrameBufferPool.swift` | 20 字节大端帧头、协议枚举（只追加）、X25519/HKDF/AES-256-GCM 与 T12 256 KiB 分片 AEAD、池化接收缓冲 |
| `Sources/BoltKVMCore/TCPConnection.swift` · `Transport.swift` | `SessionTransport` 抽象、`LegacyTCPTransport`（`writev` 零拷贝 + `activeIO` 关 fd 防竞态）与 macOS 26+ 四流 `QUICTransport` |
| `Sources/BoltKVMCore/Server*.swift` · `VideoEncodingPipeline.swift` · `GpuDirtyTileDiffer.swift` · `DirtyRectCodec.swift` | ScreenCaptureKit 采集、VideoToolbox 编码、`VideoEncodingPipeline` 策略对象（PureVideo / SCDirtyRectHybrid / GpuRaw / AutoHybridProRes）、音频/输入注入与会话控制面 |
| `Sources/BoltKVMCore/Client*.swift` · `SessionPump.swift` · `Renderer.swift` | 客户端建连、收包泵、`VideoDecoder`（`CFDataGetBytePtr` 零拷贝）与 Metal `Renderer`（持久 `baseTexture` + `RawTileBlitUploader`） |
| `Sources/BoltKVMCore/HelperIPC.swift` · `CLI+ControlPlane.swift` · `App/` | 双进程 UDS NDJSON JSON-RPC 控制面、SwiftUI 设置/主机管理面板与菜单栏生命周期 |
| `Sources/BoltKVMCore/Clipboard*.swift` · `CursorSync.swift` · `Input*.swift` | Promise 懒拉取剪贴板与流式文件传输、硬件光标同步、窗口输入捕获与 Unicode committed-text 注入 |
| `Tests/BoltKVMCoreTests/` | 单元测试与无头回归测试套件（36+ 文件，440+ 用例） |

## 架构与测试红线

1. **严禁虚拟屏原地 mode-switch**：`2026-12-07` 压测在 macOS 27.2.1 触发 WindowServer wedge 与整机内核 panic（见 `docs/reports/2026-12-07-vd-modeswitch-panic.md`）。分辨率变更必须走空闲期**销毁重建**路径，不得在测试或默认路径中触发原地模式切换。
2. **单元测试禁止实例化 `MTKView` / `NSWindow` 或真实虚拟屏**：渲染器与显示策略逻辑须抽取纯函数/离屏 Metal 组件（如 `RawTileBlitUploader`、`partitionTiles`、`trimPendingTiles`、`chooseCaptureDisplay`）单测，避免 CI/无头环境触发窗口服务异常。
3. **双进程虚拟屏边界**：`CGVirtualDisplay` 必须由无 Hardened Runtime 约束的 `boltkvm-server` 子进程创建持有；不得把虚拟屏创建迁入 `BoltKVM.app` 主进程，也不得默认开启 Hardened Runtime（会导致虚拟屏创建被拒）。
4. **并发与生命周期约定**：
   - `async` 函数体内不得直接调用 `NSLock.lock()`/`unlock()`（提取同步辅助方法或使用局部临界区）；
   - `Server.stop()` 须严格遵循「先置 `stoppingCapture` 并停 `SCStream` → 同步排空 `captureQueue`/`audioQueue` → 再释放 differ/VT/定时器」顺序；
   - 长周期任务必须使用 `DispatchSourceTimer` 并在 `stop()` 中显式 `cancel()`，禁止在全局并发队列上 `Thread.sleep`。
5. **协议与编码对称性**：`PacketType`、`VideoCodec`、`RemoteAction` 枚举原始值**只追加不重排**；新增或修改贴片/裸块编码路径时，须在客户端 `Renderer` 同步补齐在途整帧分区（防迟到整帧覆盖新贴片）与队列溢出限流 `requestKeyframe` 重锚定护栏。
6. **临时证书 / bench 严禁写登录钥匙串**：bench、probe、压测等自签证书导入（`boltkvm-quic` / `boltkvm-quic-bench` / `probe`）必须走独立临时 keychain（`security create-keychain` + `security import -k <临时>`，收尾 `security delete-keychain`），或在进程内用 `SecPKCS12Import` 的 `kSecImportToMemoryOnly`（macOS 15+）；不得写入 `login.keychain-db`。跑完核对 `security find-certificate -a -p -c boltkvm-quic ~/Library/Keychains/login.keychain-db | grep -c 'BEGIN CERTIFICATE'` 为 0；清理时必须证书与私钥一起删（`security delete-identity` 或按 label `SecItemDelete`），只删证书会留下孤儿私钥。2026-12-18 已发生 725 张 boltkvm-quic 证书污染链评估候选池（见 `docs/reports/2026-12-18-quic-identity-keychain-pollution.md`）。

## Git

**完成一个可交付的变更单元就立刻 commit**，不要攒到最后批量提交。判断标准：这个改动单独拿出来是完整的——能编译、有对应验证、文档同步。

**push 必须由人显式要求。** "提交"/"commit" 只表示本地提交；没有明确说"推送"或"push"，就不要碰远端。

提交前逐项确认：

1. `swift build -c release` 通过；
2. 涉及运行时行为的改动，跑过对应验证（短跑、脚本或报告里的复现命令），并在提交正文写清验证到什么程度；
3. `git diff` 里没有机器地址、密钥、token、`.build/` 产物、`docs/_scratch/` 草稿；
4. 文档与代码在同一个提交里更新（报告、README 的实测表、计划的状态）。

提交信息：`类型(范围): 中文摘要`，正文说明**为什么**改、**验证了什么**、**什么还没验证**。类型用 `feat` / `fix` / `docs` / `chore` / `test`。

改完一个功能点就提交，不要等下一轮对话——上下文会丢，提交历史不会。

## 不提交

`.build/`、`docs/_scratch/`、`scripts/agent/`、`scripts/skills-sources.json`、`~/.boltkvm-key`，以及任何含内网 IP、密钥或 token 的内容。这些要么已在 `.gitignore` 里，要么根本不该进 diff。

## 验证节奏

- 小改动：编译 + 一次针对性短跑；
- 涉及采集、输入、认证：本机与雷雳桥双端各跑一轮；
- 长跑类（稳定性、连续性）：先 10 分钟冒烟，再排夜间窗口，结论写成 `docs/reports/YYYY-MM-DD-*.md`。
