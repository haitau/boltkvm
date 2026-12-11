# 未完成事项与已知问题

> 更新日期：2026-12-10（追加第 7 节：v0.19.0–v0.20.2 演进汇总、CI QUIC 回环根因修复与当前开放项；历史沿革保留于第 1–6 节）。本清单记录工程待办与需人工物理介入的测试项。需要人工在物理机器前操作（如合盖休眠、拔插线缆）或依赖外部硬件（如高速相机）的条目单列管理，不阻塞日常交付。

## 1. 核心工程事项（均已完成）

| ID | 事项 | 状态与结论 | 相关文档 |
|---|---|---|---|
| P0-1 | 传输认证与默认绑定雷雳网桥 | **已完成**：PSK + HMAC-SHA256 挑战应答，默认仅绑定 `bridge*` 接口 | [M3 稳定性报告](../reports/2026-10-21-m3-stability.md) |
| P0-2 | 重启恢复与自愈 | **已完成**：自动登录 + `BoltKVM.app` 登录项自启 + 子进程守护 + VNC 救援通道 | [应用化报告](../reports/2026-10-22-app-conversion.md) |
| P0-3 | 8 小时输入连续性验证 | **已完成（用户验收，2026-10-28）**：CLI 客户端此前通过 466 次转发、tap 失效 0、重连 0、96/96 采样点存活、0 丢帧；GUI 客户端的 8 小时输入长跑由用户实际使用确认完成。原始日志未入库，探针投递 458 次与转发计数差 8 次的核对仍保留为记录边界，不阻塞验收 | [夜间执行报告](../reports/2026-10-22-night-run.md) |
| P0-4 | 音频默认隔离与可选转发 | **已完成（0.13 增补 24-bit）**：默认零音频字节；开启后 48 kHz 双声道，协商 16-bit（约 1.54 Mbps）或 24-bit packed（约 2.30 Mbps），旧端自动回退 16-bit | [音频报告](../reports/2026-10-22-audio-option.md)、[24-bit 说明](../reports/2026-10-28-audio-route-mute.md) |
| P1-应用化 | 单应用双角色 + 内建虚拟显示 | **已完成**：阶段 1–9 全部落地，实测 GUI 12 分钟稳定运行与音频转发 | [应用化方案](2026-10-22-app-and-vdscreen-integration.md)、[音频与 GUI 稳定性报告](../reports/2026-10-23-audio-and-gui-stability.md) |
| P1-连接管理 | 被控端列表（R1）与按主机配置分辨率（R2） | **已完成**：启动展示主机列表，连接时通过 `config` 包动态调整服务端虚拟屏尺寸 | [连接管理设计](2026-10-22-connection-manager-design.md) |
| P1-密码 | 8 位连接密码、256 位静态密钥与前向保密 | **已完成**：首次启动自动生成 8 位口令（PBKDF2 拉伸），支持切换 64 个十六进制字符（256 位）的静态密钥，每会话 X25519 密钥交换 | [ADR-0004](../adr/0004-psk-over-pairing-code.md) |
| P1-发布 | GitHub Actions 自动构建与发布 | **已就绪**：`ci.yml`（`macos-26` runner，构建 + 全部 XCTest 单元测试（v0.20.2 基线 344 项，1 项跳过；无音频输出设备的 runner 会跳过音频回归）+ selftest + cryptotest + 打包）与 `release.yml`（推送 `v*` 标签自动发布） | [发布流程](../releasing.md) |
| 版本号 | 本地与发布构建版本盖章 | **已完成**：`build-app.sh` 默认读取 `Packaging/Info.plist` 的 `CFBundleShortVersionString`（当前 `0.20.2`），`CFBundleVersion` 用 `git rev-list --count HEAD`；CI 用 `BOLTKVM_VERSION`/`BOLTKVM_BUILD` 覆盖；不再使用 `git describe` | [发布流程](../releasing.md) |
| B5 | 解码与 GUI 呈现延迟 SLO 核定 | **已完成**：解码链路 P95 25.4–27.0 ms（< 33 ms）；GUI 采集→上屏 P95 33.2 ms（< 50 ms） | [B5 延迟报告](../reports/2026-10-23-b5-latency.md) |
| B6 | 服务端慢客户端防堆积与超时保护 | **已完成**：发送队列限制 4 帧 / 8 MB 上限并配合 `SO_SNDTIMEO` 2 秒超时，防止慢客户端拖垮服务端内存 | — |
| B7 | GUI 呈现排队消除 | **已完成**：`Renderer` 改为到帧即时泵送 `view.draw()`，消除 60Hz 显示链路平均 8 ms 等待 | [B5 延迟报告](../reports/2026-10-23-b5-latency.md) |
| B8 | 客户端收流循环合并 | **已完成**：抽取共用 `SessionPump`，统一 CLI（含 `--render`）与 GUI 客户端收流、握手与统计逻辑 | — |

## 2. 暂不实现或受限于外部条件的事项

| 事项 | 当前状态 | 原因与触发条件 |
|---|---|---|
| R3 远端锁屏自动输入登录密码 | 暂不实现 | `loginwindow` 处于 Secure Input 保护下，普通用户态进程的 `CGEventPost` 会被系统丢弃；自动解锁需引入 root 特权 helper 与私有认证接口，超出当前无公证单应用边界。当前锁屏解锁统一走系统 VNC。反方向的「会话结束自动锁屏」见第 4 节 A-6，两者需一起权衡 |
| 多显示器同时采集与传输 | 不支持 | 被控端仅创建并采集单块虚拟屏；多屏需扩展多路 `SCStream` 与选屏 UI，当前无使用需求 |
| 睡眠/唤醒、物理拔插雷雳线、网络切换恢复 | 待人工实测 | 需人工在物理设备前执行合盖与拔插操作 |
| Glass-to-glass 高速相机延迟基准 | 待外部设备实测 | 需使用外部高速相机同时拍摄本地与远端显示器测量含面板响应的物理延迟 |
| macOS 大版本升级后 TCC 回归 | 按需执行 | 待系统升级时使用 `boltkvm doctor` 验证 |
| 蓝牙耳机物理断电/重连后音频恢复 | 修复后已用「默认输出来回切换」验证 | 需用户按原始步骤实际关闭耳机再连接复核；等价触发见 [B18 报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |

## 3. 历史问题与排查备忘

| 编号 / 现象 | 根因与当前状态 |
|---|---|
| **B1** 远端「调度中心 / 桌面」触发方式 | **已解决**：合成快捷键与未授权 AppleScript 均被系统拦截；现由服务端直接调用 `CoreDockSendNotification` 触发，无需 Automation 授权：桌面切换用 `com.apple.showdesktop.set`（带 1/0 参数，幂等，2026-10-23 起的主路径），调度中心仍用 `com.apple.expose.*.awake`，旧版 Dock 不认识 `set` 时回退到 `showdesktop.awake`。`App Exposé` 因无免授权路径已移除。点击调度中心前需已开启「转发键鼠」，否则客户端会弹窗提示 |
| **B2** 客户端窗口偶发不可见 | **已加诊断并收敛**：现改为关闭视频窗口即断开连接并回到主机列表（无列表时退出进程），消除了「窗口关闭但后台连接仍在」的状态；同时保留了 `windowWillClose` 与可见性诊断日志 |
| **B3** 服务端刚启动首次连接偶发停留在「正在连接…」 | **已缓解**：`SCShareableContent` 在虚拟屏刚就绪时偶发挂起不回调，已套 5 秒超时重试，客户端建连也增加了 3 次自动重试 |
| **B4** 窗口缩放时右上角出现黑色三角缺口 | **已修复**：原全屏单三角形顶点在缩放时斜边内缩裁切了右上角，已改为 4 顶点 Triangle Strip |
| **B9** 无雷雳网桥时分辨率在两种尺寸间来回跳 | **已修复**：子进程不再因绑定失败退出，虚拟屏保持并以 2 秒间隔重试绑定，插线后直接监听；退出时显式释放虚拟屏，重启不再撞 identity。详见 [报告](../reports/2026-10-25-headless-resolution-loop.md) |
| **B10** 分辨率预设顺序与内容 | **已调整**：前两项固定为 3008×1692（公司 HKC 32 寸 / 雷雳桥）与 1728×1117（MacBook Pro 内置屏），后接 1920×1080 / 2560×1440 / 2880×1620 / 3840×2160；被控端菜单、设置面板与客户端主机编辑统一读 `Prefs.displayOptions`（预设 + 本机自定义，去重），标题统一为 `×`，服务端菜单也列出当前自定义尺寸。自定义项只存当前 Mac 的偏好设置，不跨机器同步。1728×1117 的逻辑高度为奇数，2× 背板 3456×2234 仍为偶数，1× 码流在 `Server` 内向下取偶 |
| **B11** 改分辨率后主控端停在最后一帧、UU 短暂黑屏 | **客户端已修复，UU 仍受虚拟屏重建影响**：`ClientSession` 增加自动重连与 `.reconnecting` 状态，断线后按 0.5–5 秒退避重连，错误密码仍直接失败；被控端 helper 退出后的额外 2 秒等待已去掉。实测杀掉 mini 的 helper 后主控端自动恢复到 60fps。UU 不经过 BoltKVM 客户端，改分辨率仍会释放/重建虚拟屏，可能短暂黑屏；原地 `applySettings` 原型在生产 identity 上失败并已全部回退。详见 [报告](../reports/2026-10-26-client-reconnect-resolution.md) |
| **B12** server Dock 图标 / 双击转发 | **已修**：helper 用 `TransformProcessType` 转 background，app 在 `run()` 前按 server/accessory 设策略；`InputEvent` padding 字节改 `clickCount`，客户端转发 `NSEvent.clickCount` / `mouseEventClickState`，服务端注入 `mouseEventClickState=clickCount`。`lsappinfo` 验证 app=UIElement、helper=BackgroundOnly；客户端日志实测双击 `n=2` 已到服务端。远端窗口 zoom 待实机复核；server 设置面板固定尺寸，双击其标题栏不会 zoom |
| **B13** 无音频输出设备时 `--audio` 崩溃 | **已修**：输出设备不可用（CI runner 即如此）时不再抛 `-10868`，改为降级静音并记录 `audio: playback unavailable (...)`；`AudioFinishTests` 在 `isPlaybackActive == false` 时 `XCTSkip`。涉及 ObjC `@try/@catch` 兜底（`BKVTrying`）、CoreAudio 设备探测与启动失败清理，见 [报告](../reports/2026-10-26-audio-no-output-device.md) 与 CI run 40266047475 |
| **B14** Swift 6.1.2 对事件掩码表达式报「type-check 超时」 | **已修**：`InputCapture.start()` 里 14 项 `(1 << CGEventType…)` 的或链在 CI 的 Swift 6.1.2 上触发 `unable to type-check this expression in reasonable time`；改为事件类型列表 + `reduce` 折叠，掩码值仍是 `0x0E401CFE`，并加 `InputCaptureMaskTests` 钉住。本地 6.4 编译不复现该问题，只能用 CI 验证，见 [报告](../reports/2026-10-26-input-event-mask.md) |
| **B15** 键鼠发送阻塞主线程导致 UI 卡顿与 tap 被禁用 | **已修**：新增 `InputSender`，发送移到独立串行队列，队列上限 64，拥塞时丢弃过时输入；按键/鼠标释放包绕过上限，避免远端卡住按键或鼠标键。发送不再占用主线程，全局 tap 不会因回调超时被系统禁用 |
| **B16** 全屏下工具栏点击被当成画面点击转发远端 | **v0.12 复发后已再修**：全屏时工具栏是独立浮层，本地监听器会收到工具栏窗口的事件；仅按屏幕坐标命中视频仍可能把工具栏下沿/非 key 首击转发出去。现增加事件窗口归属检查、非 key 首击本地激活、画面上沿以上按屏幕坐标排除三层防护，并用 `InputChromeRoutingTests` 钉住边界。v0.12 旧验证只点了按钮中心，未覆盖下沿/首击，见 [报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |
| **B17** ProRes 一律按 10-bit 解码 | **已修**：ProRes 422 线路上是 10-bit 4:2:2，原实现标准模式让 VideoToolbox 解成 8-bit YUV，量化发生在解码步；现 ProRes 统一解到 `422YpCbCr10`，标准模式也不再降 8-bit，GPU 实测 1.8 ms |
| **B18** 蓝牙耳机断开重连后音频不再播放 | **已修**：旧输出图在路线变化后仍报 `running/playing`，但缓冲区只进不出（`scheduled` 涨到 256）。现每次默认输出变化都重建 `AVAudioEngine` + `AVAudioPlayerNode`，CoreAudio 监听 + 2 秒健康检查兜底，150 ms 去重；实测来回切换输出 graph #1→#2→#3，见 [报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |
| **B19** 全屏工具栏浮现时远端画面变形/显示不全 | **已修**：普通窗口样式下 AppKit 会把全屏窗口从 1692 pt 缩到 1640 pt，Metal drawable 比例变化导致画面重缩放。现改用 `.fullSizeContentView`，工具栏只作浮层，画面保持原尺寸整体下移 52 pt；点击工具栏仍由本地消费，见 [报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) |
| **B20** v0.12 全屏工具栏点击穿透复发 | **已修并随 v0.12.1 发布**：与 B16 同源但触发面更宽——工具栏浮层事件被本地监听器当作视频事件、非 key 首击被转发。修复见 B16 与 [报告](../reports/2026-10-26-audio-route-and-fullscreen-chrome.md) 第 4 节；`swift test` 80 项通过（1 skip），172 测试包锁定指针点击工具栏无转发计数增长；Release 产物校验见 [发布记录](../reports/2026-10-26-v0.12.1-release.md) |
| **环境提示**：替换二进制时出现 `SIGKILL (Code Signature Invalid)` | **进程运行中覆盖二进制**：macOS `taskgated` 检测到磁盘签名与内存映射不一致会直接杀死进程；重新部署前需先停止正在运行的 `BoltKVM` 与 `boltkvm-server`（`scripts/deploy-app.sh` 已内置） |
| **环境提示**：GUI 客户端报 `No route to host` 而同机 CLI 正常 | **本地网络 TCC 权限未开**：macOS 15+ 将局域网/雷雳桥访问纳入「本地网络」权限，ad-hoc 重编译会重置该授权。前往「系统设置 → 隐私与安全性 → 本地网络」勾选 `BoltKVM` 即可，日常开发建议使用 `BoltKVM Local` 自签名证书 |

## 4. 待改进（2026-10-27 夜间处理）

以下条目来自 2026-10-26/27 的使用反馈。2026-10-27 19:00 后的夜间窗口已处理 A-1/A-2/A-3；A-4 代码完成并于 2026-10-28 由用户实机确认；A-5 见 4.2。A-6 来自 2026-11-14 的使用反馈，**仅登记，未排期、未写代码**。处理结果见 4.1 与 [夜间报告](../reports/2026-10-27-nightly-open-items.md)。

| ID | 现象 | 当前实现与影响面 | 期望 / 下一步 |
|---|---|---|---|
| A-1 | 开启音频转发后，被控端本地与主控端同时出声 | **2026-10-28 已实机复核（0.13 / 237）；245 已双端部署并随 v0.13 发布**：客户端收到首个音频包后发 `muteLocalOutput`，服务端用 `AudioOutputMute` 静音被控端默认输出，**选中本身不暂停 Now Playing**；关闭窗口时先发 `pauseMedia`，服务端在 session 结束且 `clientAudioActive` 时也会先暂停，并查询 Now Playing 确认停止后才恢复本地输出。未选音频的会话不采集/发送音频，也不发静音命令（config 第 7 字节显式声明；旧客户端发 0 保持兼容）。SCK 在设备静音之前取音，所以主控端仍收到完整声音 | **用户已确认关窗后 mini 不再出声（2026-10-28）**；真实第三方播放器若拒绝 MediaRemote pause，仍会记录 `pause not confirmed`。`--local-mute` 保留为显式 opt-in |
| A-2 | **新语义（2026-10-28）**：主控端换耳机/拔插输出设备时，主控端整机输出要停、被控端 Now Playing 也要停；设备稳定后可恢复主控端系统声音，被控端媒体不自动恢复 | 客户端 `AudioPlayer` 立即 suspend（停播放器、清队列），`AudioOutputMute` 静音主控端默认输出（影响所有本地 App），并向服务端发一次 `pauseMedia`（2 s 冷却）；CoreAudio 通知用 token 合并，稳定 0.6 s 后只重建一次。主控端系统静音 2.5 s 后恢复；被控端保持暂停 | **用户已确认 Pro 蓝牙耳机 → 有线耳机切换正常（2026-10-28）**；2.5 s 是过渡静音，不是永久静音；若要求一直静音到手动恢复，需另加显式恢复入口 |
| A-3 | 剪切板不互通：主控端复制的文本、富文本、截图或文件无法直接粘到被控端，反之亦然 | 协议没有剪切板包，两端也都没有监听 `NSPasteboard.general`；复制只发生在各自本机，跨端传递需借助聊天工具等外部中转 | 目标覆盖四类内容：① 纯文本 `public.utf8-plain-text`；② 富文本 `public.html` / `public.rtf`（同时带纯文本回退）；③ 图片 `public.png`（只有 TIFF 时转 PNG）；④ 文件与文件夹，传内容而不是路径。协议新增 `clipboard`（非文件项，256 KB 分块，单次总量默认 ≤512 MB）与 `fileTransfer`（1 MB 分块，总量按可用磁盘空间收紧并预留 20 GB，不设固定 2 GB 上限；逐文件 SHA-256 校验）。协议单包 `maxPayload` 16 MB 只是接收侧防爆上限，分块后总量与它无关；两个总量都可在偏好（defaults/CLI）调整。接收端写入 `~/Downloads/BoltKVM Clipboard/`，文件夹用 `ditto` 打包/解包并校验条目路径，断线清理半成品。用 `NSPasteboard.changeCount` + 内容哈希防回环；跳过 `ConcealedType` / `TransientType` / `AutoGeneratedType`；默认开启，客户端设置提供关闭开关；符号链接暂不支持，README 写明 |
| A-4 | 全屏观看时屏幕最上方有一条白线周期性闪烁；指针移到顶部弹出工具栏后消失，工具栏回收后经过固定时间又出现 | **用户确认已不再看到（2026-10-28），标记完成。** 全屏使用 `.fullSizeContentView`，工具栏隐藏时 `videoView` 铺满 content bounds，显示时整体下移 52 pt；显隐由 5 Hz 轮询控制。白线的具体根因和周期仍未单独录屏定位，但用户实机观看已不再复现，不作为阻塞项 | 若后续再次出现，按原三种可能复现并录屏：① 标题栏/工具栏 1 pt 分隔线残留；② `videoView` 与 drawable 顶部未像素对齐；③ 工具栏隐藏后 `contentLayoutRect` 回弹。当前不主动改位移逻辑，避免回归 |
| A-5 | 被控端权限入口只显示一个；重装/重签名后系统设置里旧 BoltKVM 行仍显示已开，但应用仍报未授权，反复勾选无效 | 设置面板原本只有一个屏幕录制按钮，菜单项又按授权状态互相隐藏；TCC 记录保存旧代码要求（ad-hoc 的 cdhash 或旧证书），与新应用不匹配时旧开关不会作用于新进程。手动 `tccutil reset ScreenCapture/Accessibility io.github.boltkvm` 可恢复 | 被控端设置面板与菜单栏始终显示屏幕录制、辅助功能两个独立入口，点击分别打开对应系统设置页，并用勾选状态显示授权；新增「重置权限并重新授权…」。安装/部署脚本比较新旧 designated requirement：相同签名保留授权，首次安装、签名变化或 `--reset-permissions` 时只清除这两项旧记录。TCC 授权仍需用户手动勾选，脚本不代点 |
| A-6 | **已完成（2026-11-15，v0.14.0）**：结束远程界面/控制后，被控端不会自动锁屏，用户每次都要在主控端手工锁屏 | 协议新增 `RemoteAction.lockScreen = 10`（追加不重编号，旧服务端忽略未知字节）；客户端两个主动断开点（关窗 `windowWillClose`、退出/换角色 `shutdown`）在断开前发 `.lockScreen`，服务端 `Server.handleCommand` 执行注入闭包，默认实现 dlopen `login.framework` 的 `SACLockScreenImmediate`（真锁屏；失败仅记日志，不做 pmset 熄屏兜底——mini 的 display-sleep 断言被 caffeinate/boltkvm-server 占用，熄屏≠锁屏）。决策集中在 `lockCommandOnDisconnect(enabled:)`：GUI 由面板勾选框「断开时锁定被控端屏幕」控制（默认开），`ClientSession.disconnect` 内部复用路径不接锁（避免重连前误锁）；CLI 默认不发，仅 `--lock-on-exit` 且握手成功后发送。掉线/崩溃不经过这些路径，不锁 | **验证结论（2026-11-15 实测 mini，详见[报告](../reports/2026-11-15-lock-on-disconnect.md)）**：`swift test` 112 tests / 1 skip / 0 failures（基线 107，新增 5 条：rawValue==10 钉死、派发假闭包计数、未知字节不动作、开关正反向）；E2E：CLI `--lock-on-exit` 连 mini 收 74 帧后退出，锁态查询 `ioreg -w0 -l \| grep -c CGSSessionScreenIsLocked` 由 0（未锁）变 2（已锁，`CGSSessionScreenIsLocked=Yes`），无 flag 重连可重建会话（362 帧）且不发锁命令、锁态不变。两端部署 0.14.0，签名身份未变、TCC 保留。单测永不真锁（假闭包注入）；锁屏交付后解锁只能人回来走系统 VNC。`CGSession -suspend` 路线已死（二进制不存在，实测） |
| A-7 | **已完成（2026-12-02，v0.15.0）**：远控 mini 时无法用键盘切换 mini 的虚拟桌面。两个根因：① GUI 窗口模式用 `NSEvent` 本地监听，Ctrl+←/→ 是 Dock 注册的系统热键，在窗口服务器层就被消费、不投递给前台应用（不是事件泄漏，是捕获盲区）；② 即使把键转发到 mini，裸键注入（`keyboardEventSource: nil` 的合成 ⌃箭头）也会被 mini 的 Dock 无视 | 方案三（2026-12-02 与用户定稿）：**Ctrl+←/→ 保持主控本机行为完全不变**（系统热键盲区正是「键盘切回主控桌面」的既定出口，用户全屏使用时依赖它）；新增 **⌃⌥←/→ → `RemoteAction.spaceLeft/spaceRight`（4/5）语义命令**翻译，走既有 `command` 通道（复用 B1 模式，不走裸键）。实现：`SpaceSwitchHotkey` 纯决策助手 + `WindowInputCapture`（窗口模式，指针须在画面内）与 `InputCapture`（CLI tap 模式）两处拦截；`InputSender.sendAction` 命令通道（critical，不进丢弃上限）；服务端 `postShortcut` 为合成箭头补 `SecondaryFn` 位（macOS 26/27 只接受带 fn 位的合成 ⌃箭头，Hammerspoon #1946 同款技巧）。无新增配置项、无新增 TCC 权限。CLI 新增 `--remote-action N` 验证旗标。**2026-12-03 增补**：`SpaceSwitchHotkey` 更名 `RemoteHotkeyTranslation` 并新增 ⌃⌥↑ → `RemoteAction.missionControl`（复用工具栏按钮的 Dock 通知通道；开合式覆盖层按住不重复触发）、⌃⌥↓ → `.appWindows`（服务端去掉 B1 已证死的通知路径、直接走合成 ⌃↓ 热键，**需 mini 服务端同步部署**）、⇧⌘Space → `.spotlight`（=11 新协议命令；服务端合成 ⌘Space + CGWindowList 确认 + `open -a Spotlight` 兜底）；客户端工具栏/菜单新增「快捷键」列表面板；测试 122 项 | **验证（2026-12-02 夜间实测，详见[报告](../reports/2026-12-02-space-switch-forwarding.md)）**：`swift test` 117 项 / 1 skip / 0 failures（基线 112 + 新增 5 条路由钉死）；Spike 实测 mini（27.2.1/26B131）：旧主路径确认死（CGS 探针活跃空间不动），补 SecondaryFn 后 E2E 全序列 1→4→6→4→1（双向 + 连按 + 原生动画），0.15.0 (281) 预发布复测 1→4→1、提交后 (283) 复测 4→6→4 通过（起点因部署重启的虚拟屏重建漂移，属 B9/B11 家族部署期现象，与本功能无关），mini 已还原到原空间，TCC 保留。**未验证（需用户晨检 30 秒）**：GUI 窗口模式物理按键 ⌃⌥←/→ 端到端——夜间 Pro 处于锁屏（Secure Input），合成按键无法驱动 GUI；本地监听收到非热键按键属常规投递路径，风险低。晨检步骤：连 mini 后按 ⌃⌥→（mini 切右）与 Ctrl+→（切 Pro 桌面）各一次；若 GUI 无反应，用 `boltkvm inputprobe` 查按键是否到达（排查第三方工具注册 ⌃⌥←/→ 全局热键） |

### 4.1 2026-10-27 夜间处理

- **A-1 最终语义（2026-10-28）**：选中音频 → `muteLocalOutput` → 服务端静音本地输出、不暂停源；未选音频不发命令。旧的“首次 pause”已删除，原因是暂停源会让转发端没有声音。0.13 (237) 已实机复核，245 修复转换器回归后随 v0.13 发布；更早的 mini 版本没有 `muteLocalOutput` 处理，需同步升级。
- **A-2 最终语义（2026-10-28）**：主控端换输出设备 → `AudioPlayer` 立即 suspend、清空队列；`AudioOutputMute` 静音主控端整机默认输出；0.5 s 防抖后发一次 `pauseMedia`（2 s 冷却）；CoreAudio 通知用 token 合并，0.6 s 稳定后只重建一次；2.5 s 后恢复主控端系统输出。被控端媒体保持暂停，不自动恢复。首次选音频不再发 pause。
- **A-3 已实现，用户验收当前正常（2026-10-28）**：文本、HTML/RTF、PNG、文件/文件夹双向同步；协议、分块、SHA-256、回环抑制、Concealed 过滤、客户端开关与可配置上限已落地。本机回环实测 48 B 文本、116 B 富文本、17 MB PNG（69 块）、5 MB 文件 + 文件夹（逐文件校验）通过；1 MB 上限会按预期拒绝 17 MB 图片。用户实机使用确认目前正常；超大文件、极端断线清理仍保留为补充验证项，不作为当前阻塞。同机回环因两端共享粘贴板会各落一份，属测试环境现象。
- **A-3 通用剪贴板弹窗修复（2026-11-10）**：后台读取带 `com.apple.is-remote-clipboard` 的远端承诺条目会让 macOS 去另一台设备取数据并弹出「Pasting From …」进度窗；普通 `clearContents()` 写回又会被 Handoff 广播回对端，形成二次弹窗/回环。现在 `poll()` 直接跳过远端条目（Handoff 已送达），两处写回改为 `prepareForNewContents(with: .currentHostOnly)`。验证：socketpair 实测带远端标记的条目不会发出、普通文本正常发出；`swift build -c release` 与 107 个单测通过。
- **A-4 用户确认完成（2026-10-28）**：第一版在关闭分隔线的同时把标题栏设为透明、窗口背景设为黑色，浅色外观下工具栏文字/图标变成黑上黑；现改为只设 `titlebarSeparatorStyle = .none`，显式 `titlebarAppearsTransparent = false`，保留原生标题栏材质。窗口模式与全屏工具栏显示时按钮均可见，全屏工具栏隐藏时顶部 4 px 连续 3 轮显隐采样无白色整行。用户已在实机确认不再看到白线；根因仍未单独录屏定位，保留为复发时的排查入口。

记录边界：

- A-1 的“被控端应静音”已定为设备级静音：优先 CoreAudio mute、退回音量 0；实测 SCK 采集在音量/静音之前，远端不受影响；
- A-2 的“停止”语义已定为“暂停当前 Now Playing 应用”，不退出应用；只在主控端播放转发音频时触发，录音-only 不触发；
- A-3 的范围：纯文本、富文本（HTML/RTF）、图片（PNG/TIFF）、文件与文件夹（传内容）；非文件项默认 ≤512 MB，文件传输默认不设固定总量上限、按“可用磁盘 − 20 GB 预留”收紧（也可再加 GB 上限）；符号链接暂不支持；默认开启，可在客户端设置关闭；跳过 `ConcealedType`/`TransientType`/`AutoGeneratedType` 内容；接收目录为 `~/Downloads/BoltKVM Clipboard/`；只同步剪切板内容，不模拟 `⌘V` 自动粘贴；
- A-4 是视觉问题，和已修的 B19/B20（全屏画面变形、工具栏点击穿透）不是同一处回归；它不影响输入转发，但会干扰观看。若最终改动 `ChromeLayout` 的位移，需同时跑 `ClientChromeLayoutTests`，并用实机截帧复核顶部不再出现残留；
- A-1/A-2 涉及音频链路，A-3 是新增跨端能力：音频侧保持“默认不转发、默认不双端出声”的边界；剪切板默认开启但提供关闭开关；实现时同步更新 README 与协议说明（A-4 只改本地渲染，更新 README 即可）。

### 4.2 2026-10-28 权限入口与 TCC 重授权修复

- **A-5 已实现**：被控端菜单栏固定显示「屏幕录制权限…」「辅助功能权限…」「重置权限并重新授权…」，设置面板固定显示前两个按钮；点击分别打开对应系统设置页，菜单项带授权勾选状态。应用内重置只清除本 bundle 的 `ScreenCapture` / `Accessibility` 两项。
- **安装流程**：`scripts/install-app.sh` 比较旧应用与新应用的 designated requirement。相同稳定证书重新编译时保留 TCC 授权；首次安装、ad-hoc 切换稳定证书、旧应用缺失或传 `--reset-permissions` 时自动执行两项 `tccutil reset`，再启动应用等待用户授权。`scripts/deploy-app.sh` 在被控端做同样处理，并改用精确进程名停止旧进程。
- **本机验证**：menu / 面板实际读到两个权限入口与重置项；屏幕录制按钮打开 `录屏与系统录音`，辅助功能按钮切到对应页面；同一签名重装输出「签名身份未变，保留现有 TCC 授权。」；强制 `--reset-permissions` 输出清除提示且退出码 0（测试时两项本来都未授权）。mini 已部署 212，日志为 `screen recording: true, accessibility: false`，采集恢复但辅助功能仍需用户点「辅助功能权限…」授权。
- **边界**：TCC 授权不能由脚本代替用户勾选；跨机「旧签名升级 → 自动清旧记录 → 重新授权 → 采集/注入恢复」仍未完整实机验证。详见 [权限与 TCC 报告](../reports/2026-10-28-permissions-and-tcc.md)。

### 4.3 2026-10-28 全屏工具栏首次弹出无按钮

- **最终实现**：回到原生 `NSToolbar`，但把动作项改为标准 `NSToolbarItem`（系统绘制图标、文字和按压态），不再使用首次布局会空白的 view-based 自定义项。全屏第一次显隐额外做一次 `alpha=0` 的隐藏预热，让 `NSToolbarFullScreenWindow` 完成首次布局；之后直接显示。动作按钮用 `centeredItemIdentifiers = [tbMission, tbDesktop]` 居中，标题和右侧状态保持原样；窗口模式不隐藏标题。全屏时隐藏窗口标题（`titleVisibility = .hidden`），否则残留标题带会盖住远端系统菜单栏；退出全屏恢复 `.visible`。画面按「可见工具栏 52 pt + 菜单栏弹出偏移」下移：菜单栏隐藏 52 pt；顶部弹出应用菜单栏时工具栏整体下移约 30 pt，画面变为 82 pt，否则远端系统菜单栏会被工具栏盖住。不能用全屏工具栏子窗口的 68 pt（底部 16 pt 透明，会留 16 pt 黑条）。
- **验证**：窗口模式截图标题仍在左、`调度中心` / `桌面` 居中、状态在最右（AX 实测窗口中心 1504，按钮范围 1456–1551，状态组起点 2665）；首次全屏顶边停留日志菜单栏隐藏时出现 `shifted down by 52 pt`、弹出 BoltKVM 菜单栏后出现 `shifted down by 82 pt`，全屏工具栏子窗口 3008×68 但 `_toolbarView` 可见高度 52；整屏截图行扫描工具栏在 102 px 结束、远端菜单栏从 104 px 开始，无空白行；当次 当次 `swift test` 93 项通过（1 项跳过）；本机 app 224。
- **边界**：SCK/系统截图不采集 `NSToolbarFullScreenWindow` 子窗口，无法用静态截图直接证明全屏按钮像素；本机以窗口模式截图、子窗口尺寸与日志推断。未做旧版 macOS、多显示器、深浅色切换的逐一验证；A-4 已由用户确认当前不可见，未做长周期录屏，复发时再按原排查路径处理。

### 4.4 2026-11-18 全屏"状态栏收不起来"（27.2.1 重开 → orderOut 证伪回滚 → 夜间根因落定）

- **复发**：运行中进程 14:2x 卡死（flag 配对健康但菜单栏滞留），退全屏重进/顶边自愈均无效；系统已从 27.0.1 升 27.2.1，11-02 定案的前提（真实 show→hide 配对可自愈）实测失效，用户裁决重开。
- **orderOut 方案证伪**：探针+截屏（短周期）通过后实施 8dabd04（build 272），部署后用户实测工具栏唤不回（多个 3008×30 僵尸子窗口）且菜单栏永久卡死——该子窗口是全屏 chrome/菜单栏滑动的宿主条，orderOut = 拆地基。已 revert（681c54d）回 245 行为。
- **夜间根因落定（19:00 窗口）**：坏状态=WindowServer 运行态（跨进程、跨 app 重启、跨 app 生效——用户实测 RDP 同样卡死），**`killall Dock` 一键解除**（实测全屏菜单栏自动隐藏立即恢复）；`_HIHideMenuBar` 在 27.2.1 已失效（0↔1 无影响，已恢复原值）；重启 MenuBarAgent 无效；触发源强关联 orderOut 实验/272 全屏使用时段（15:41 健康 → 19:00 坏）。两层模型：245 时代的间歇卡死是 app 内子窗口滞留（app 重启可清），本次系统级 wedge 是 orderOut 引出的 WindowServer 坏态（killall Dock/注销可清）。
- **remedy**：任何 app 全屏菜单栏卡死 → `killall Dock` 秒级解除；产品代码无需改动（245/build 274 保持）；可选产品化「修复全屏菜单栏」按钮待用户裁决；建议向 Apple 提交 Feedback。详见[报告](../reports/2026-11-18-fullscreen-toolbar-macos272.md)。

### 4.5 2026-11-29 同族复发：killall Dock 失效，注销解除，UU 远程排除

- **复发**：build 277 (0.14.0) 全屏使用中菜单栏滞留在屏；被动探针客观确认（layer-24 3008×30 持续在屏 y=0、指针远离顶边），本次无 orderOut 实验因素。
- **升级排查**：`killall Dock` ×2、ControlCenter/SystemUIServer 重启、UU 远程用户态全退（含 LaunchAgent bootout）全部无效；UU 经四条证据排除（无 CGEventTap、无在屏窗口、退出后坏态不变、11-18 wedge 时 UU 未安装）。
- **解除**：注销重登即恢复，且 **WindowServer 进程未换**（pid 428 跨注销存活）→ 11-18 的"WindowServer 运行态"修正为登录会话级坏态：`killall Dock` 只能清浅层，注销重建会话必然有效。
- **remedy 更新**：一级 `killall Dock`（不保证够）→ 二级注销重登（仅主控端）；产品代码仍 0 改动；「修复全屏菜单栏」按钮需两级设计（Dock 重启 + 离屏探针复验，无效引导注销），仍待裁决。详见[报告](../reports/2026-11-29-fullscreen-menubar-wedge.md)。

## 5. 外部评审采纳与登记（2026-12-04）

外部评审以 9 条可证伪命题审查本项目，结论「3 推翻 / 3 窄条件成立 / 3 成立」。逐条核对代码后采纳落地一批、登记一批。范围裁决：**局域网/Wi-Fi 不在正式支持范围**（正式路径=雷雳桥直连），README/ADR 已同步收窄。逐条核对与实验记录见 [评审修复报告](../reports/2026-12-04-review-fixes.md)。

已落地（同日四个提交）：

| 事项 | 修复 | 提交 |
|---|---|---|
| 随机数与 PBKDF2 fail-open | `secureRandomNonce` throwing、stretch 失败拒绝而非降级 SHA-256、迭代 12 万→60 万（两端需同版） | a3466cb |
| 文件接收无逐 chunk 配额 | 超声明大小立即中止并回发 abort | f0d6af6 |
| zip symlink 解压后才检查 | `unzip -Zv` 解压前拒收 + 解压后保留纵深防御；实测 ditto 会还原 ditto 产 zip 里的真实 symlink | f0d6af6 |
| ProRes 硬编无探测无回退 | Require 硬编探针 + 明确日志/notice + hint 回退；客户端同法探测 ProRes 硬解 | ce5944c |
| HEVC 客户端丢帧致 ~1 s 花屏 | `requestKeyframe`(=12) 客户端丢帧即请求 IDR，300 ms 限流 | 9df70a3 |
| README 指标/承诺超实测 | 解码吞吐改「未完全达标」、音频确认改「尽力确认」、LAN 收窄、码率标注测量边界、B5 证据边界 | 本批 |

登记未做（按评审 ROI 排序，均为需双端/协议改动的独立工作项）：

| 事项 | 内容 | 触发条件 |
|---|---|---|
| ~~R-1 满动态字节率实测~~ | **已完成（2026-12-04）**：帧大小由空间复杂度主导（静态高细节 4.8 MB/帧 ≫ 动画 1.2 MB/帧）；高细节桌面 @60fps 折算 ≈2.2 Gbps 与评审估算同量级；8 MB 队列在大帧下仅容 1 帧排队 | — |
| R-2 HEVC 低延迟管线重做 | **恢复延迟已实测（2026-12-04）**：客户端丢帧→IDR n=293，p50=30/p95=33/max=49 ms（旧实现 ~1 s）。**新数据点：M5 Pro 6K HEVC 硬编 58.8 fps/61.4 Mbps/encLat 20.6 ms**（ADR-0002 的 23 fps 在当代芯片已不成立），B 方案前提显著改善；`EnableLowLatencyRateControl` + 1 帧在途的完整管线仍待搭 | 双端窗口 |
| R-3 音频/剪贴板通道分离 | **动机下调（2026-12-04 实测）**：1GbE 线速饱和 ~110 s 期间音频 gap p95 与干净基线无差异（21.8 ms），TCP 流公平共享足以保护轻流量；通道分离只剩「容量争用」动机（ProRes@1GbE 不可用是容量问题非调度问题），随 R-2 落地后重估 | 仅当 LAN 转正（随 R-2） |
| ~~R-4 握手传盐~~ | **已完成（2026-12-04，v0.17.0）**：每部署 16 字节随机盐存 key 文件第二行，认证挑战 32B→48B（nonce32+salt16），客户端握手时按盐派生；服务端双路接受新旧客户端（旧客户端整载荷 MAC+HKDF，transportSalt 各自贯通会话密钥），静态密钥/口令短语路径不受影响。真机四组合矩阵 + 错口令拒绝全部通过，见 [R-4 报告](../reports/2026-12-04-r4-handshake-salt.md) | — |
| ~~R-5 基础款芯片实测~~ | **blocked（无对应硬件）**：mini 为 M4 Pro（有 ProRes 引擎），无基础款 M1/M2/M3 可测；探针失败路径仅代码审查覆盖 | 获得基础款机器 |
| ~~R-6 1GbE 音频抖动实测~~ | **已完成（2026-12-04）**：mini 网口协商 1000baseT；1GbE 线速饱和下音频 gap p95=21.8 ms 与干净基线一致；「同 TCP 大帧必致音频抖动」在 HEVC 低码率路径不成立，ProRes@1GbE 不可用属容量问题 | — |

R-1/R-2/R-6 测量细节、命令与原始数字见 [2026-12-04 测量报告](../reports/2026-12-04-r1-r2-r6-measurements.md)。

## 6. 有线回退落地（2026-12-06）

评审的「局域网/Wi-Fi 不在正式支持范围」裁决按用户实际拓扑收窄更新：**同网段有线以太网自 0.18.0 起为兼容路径**——被控端 `--bind auto` 在无雷雳桥地址时自动回退监听同机有线口（`en<N>` + SIOCGIFMEDIA 媒体类 IFM_ETHER；Wi-Fi/隧道/loopback 永不自动选中），R-3 的「仅当 LAN 转正」重估条件就此部分触发（HEVC 路径；ProRes@1GbE 仍是容量问题）。安全边界（LAN 暴露建议 256 位密钥）与带宽建议（ProRes→hevc）由服务端日志提示。实测发现 getifaddrs 对 Wi-Fi 报 `ifi_type == IFT_ETHER`（主控端与 mini 双端实锤），有线/Wi-Fi 判别必须用 SIOCGIFMEDIA 媒体类（坑与矩阵见 [报告](../reports/2026-12-06-wired-lan-fallback.md)）。0.18.0 已双端部署：桥路径回归（auto 仍选桥）、GUI 自动重连、有线网段传输/认证 E2E 通过；帧级有线流受「GUI 授权 helper + 桥必在线 + 无免密 sudo」三重约束未取得，如实登记。同批顺带修复 `--seconds N` 不生效（accept 无限阻塞绕过 deadline）。

遗留触发条件：**物理拔雷雳线的整链验证**（auto 实时落到有线口）——需要免密 sudo 或一次性人工拔插窗口，任一具备时补测；`en*` 非标准媒体类（如实测 media0x26）按保守策略排除，如遇真实网卡被误排再扩白名单。

## 7. v0.19.0–v0.20.2 演进与当前开放项（2026-12-10）

已完成的主要演进：

- **0.19.0（T1–T11）**：传输安全与零拷贝热路径、认证缓存与固定盐默认拒绝、全屏 HUD、UDS 控制面、硬件光标同步、脏矩形混合编码（`--codec hybrid`）、QUIC 四流与 Bonjour 发现（`--transport quic/auto`，默认仍 TCP）、Promise 懒拉取剪贴板与流式文件传输（[M3 Spike 报告](../reports/2026-12-07-m3-spikes.md)）。
- **v0.20.0**：TCP `writev` 零拷贝、硬件 AES-256-GCM 协商（4 MiB 帧 8.66×）、QUIC TLS 1.3 单层去重、主控端三面板迁 SwiftUI（[发布记录](../reports/2026-12-10-v0.20.0-release.md)、[门禁报告](../reports/2026-12-08-perf-slimming-gate.md)）。
- **v0.20.1**：修复 6K ProRes 会话客户端 autorelease 滞留导致的内存暴涨（15.9 GB → 410.9 MB，0 Swap）、每主机传输选择（TCP / QUIC / auto）与状态栏/HUD 传输层指示、QUIC 建连超时覆盖四流建流（[发布记录](../reports/2026-12-10-v0.20.1-release.md)）。
- **v0.20.2**：T12 分片 AEAD（256 KiB 分片密封 + `FrameBufferPool` 池化接收缓冲，自动向旧端回退整帧格式）、Protocol/Server/Clipboard/ClientController/CLI 五大文件外科式拆分与 push 前三路独立审计（[发布记录](../reports/2026-12-10-v0.20.2-release.md)、[T12 报告](../reports/2026-12-10-chunked-aead.md)）。
- **CI QUIC 回环超时修复（2026-12-10/11，三层递进）**：① `23a5d6f` 拆分 `QUICListener` 后 `NetworkListener<QUIC>.run` 连接处理器闭包未 `await` 即提前返回，框架（T8 探针语义：处理器返回即拆连接）拆掉活会话——改为 `await engine.adopt(...)` 并在 `QUICListener.close()` 清理未交付引擎（`d2b5b5d`）。② `inboundStreams` 桥接对任务取消响应滞后数秒、处理器被占住拖慢重连——adopt 处理器改等一次性 `AdoptGate`（close 即返回，框架随即拆连接；`9b56228`）。③ **根因收口（`baca979`）**：`NetworkListener` 默认 `newConnectionLimit=1`（承袭 `NWListener`），一条连接拆除未完成时后续连接只完成传输握手、不派发处理器——重连「握手成功但 authChallenge 永不到来」；放宽至 16。三步后 macos-26 runner 上连败 4 轮的重连用例首次通过。**剩余**：runner 高负载窗口存在跨用例的环境级抖动（第 5 轮 3 个互不相干用例超时、含非 QUIC 的真 socket 帧化用例，全程 85s vs 常态 48–74s；本地同代码全量 + 压测 25 轮全绿）。**处置（2026-12-11 用户拍板）**：ci.yml 的 XCTest 步骤对本批实际失败过的 5 个时敏用例加 `--skip` 隔离（重连、流错误结构化日志、并发控制面发送、四流并发、helper 真 socket 帧化），开发机 `./scripts/test.sh` 不带参数仍全量执行（344/1/0）；恢复条件——runner 平稳后移除 skip、或迁 `macos-26-large`/nightly 工作流承载全量。

当前开放项（截至 2026-12-10）：

| 事项 | 当前状态 | 说明 |
|---|---|---|
| T12 双端实跑收益复测 | 待实机窗口 | 验证 0.20.2 双端升级后 6K 会话内存压力下的客户端 RSS 曲线 |
| 实验 C（6K 原生 Hybrid444 vs ProRes 422） | 移交用户线下自验 | 编码栈维持 ProRes / HEVC / Hybrid 三栈并存（[门禁报告](../reports/2026-12-08-perf-slimming-gate.md) §4） |
| 夜间长跑窗口（0.20.x） | 待排期 | 0.20.1 已完成 65s 6K 压测；完整夜间长跑待排期 |
