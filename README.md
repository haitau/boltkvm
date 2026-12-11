# BoltKVM

**简体中文** | [English](README_EN.md)

两台 macOS 设备之间的低延迟屏幕控制工具。一个应用包含两种角色：**被控端**（共享屏幕，支持无显示器的无头 Mac）和**主控端**（在窗口或全屏中操作对端屏幕）。推荐通过雷雳网桥（Thunderbolt Bridge）直连，无需中继、账号或外网连接，两端凭同一个连接密码即可完成认证与加密通信。没有雷雳线时，被控端在同一网段的有线以太网（含 USB 网卡）上会自动监听（0.18.0 起，见「已知限制」的带宽与安全提示）。

## 核心指标

- **像素等价**：支持按被控端虚拟屏真实像素（2× backing）传输与渲染，文字清晰不发糊。
- **低延迟交互**：解码链路（采集→解码）P95 < 33 ms；GUI 呈现（采集→上屏，不含输入反向上行）P95 < 50 ms。
- **音频隔离**：主控端没为该主机选择音频时，服务端不采集、不发送、不暂停、不静音被控端的任何播放；选中音频后，服务端静音被控端的本地输出但**继续播放源**，声音只从主控端出来。关闭主控窗口时，主控端先暂停被控端 Now Playing，服务端**尽力确认**播放器停止后再恢复本地输出；确认依赖 MediaRemote，播放器不响应时最多等 1.5 s 加 0.5 s 静音宽限、然后照常恢复（此时可能有短暂外放，见「已知限制」）。主控端换耳机/拔插输出设备时，主控端整机输出立即静音、被控端 Now Playing 暂停，设备稳定后再恢复主控端系统声音；被控端媒体不自动恢复。
- **单向控制**：主控端仅捕获输入与渲染画面，被控端仅采集屏幕与注入输入，从拓扑上避免双向互控回环。
- **断线自动重连**：被控端重启采集子进程（改分辨率、升级）或链路短暂中断时，主控端窗口自动重连并显示重连次数，不再停在最后一帧；错误密码仍然直接报错，不会无限重试。

## 下载与安装

最新发布包见 [Releases](https://github.com/haitau/boltkvm/releases)，每次发布附带 `BoltKVM-<版本>.zip` 与同名 `.sha256`。当前最新发布为 **v0.20.2**（2026-12-10，内存病理收尾版）：T12 分片 AEAD（解密侧大帧 256 KiB 分片密封 + 池化接收缓冲，分配有界；旧端混连自动回退整帧格式），五大文件外科式拆分（零行为改动，经 push 前三路独立审计），审计整改（错误路径回池、池策略加固、socketpair 三场景 E2E）；实测与审计结论见 [v0.20.2 发布记录](docs/reports/2026-12-10-v0.20.2-release.md) 与 [T12 报告](docs/reports/2026-12-10-chunked-aead.md)。此前 v0.20.1（卡顿修复版：6K 会话物理内存 15.9 GB → 410.9 MB、QUIC 会话产品化、建连超时覆盖四流建流）见 [v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md)。此前 v0.20.0（T1–T3 性能栈：TCP writev 零拷贝、硬件 AES-256-GCM 协商、QUIC 单层去重；主控端三面板迁 SwiftUI；实机缺陷修复链）见 [v0.20.0 发布记录](docs/reports/2026-12-10-v0.20.0-release.md) 与 [性能门禁报告](docs/reports/2026-12-08-perf-slimming-gate.md)。此前 0.19.0（10x 升级 T1–T11：传输安全与零拷贝热路径、认证缓存与固定盐默认拒绝、全屏 HUD、门控虚拟屏热切、UDS 控制面、硬件光标同步、脏矩形混合编码 `--codec hybrid`、QUIC 四流与 Bonjour（`--transport quic/auto`，默认仍 TCP）、Promise 懒拉取剪贴板与流式文件）的压测事故与标定记录见 [2026-12-07 Spike 报告](docs/reports/2026-12-07-m3-spikes.md) 与 [热切 panic 报告](docs/reports/2026-12-07-vd-modeswitch-panic.md)。

```bash
V=0.20.2
unzip BoltKVM-$V.zip -d BoltKVM-$V
shasum -a 256 -c BoltKVM-$V.zip.sha256
open BoltKVM-$V/BoltKVM.app
```

发布包为 ad-hoc 签名，首次打开需在「系统设置 → 隐私与安全性」中放行；需要长期稳定的 TCC 授权时，按下方「权限要求」生成并信任本地证书后自行打包。也可以按「快速开始」从源码构建。

## 实测结果

> 证据边界：各指标以**最近一次**对应测量窗口为准（行内标注日期），原始数据与
> 测量条件见所链报告；2026-10-23 为 v0.13 时代单窗口（45–60 s × 三轮，
> 低动态桌面）基线，其后 0.19/v0.20 系列性能改造的实测见 12 月各报告。

| 指标 | 目标 | 实测 | 测量窗口 |
|---|---|---|---|
| 像素等价 | SSIM > 0.98 | SSIM 0.984（文字区 0.990） | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)） |
| 解码吞吐 / 帧率 | 60 fps | 6K ProRes 实机会话 **59.4 fps**（render.win，TCP）；GUI 到帧泵送渲染 60.0 fps | 2026-12-10（[v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md)）/ 2026-10-23 |
| 解码链路延迟 | P95 < 33 ms | P95 **25.4–27.0 ms** | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)；后续版本无专项复测） |
| GUI 采集→上屏延迟 | P95 < 50 ms | P50 **31.0 ms**、P95 **33.2 ms** | 2026-10-23（[B5 报告](docs/reports/2026-10-23-b5-latency.md)；后续版本无专项复测） |
| 内存占用 | 有界、无病理增长 | 65s 6K ProRes 会话客户端物理内存 **410.9 MB、0 Swap**（修复前 15.9 GB）、活堆 24.8 MB | 2026-12-10（[v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md)） |
| 加解密吞吐 | — | 4 MiB 帧硬件 AES-256-GCM 整帧 seal **0.53 ms** / open 0.58 ms（分片 0.59 / 0.68）；相对 ChachaPoly 基线 8.66× | 2026-12-10（[T12 报告](docs/reports/2026-12-10-chunked-aead.md)）/ 2026-12-08（[性能门禁](docs/reports/2026-12-08-perf-slimming-gate.md)） |
| 传输（1GbE 饱和下控制面） | — | P95 **QUIC 11.7 ms** vs TCP 46.2 ms（干净稳态两栈一致） | 2026-12-08（[性能门禁](docs/reports/2026-12-08-perf-slimming-gate.md) 实验 B） |
| 稳定性 | 8 小时不断连 | 8h00m01s：0 断连、0 解码失败、0 看门狗重建 | 2026-10-23（0.20.x 夜间长跑待排期，见 [open-items](docs/plans/open-items.md)） |
| 音频 | 默认零字节 | 默认不传；`--audio` 开启后 48 kHz 双声道，16-bit 1.54 Mbps 或 24-bit 2.30 Mbps（已实测，路由切换/关窗暂停见 0.14+ 修复链） | 2026-10-23 起持续验证（[音频路由报告](docs/reports/2026-10-26-audio-route-and-fullscreen-chrome.md)） |
| 输入连续性 | 8 小时不丢事件 | 8h 466 次转发、tap 失效 0（CLI）；GUI 客户端 8h 长跑用户确认（2026-10-28） | 2026-10-23/28 |

解码链路与 GUI 呈现链路分开统计：解码链路 P95 在 27 ms 以内；GUI 渲染采用到帧即时触发 `MTKView.draw()` 的泵送模式，消除了等待显示刷新周期的排队开销。0.19–0.20.2 的性能改造实测（writev 零拷贝、硬件 AES-GCM、内存病理修复、分片 AEAD）见 [性能门禁报告](docs/reports/2026-12-08-perf-slimming-gate.md) 与各发布记录。

## 架构

```text
[被控端]                                          [主控端]
虚拟显示（应用默认 3008×1692 逻辑 @2x → 6016×3384 像素，可配；CLI 默认采集 3840×2160、逻辑 1920×1080）
        │
ScreenCaptureKit 采集
        │
VideoToolbox 硬编（ProRes / HEVC / Hybrid）── TCP / QUIC ──► VideoToolbox 硬解
                                      (雷雳桥直连 / 有线回退)         │
CGEvent 注入                   ◄── 输入与音频 ──────── CGEvent/NSEvent 捕获 + Metal 上屏
```

- **传输与安全**：默认裸 TCP + 20 字节大端帧头（启用 `TCP_NODELAY`，写路径 `writev` 零拷贝直发）。挑战-应答认证通过后，双方通过 X25519 交换临时公钥，结合预共享密钥经 HKDF-SHA256 派生会话密钥，具备前向保密能力。TCP 会话加密算法在 X25519 升级时协商：双端支持则用硬件加速 AES-256-GCM（4 MiB 帧实测比 ChaCha20-Poly1305 快 8.66×），任一端不支持自动回退 ChaCha20-Poly1305；帧头作为 AAD。双端支持分片 AEAD 时（同一能力协商），≥256 KiB 的大帧按 256 KiB 分片独立密封（逐片计数器 nonce 与 tag，帧头+分片序号作 AAD），配合主控端池化接收缓冲（`FrameBufferPool`），消除内存压力下整帧解密新分配触发的页错误风暴；任一端不支持则保持整帧密封格式。
- **可选 QUIC 四流传输（macOS 26+）**：通过 `--transport auto|quic` 或主控端主机编辑器按主机选择（默认仍为 TCP）。将控制、音频、视频、大载荷（剪贴板/文件）隔离到四条独立 QUIC 双向流，消除大文件传输对输入/心跳的队头阻塞；链路强制 TLS 1.3 单层加密（移除应用层重复 AEAD，保留 PSK 认证门卫）。GUI 启动的被控端默认开启 `--transport auto --advertise`，自动共存监听 TCP 与 QUIC 并广播 Bonjour。
- **视频编码**：默认使用 ProRes 422（[ADR-0003](docs/adr/0003-prores-422-primary.md)），可通过 `--codec hevc` 切换为 HEVC，或 `--codec hybrid` 启用脏矩形混合编码（全屏 HEVC + 局部高频补丁）。服务端启动时会先用「必须硬件」参数探测编码器：确认拿到硬编才继续；ProRes 硬编引擎只在 M1 Pro/Max/Ultra 及之后的 Pro 级芯片上存在，基础款 M1/M2/M3 会得到明确的日志与客户端提示（回退软编，高分辨率丢帧），不再静默降级。客户端同样探测 ProRes 硬解并记录。HEVC 模式下，客户端解码队列拥塞丢帧或解码失败时，会向服务端请求立即强制关键帧（`requestKeyframe`，300 ms 限流），把花屏窗口从「到下一个 IDR（约 1 s）」缩短到单帧；ProRes 帧间独立，不做此请求。

## 应用模式（推荐）

```bash
./scripts/install-app.sh    # 编译 release、签名、安装到 /Applications 并启动
```

首次启动选择角色，后续可在顶部菜单「角色」中切换。只组装 `dist/BoltKVM.app`、不安装时用 `./Packaging/build-app.sh`。安装脚本只在安装过程中用 `/Applications` 下的临时目录暂存旧版，失败时恢复、成功后删除，不会留下 `.bak`；签名优先使用本机稳定的 `BoltKVM Local` 证书。

单个应用包支持两种运行角色：

**被控端**（菜单栏常驻，无主窗口）

- 设置面板显示分辨率、画面质量、端口、连接密码与指纹、服务状态，并在标题栏/面板右上角显示版本与构建号；连接列表、主控窗口标题和应用菜单也显示版本，并提供权限设置与日志入口；
- 屏幕采集与虚拟屏创建由应用包内的 `boltkvm-server` 子进程执行，子进程异常退出后 3 秒自动重启；
- 点击「重新生成密码…」会生成新口令并重启服务，旧密码立即失效。

**主控端**（单窗口，v0.20.0 起主机列表、主机编辑与被控端设置三面板迁至 SwiftUI）

- 启动后显示被控端列表（含局域网 Bonjour 附近发现）并自动选中上次所选的条目（首次使用尚无记录时不选中），双击或回车即可连接；点击「编辑」可按主机配置名称、地址、端口、分辨率、连接密码、色彩模式、传输层（`TCP / QUIC / auto`）及键鼠/音频/剪切板开关；
- 连接后窗口按 **1:1** 适配（一个码流像素对一个物理像素）：屏幕放得下就直接 1:1，放不下则按可见区域等比缩小，工具栏尾部显示缩放百分比（仅缩放时显示）；全屏（⌃⌘F）在尺寸匹配的屏幕上就是 100%，文字最清晰；
- 工具栏居中提供「调度中心」与「桌面」两个远端系统操作（后者按下后变成「还原窗口」，再按一次恢复原来的窗口）；最右侧实时显示 `fps · Mbps` 与当前生效传输层（`TCP` / `QUIC`）；
- 全屏下使用顶边悬浮胶囊 HUD（自动隐藏，指针在屏幕顶边停留片刻后浮现，显示操作按钮、传输层标识与实时指标），不挤压或重新缩放远端画面；
- 关闭视频窗口即断开连接并返回主机列表；若正在转发该主机音频，先发 `pauseMedia` 暂停被控端 Now Playing，服务端尽力确认停止后恢复被控端输出（播放器不响应 MediaRemote 时最多多保持 0.5 s 静音宽限后照常恢复，见「已知限制」）；
- 仅当鼠标指针位于画面区域内时转发键鼠事件。指针移出画面、窗口失焦或连接断开时，已按下的按键与鼠标键会自动抬起；每次按键注入前也会按事件携带的修饰键掩码对齐远端状态，防止修饰键卡死。为该主机开启音频并播放时，键盘上的音量加/减/静音键保留在主控端，用来调整本地输出，不再发给被控端；未选音频时仍照常转发。

### 色彩模式

主控端「编辑 → 色彩」有两种选择，改动会随 `config` 包发给服务端：

| 模式 | 采集 | 编码 | 码率（6016×3384 桌面） | 适用 |
|---|---|---|---|---|
| 标准（默认） | 8-bit 4:2:0 BT.709 | ProRes 422 | 静态桌面实测 ~1.1–1.9 Gbps；满动态内容按 Apple 目标码率公式估算可达 ~2.9 Gbps | 日常使用（雷雳桥直连） |
| 广色域 | 10-bit 4:2:2 Display P3 | ProRes 422（P3 标记） | ~1.85 Gbps（静态桌面实测） | 渐变更平滑；直接采集真实 P3 显示器时才有广色域 |

码率是 ProRes 422 的 VBR 特性：静态桌面（如编辑器、终端）只占低码率档，全屏视频、滚动相册、3D 应用会逼近上表估算上限——该场景未经双端实测（8h soak 用的是 `inputprobe` 鼠标微移），是当前已知的测量边界而非已验证能力。

需要说清楚的是：服务端用**虚拟屏**时，虚拟屏的帧缓冲本身是 sRGB（实测：该显示空间里的纯红转换到 P3 是 `0.918 / 0.200 / 0.139`，正是 sRGB 红），所以广色域模式在这一层**不会**增加色域，只能减少一次中间量化；真正的广色域收益出现在 `--display-id` 直接采集物理 P3 显示器的场景。两者的差别在客户端工具栏尾部显示为 `P3` 标识。

补充：ProRes 422 在线路上本来就是 10-bit 4:2:2，客户端对 ProRes 一律按 10-bit 解码（标准模式也不例外）；表中的 8-bit 指采集端像素格式，HEVC 路径仍是 8-bit 4:2:0。

界面支持中英双语，自动跟随系统语言（词表位于 `Packaging/Resources/{en,zh-Hans}.lproj/Localizable.strings`）。

## 权限要求

| 角色 | 所需权限 | 用途 |
|---|---|---|
| 被控端 | 屏幕录制 | ScreenCaptureKit 采集屏幕，缺失时无法启动服务 |
| 被控端 | 辅助功能 | CGEvent 注入键鼠事件，缺失时仅可看画面、无法控制 |
| 主控端 | 本地网络（macOS 15+） | 访问雷雳网桥或局域网地址；缺失时系统直接返回 `No route to host` |

主控端应用使用窗口内 `NSEvent` 本地监听捕获键鼠，无需申请「输入监控」权限（仅 CLI 全屏 `--input` 模式使用 `CGEventTap` 时需要输入监控权限）。

**⌃⌥←/→ 切换被控端虚拟桌面**：会话中（窗口模式要求指针在画面内）按下 ⌃⌥←/⌃⌥→，客户端翻译为语义命令发给被控端切空间，不走裸键转发——被控端 Dock 会无视缺 SecondaryFn 位的合成 ⌃箭头（2026-12-02 于 macOS 27.2.1 实测）。**Ctrl+←/→ 保持主控本机切桌面行为不变**：它是系统热键，本就不进入本地监听，也是远控时用键盘切回主控桌面的既定出口；两种模式下行为一致。

被控端设置面板固定显示两个独立按钮：「屏幕录制权限…」和「辅助功能权限…」，分别打开系统设置中对应的页面；菜单栏也有同样两项，并用勾选状态显示当前是否已授权。任意一项缺授权时状态点变橙，不会因为另一项已授权而隐藏入口。

打包脚本会优先使用本机稳定的 `BoltKVM Local` 证书；没有该证书时才回退 ad-hoc 签名（`-`）。ad-hoc 每次重编译都会改变二进制 `cdhash`，导致 macOS TCC 将其视为新应用并要求重新授权；稳定证书可让屏幕录制/辅助功能授权跨重编译保留。首次使用可生成并信任：

```bash
./scripts/make-signing-identity.sh                                  # 生成并信任 "BoltKVM Local"
./scripts/install-app.sh
```

`install-app.sh` 会比较新旧应用的设计要求（designated requirement）：签名身份没变时保留现有 TCC 授权；首次安装、ad-hoc 切换为稳定证书、或 `--reset-permissions` 时，只清除本应用 `ScreenCapture` / `Accessibility` 两项旧记录，再启动应用让你重新勾选。等价的命令是：

```bash
tccutil reset ScreenCapture io.github.boltkvm
tccutil reset Accessibility io.github.boltkvm
```

如果系统设置里的开关看起来是开的、但应用仍报未授权，先退出应用，在菜单栏选择「重置权限并重新授权…」，或执行上面的命令，再重新打开应用授权。TCC 授权本身不能由脚本代替用户点击，脚本只能清除不匹配的旧记录。`deploy-app.sh` 在被控端做同样的签名比较和重置。

应用图标由 `swift scripts/make-icon.swift Packaging/AppIcon.icns` 生成。

## 快速开始

### 1. 构建与部署

```bash
./scripts/install-app.sh
```

这会把最新构建直接安装到本机 `/Applications/BoltKVM.app` 并启动；安装失败会从临时暂存恢复旧版，成功不会在 `/Applications` 留下 `.bak`。两台 Mac 各自运行一次即可；若被控端已配置 SSH，可执行 `./scripts/deploy-app.sh <被控端地址>` 自动完成打包、上传、停旧进程与启动。

### 2. 配置被控端

首次打开选择「作为被控端」，在面板中分别点「屏幕录制权限…」和「辅助功能权限…」，授予两项权限后重开应用（两项都必须授权：屏幕录制负责采集，辅助功能负责键鼠注入）。

首次启动会在 `~/.boltkvm-key`（权限 0600）自动生成 8 位连接密码，并在面板底部展示：

```text
连接密码 abcdefgh（主控端填一次即可） 指纹 E0AF 9869 0698 8829
```

要在被控端应用模式下开启音频转发，可在被控端执行：

```bash
defaults write io.github.boltkvm server.audio -bool true
```

然后在菜单栏停止再启动服务即可生效。

**新主控端没有为该主机选择音频时，服务端不会采集/发送音频，也不会暂停任何播放器。** 主控端在 config 第 7 字节明确声明：1 = 选中播放、2 = 未选、3 = `--audio-record` 仅录制；旧客户端发 0，服务端保持旧的“服务端决定”行为（仍按 `--audio` 采集发送，旧客户端自己不播放）。选中音频后，客户端收到第一个音频包时发送 `muteLocalOutput`，服务端用 `AudioOutputMute` 静音本机默认输出，但**选中本身不暂停 Now Playing**：源继续播放，ScreenCaptureKit 在设备静音之前取音，所以主控端仍能听到完整声音。关闭主控窗口时客户端先发 `pauseMedia`；服务端在 session 结束时兜底暂停，尽力确认 Now Playing 停止后恢复保存的静音/音量状态（确认失败时保留 0.5 s 静音宽限再恢复）。

主控端正在播放转发音频时，如果默认输出设备发生变化（蓝牙耳机开关、有线耳机插拔），客户端会立即停止本地转发播放并静音**主控端整机默认输出**（不只是 BoltKVM 播放器），同时向服务端发一次 `pauseMedia`，服务端用 MediaRemote 暂停当前 Now Playing 应用。设备稳定后客户端重建一次音频图，2.5 s 后恢复主控端系统输出；被控端媒体保持暂停，不自动恢复。多个 CoreAudio 通知会合并，不会连续发暂停；日志为 `muted Pro system output during route change` 与 `output route changed; asked server to pause media`。

`--local-mute` 仍是显式 opt-in；客户端选音频时走同一套 `AudioOutputMute`，但由协议命令触发。若旧进程被强杀，下一次启动仍会读取 `~/Library/Application Support/BoltKVM/mute-state.json` 恢复。音频线格式在认证后协商：服务端在 authOk 中带 24-bit 能力位，客户端在 config 中请求 packed int24；没有该能力位的旧端自动回退 48 kHz / 16-bit。两种格式都是双声道，int16 约 1.54 Mbps、int24 约 2.30 Mbps；96 kHz 未实现。24-bit 解码到 float32 后交给混音器，避免 int32 播放连接在当前 macOS 上返回 -10868。

### 剪切板同步

两台机器连上后，剪切板默认双向同步：

- **文本与富文本**：`public.utf8-plain-text`、`public.html`、`public.rtf`；富文本同时带纯文本回退；
- **图片**：`public.png`，只有 TIFF 时先转 PNG；
- **文件与文件夹**：传内容而不是路径。接收端落到 `~/Downloads/BoltKVM Clipboard/`，同名自动加序号；逐文件/逐条目 SHA-256 校验；符号链接暂不支持——发送端跳过含 symlink 的目录。T11 起（2026-12）：会话开始时两端互发能力通告，对**支持懒拉取的对端**，大条目（>256 KB）只发元数据（transferID/UTI/文件名/总大小），文件夹改为相对路径清单 + 逐文件直写接收端 staging 目录（流式 SHA-256、断线清理），真正的字节只在**对端用户实际粘贴时**才经 `clipboardRequest` 按需拉取——复制动作本身零字节传输；zip 打包/解包与 zip 条目安全检查全部改为进程内实现（Compression 框架 + 直接解析 central directory），不再拉起 `/usr/bin/ditto` / `/usr/bin/unzip`，限速 `usleep` 亦已移除（分块异步发送 + 传输层背压）。对**未通告能力的旧版本对端（如 v0.18.0）**，线格式保持完全不变：仍然走「ditto 风格 zip 经 fileTransfer 包」的旧路径（zip 由进程内写入器产出，容器与条目布局同 ditto，可被旧端解包）；发现 symlink 条目依旧在解压**前**拒收，解压后还会再查一次落盘结果；
- **接收配额**：清单声明的每个文件大小会在**每个 chunk** 到达时校验，超出声明的分块会立即中止传输并通知对端，不会被「先写满磁盘、结束后才发现」；
- **安全边界**：跳过 `org.nspasteboard.ConcealedType` / `TransientType` / `AutoGeneratedType`（密码管理器常用这些类型）；只同步剪切板内容，不模拟 `⌘V`，也不会自动粘贴；
- **防回环**：`NSPasteboard.changeCount` 加内容 SHA-256，避免两端把同一份内容反复传；
- **通用剪贴板**：带 `com.apple.is-remote-clipboard` 的条目直接跳过。这类内容已经由 Handoff 从你的其它 Apple 设备送达本机，BoltKVM 再去读只会让 macOS 后台向远端取数据，弹出「Pasting From …」进度窗；写回剪贴板时统一使用「仅本机」（`currentHostOnly`），BoltKVM 同步过去的内容不会再被通用剪贴板广播回对端，避免两边来回弹窗；
- **粘贴仍弹「粘贴自 xxx…」或卡顿**：这不是 BoltKVM 链路的问题，是 macOS **通用剪贴板（Handoff）**在抢粘贴。同一 iCloud 账号、蓝牙/Wi-Fi 开启的设备之间，任何一次复制都会让 macOS 往其它设备塞一个「远程承诺条目」；粘贴时若该承诺条目是剪贴板最新项，macOS 会绕开本机已有的同步内容，改走蓝牙/局域网远程取数——慢、卡界面，macOS 27 上还有概率不返回（系统级 bug，多方复现）。两端日志出现 `clipboard: skipped Universal Clipboard item` 即说明该条目在干扰。BoltKVM 不能替系统关掉这个通道，但可以在**被粘贴卡住的这台 Mac** 上只关闭通用剪贴板（不影响 App 接力；代价：该机与 iPhone/iPad 的通用剪贴板同时失效）：

  ```bash
  defaults write com.apple.coreservices.useractivityd ClipboardSharingEnabled -bool false
  killall useractivityd    # 守护进程由系统按需自动重启
  ```

  恢复把 `false` 改回 `true` 再执行一次即可。BoltKVM 自身的剪切板同步不受影响：内容始终走自己的加密链路秒传到本机剪贴板，关掉通用剪贴板后粘贴直接读本地，弹窗消失；
- **开关**：主控端「编辑被控端」里的「剪切板」复选框，或 `defaults write io.github.boltkvm client.clipboard -bool false`；被控端可加 `--no-clipboard`；
- **容量**：非文件项默认单次 ≤512 MB（`client.clipboardMaxMB`），文件传输默认按「可用磁盘 − 20 GB」收紧、不设固定 2 GB 上限；需要更紧的上限时设 `client.clipboardMaxGB`，服务端对应 `server.clipboardMaxMB` / `server.clipboardMaxGB`。这些值都只是安全阀，不是链路带宽上限；
- **断线**：未完成的文件先写入接收目录下的 `.incoming-*`，失败或断线会清理，不会把半个文件留在最终位置。

### 3. 配置主控端

首次打开选择「作为主控端」，点击「添加被控端」填写名称、被控端的雷雳网桥 IP 或有线局域网 IP、端口（默认 7474）及上述 8 位连接密码。被控端菜单栏会显示它实际监听的接口与地址（如 `en7 192.0.2.20 · 端口 7474`），照抄即可。

- **8 位连接密码**：由小写字母与数字组成（剔除易混淆的 `0/o/1/l/i`），输入时自动忽略大小写、空格与连字符；通过 PBKDF2-SHA256（60 万次迭代，OWASP 口令存储建议）拉伸为 32 字节密钥。0.17 起每个部署在首次生成/升级口令时产生**独立随机盐**（存于 `~/.boltkvm-key` 第二行），认证挑战随握手把盐发给客户端派生，跨部署预计算失效；旧客户端走兼容路径（固定盐）仍可认证，服务端日志会标注兼容命中。两端同版时面板指纹一致；跨版本混连可认证但旧端指纹显示按旧派生，建议同版。
- **256 位静态密钥**：对安全性要求更高时，可在被控端面板点击「256 位密钥…」生成 64 个十六进制字符（256 位）的随机密钥，整段复制粘贴到主控端密码栏即可；
- **指纹核对**：两端显示的 16 位十六进制指纹（SHA-256 前 8 字节）一致即表示密钥匹配；
- **凭据存储**：主控端密码按主机保存在 `~/Library/Application Support/BoltKVM/keys/`（权限 0600），不经过系统钥匙串，避免重签名后频繁弹出钥匙串授权框。

**注意**：连接地址请填写雷雳网桥的字面 IP，不要填主机名（本机代理软件可能将主机名劫持为 fake-ip 导致连接被重置）。

### 零配置发现（同机一行）

被控端开启 QUIC 共存监听（`--transport auto`，GUI 启动的被控端默认如此）后会在局域网广播 `_boltkvm._udp`；主控端打开主机列表时自动浏览，列表中出现「（附近）」行并标注链路类型、QUIC 能力与指纹前缀。同一台机器**只占一行**：发现行解析出的地址与保存行一致，或指纹前缀与保存行记录的一致（握手成功、或在附近行上按「+」保存时记下），都会把发现信息并到保存行上显示「在线 · 链路 · QUIC」，不再单独出现一条（附近）——手动加过的机器不会又以「附近」的名义出现第二次。Wi-Fi/未知链路的发现行仍会展示但标注「不自动直连」，绝不参与自动选择。

### 4. 建立连接

双击列表中的被控端或点击「连接」。在主机编辑面板修改分辨率后，下次连接时服务端会自动按新尺寸重建虚拟屏；画面质量（「标准」限制最大宽度 3840，「清晰」按 2× 真实像素传输，自定义逻辑宽超过 4096 时码流宽以 8192 为上限）在被控端菜单栏或设置面板中切换。

分辨率预设由被控端菜单、设置面板和主机编辑面板共用同一份目录：前两项是本项目的两个目标尺寸 3008×1692（雷雳桥 / 32 寸显示器）与 1728×1117（MacBook Pro 内置屏），之后是 1920×1080、2560×1440、2880×1620、3840×2160；自定义尺寸会加入本机目录，服务端菜单也会列出当前自定义尺寸。自定义项只存在当前 Mac 的偏好设置里，不会自动同步到另一台机器。

## 命令行工具（CLI）

`boltkvm` 提供与 GUI 共用核心库的命令行入口，适用于脚本化验证与长跑测试：

```bash
# 启动被控端服务
.build/release/boltkvm server --width 3840 --height 2160 --port 7474 --seconds 0

# 启动主控端（全屏渲染 + 键鼠转发 + 自动重连）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 28800 \
  --render --switch-mode --input --reconnect

# 握手后发一条语义命令后退出（验证用：1=调度中心 2=显示桌面 4=切左空间 5=切右空间）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 6 --remote-action 5

# 运行测试套件（含全部 XCTest 单元测试；仅装 CLT 的机器会自动回退到 CLI 自测）
./scripts/test.sh

# 协议与加密自测（无需任何系统权限）
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest

# 本地诊断工具
.build/release/boltkvm displays      # 查看当前显示器状态、逻辑与像素尺寸
.build/release/boltkvm doctor        # 检查 TCC 权限状态
.build/release/boltkvm keygen        # 生成连接密码并打印指纹
```

常用服务端参数：

```bash
--virtual-display builtin          # 内建虚拟屏（默认）；external 使用外部已有显示器
--virtual-display-size 3008x1692   # 虚拟屏逻辑尺寸
--bind auto                        # 绑定地址选择：bridge* 雷雳桥优先；无桥时回退同机有线以太网 en*（非 Wi-Fi）；本机回环测试传 127.0.0.1
--bind <ipv4>                      # 显式指定监听地址（如局域网 IP、0.0.0.0），显式指定时不做任何回退
--transport tcp|quic|auto          # 传输层选择（默认 tcp；quic 仅 macOS 26+；auto 为 TCP+QUIC 共存监听）
--advertise                        # 开启 Bonjour 局域网广播（_boltkvm._udp，仅桥/有线链路，需配合 QUIC 监听）
--audio                            # 开启系统音频采集与转发（48 kHz 双声道；协商 16/24-bit，约 1.5/2.3 Mbps）
--local-mute                       # 显式静音被控端默认输出（默认不静音；仅特殊场景使用）
--no-clipboard                     # 关闭剪切板同步（默认开启）
--clipboard-max-mb 512             # 非文件项单次上限（MB）
--clipboard-max-gb 0               # 文件传输额外上限（GB）；0 表示只按磁盘空间收紧
--codec prores|hevc|hybrid         # 编码器选择（默认 prores；hybrid 为脏矩形混合编码）
```

客户端另支持 `--transport tcp|quic|auto`（默认 `tcp`；`auto` 先试 QUIC 再回 TCP）与 `--lock-on-exit`（退出前发锁屏命令）。

长跑辅助脚本：

```bash
./scripts/soak-preflight.sh --host <地址>       # 起跑前检查 caffeinate、电源断言、端口与残留进程
./scripts/soak-monitor.sh --client-log <日志>   # 每 5 分钟采样客户端存活与延迟指标到 monitor.tsv
./scripts/rescue.sh --host <地址>               # 检查 SSH / VNC / BoltKVM 三条通道连通性
```

## 发布流程

推送 `v*` 标签即可触发 GitHub Actions 自动编译、自测、打包签名并创建 GitHub Release：

```bash
git tag v0.20.2 && git push origin v0.20.2   # 换成实际版本
```

只推送 `main` 不会触发发布——`release.yml` 仅在推送 `v*` 标签时运行；打标签前请确认 `main` 上的 CI 全绿。签名与公证机制说明见 [发布流程](docs/releasing.md)。

## 故障恢复（被控端重启后）

```text
重启 ──► SSH 就绪 ──► 自动登录进入桌面会话
                          ├─ 登录项启动 BoltKVM.app
                          ├─ 应用拉起 boltkvm-server，创建虚拟屏并监听端口
                          └─ 若停留在锁屏界面 → 通过系统屏幕共享 vnc://<地址> 解锁
```

- 执行 `./scripts/rescue.sh --host <地址>` 可一键检查 SSH（22）、VNC（5900）与 BoltKVM（7474）三条通道；
- 请通过 `BoltKVM.app` 的「开机自动启动」托管服务端，不要用 `launchd` 直接运行 CLI 二进制（`launchd` 无 GUI 责任进程身份，无法获取屏幕录制权限）。

## 已知限制

- **预共享口令权限**：持有口令即可主动连接并控制被控端（历史录制的加密流量受 X25519 前向保密保护无法解密）；口令泄露时请在被控端面板点击「重新生成密码…」。技术取舍见 [ADR-0004](docs/adr/0004-psk-over-pairing-code.md)。
- **局域网带宽与安全边界**：正式支持路径仍是雷雳网桥直连。0.18.0 起被控端在无雷雳桥时会自动回退监听**同机有线以太网**（`en*` 且媒体类型为有线，含 USB 网卡；Wi-Fi 与隧道接口永远不会被自动选中），用于「雷雳降级为有线（同一网段）」的场景。但带宽与安全边界要清楚：默认 ProRes 码流在满动态内容下可达 ~2.9 Gbps（见「色彩模式」表），超过 1GbE 与一切 Wi-Fi；音频、视频、剪贴板共用同一条 TCP，大帧会直接顶掉音频包造成抖动，剪贴板大文件也会挤压视频带宽。有线局域网场景请改用 `--codec hevc` 并降低分辨率（服务端绑定有线口且编码为 ProRes 时会打日志建议）。默认 8 位口令的安全边际按「桥上需物理接触」的威胁模型设计（[ADR-0004](docs/adr/0004-psk-over-pairing-code.md)），绑定有线局域网意味着端口对整个网段可达，建议改用面板里的 256 位静态密钥（服务端会打日志提醒）。Wi-Fi 仍不在支持范围，`--bind auto` 也不会自动选它。
- **单虚拟屏限制**：同时存在两块高分虚拟屏会导致 ScreenCaptureKit 采集帧率跌至 3–8 fps。若帧率异常，请用 `boltkvm displays` 检查并清理多余的虚拟屏进程。
- **无雷雳网桥且无有线网时**：被控端仍会创建并保持虚拟屏，远程桌面/屏幕共享下也能通过被控端菜单调整分辨率，但暂不监听端口，菜单栏显示「虚拟屏就绪，等待网络」；插上雷雳线或接好有线网后自动开始监听，虚拟屏不重建，菜单栏会改为显示实际监听的地址。这避免了子进程因绑定失败反复重启、桌面在两种分辨率之间来回跳。`boltkvm doctor` 会列出 `--bind auto` 看到的全部候选接口与最终选择。
- **残留进程冲突**：手动运行 CLI 前需确认无残留 `boltkvm server` 进程，否则新建 `SCStream` 可能挂起。
- **安全输入与锁屏限制**：系统处于锁屏或密码输入框（Secure Input）状态时，会话级事件监听会被系统拦截；锁屏解锁请使用系统自带的屏幕共享（VNC）。
- **⌃⌥←/→ 切桌面、⌃⌥↑/↓ 调度中心 / 应用窗口、⇧⌘Space 聚焦搜索**：远控会话中按 ⌃⌥←/⌃⌥→，被控端切换到左/右一个空间（走被控端 Dock 热键路径，带原生动画；服务端为合成箭头事件补 `SecondaryFn` 位，macOS 26/27 才接受）；⌃⌥↑ 打开被控端调度中心、⌃⌥↓ 打开被控端 App Exposé（合成 ⌃↓ 热键路径——B1 实测其 Dock 通知被接受但无视觉效果；两者均为开合式覆盖层，按住不重复触发）；**⇧⌘Space 打开被控端聚焦搜索**（`spotlight = 11` 语义命令；服务端发合成 ⌘Space 后用 CGWindowList 确认 Spotlight 面板出现，未出现自动退回 `open -a Spotlight`）。连按连续切换，窗口与 CLI 全屏模式同样生效。被控端的「移到左/右空间」快捷键保持默认启用即可。Ctrl+←/→/↑/↓ 与 ⌘Space 不受影响，仍是主控本机的键盘出口。客户端工具栏「快捷键」按钮（或菜单「远端 → 快捷键…」）可随时查看按键列表。实现、macOS 27.2.1 实测与兜底链见 [2026-12-02 报告](docs/reports/2026-12-02-space-switch-forwarding.md)。
- **结束会话自动锁屏**：主控端主动结束远程会话（关窗、退出客户端）时，被控端会立即锁屏（走系统级 `SACLockScreenImmediate`，锁屏而非熄屏）；掉线、崩溃不会触发锁屏。被控端面板的「断开时锁定被控端屏幕」勾选框可关闭该行为（默认开启）；CLI 默认不发锁屏命令，仅在传 `--lock-on-exit` 时于退出前发送。锁屏后重连会停在锁屏界面，解锁请走系统屏幕共享（VNC）。实现与实测见 [2026-11-15 报告](docs/reports/2026-11-15-lock-on-disconnect.md)。
- **不支持多显示器同传**：被控端仅创建并采集一块虚拟屏。
- **没有可用音频输出设备时**：开启 `--audio` 但机器没有输出设备（例如 CI runner）时，音频链路会降级为静音并记录 `audio: playback unavailable (...)`，视频与输入不受影响，服务端不再崩溃；设备稍后出现会自动重试。
- **音频输出切换/蓝牙耳机重连**：蓝牙耳机断开再连接、插拔带扬声器的显示器等导致系统默认输出变化时，客户端会立即停止本地转发播放、静音主控端整机默认输出，并通知被控端暂停当前媒体；设备稳定后只重建一次音频图（日志 `audio: playing to <默认输出设备> (...; graph #n)`），2.5 s 后恢复主控端系统声音。日志还会出现 `muted Pro system output during route change`、`media: paused the current Now Playing app`。被控端媒体不自动恢复；若某播放器不响应系统 Now Playing，暂停可能无效。
- **被控端本地静音**：主控端为该主机选择音频后，服务端日志出现 `audio: client selected audio; local output is muted`，表示默认输出被静音、Now Playing 仍在播放；关闭窗口时客户端先发 `pauseMedia`，服务端尽力确认 Now Playing 停止，确认成功时日志随后出现 `audio: Now Playing confirmed paused; restoring output` 与 `audio: restored local output ... aggregate members`，之后才恢复输出；超时未确认（播放器不响应 MediaRemote）则保持静音 0.5 s 后照常恢复，日志为 `audio: pause not confirmed; holding output mute a little longer`。主控端没选音频时不会发这条命令，也不会采集/发送音频。选音频时媒体不会因为“选中”而暂停；关窗或换主控端输出设备时才会暂停。显式 `--local-mute` 仍可用同一套 `AudioOutputMute`；若旧版本曾被 `SIGKILL` 且留下 `~/Library/Application Support/BoltKVM/mute-state.json`，新服务端启动时会先恢复并删除该标记。
- **虚拟屏创建失败**：连续重试仍拿不到虚拟屏时，服务端以退出码 3 退出并交给守护逻辑重启，不会回退去采集本地真实桌面（避免把操作者自己的桌面推给主控端）。

## 里程碑

详细背景与指标定义见 [项目设计文档](docs/design/project-charter.md)。

- [x] **M0 前置验证**：虚拟显示与雷雳链路基线（[报告](docs/reports/2026-10-21-m0-display.md)；显示层已通过，真无头拔线、睡眠/唤醒、音频可听性与物理延迟基准仍在 [未完成事项](docs/plans/open-items.md) 跟踪）
- [x] **M1 视觉等价**：采集 → 硬编 → 直传 → 硬解 → Metal 上屏（60 fps、SSIM 0.984，[报告](docs/reports/2026-10-21-m1-pipeline.md)）
- [x] **M2 输入链路**：快捷键、修饰键同步、连续滚动相位注入（[报告](docs/reports/2026-10-21-m2-input.md)）
- [x] **M3 稳定性**：权限自检、断线重连、8 小时长稳（[soak 报告](docs/reports/2026-10-22-m3-soak-8h.md)）与 CLI 8 小时输入连续性（[夜间报告](docs/reports/2026-10-22-night-run.md)）
- [x] **应用化**：单应用双角色、内建虚拟显示、多主机连接管理、可选音频、自动发布（[报告](docs/reports/2026-10-22-app-conversion.md)）

## 文档索引

- [项目设计文档](docs/design/project-charter.md)
- [未完成事项](docs/plans/open-items.md)
- [发布流程](docs/releasing.md)
- [v0.20.2 发布记录](docs/reports/2026-12-10-v0.20.2-release.md) · [v0.20.1 发布记录](docs/reports/2026-12-10-v0.20.1-release.md) · [v0.20.0 发布记录](docs/reports/2026-12-10-v0.20.0-release.md)
- [T12 分片 AEAD 与池化缓冲报告](docs/reports/2026-12-10-chunked-aead.md)
- [性能门禁与代码瘦身报告](docs/reports/2026-12-08-perf-slimming-gate.md)
- [2026-12-07 M3 Spike 报告（QUIC / 脏矩形 / 剪贴板）](docs/reports/2026-12-07-m3-spikes.md)
- [有线局域网回退报告](docs/reports/2026-12-06-wired-lan-fallback.md)
- [空间切换与远端快捷键转发报告](docs/reports/2026-12-02-space-switch-forwarding.md)
- [断开自动锁屏报告](docs/reports/2026-11-15-lock-on-disconnect.md)
- [B5 帧率与延迟报告](docs/reports/2026-10-23-b5-latency.md) · [音频与 GUI 稳定性报告](docs/reports/2026-10-23-audio-and-gui-stability.md)
- [全部验证报告索引](docs/reports/README.md)
- [架构决策记录（ADR）索引](docs/adr/README.md)、[实施计划](docs/plans/)

## 环境要求

- macOS 15+（Apple Silicon）；可选 QUIC 四流传输需 macOS 26+（客户端/服务端在旧系统上自动使用 TCP）；
- **ProRes 默认路径需要带 ProRes 硬件引擎的芯片**（M1 Pro / Max / Ultra 及之后的 Pro 级芯片）；基础款 M1/M2/M3（MacBook Air、基础版 mini 等）没有该引擎，请使用 `--codec hevc`。服务端会自动探测并在日志与客户端状态栏提示回退；基础款芯片跑 ProRes 属于软编，6K 分辨率下无法维持 60 fps；
- 雷雳网桥（Thunderbolt Bridge）直连；同网段有线以太网自 0.18.0 起为兼容路径（被控端自动回退监听，带宽与安全提示见「已知限制」）；Wi-Fi 不支持；
- 从源码构建需安装 Swift 6 / Xcode Command Line Tools（编入 QUIC 引擎需 macOS 26+ SDK）；
- CI 与 Release 工作流均在 `macos-26` runner 上运行（部署目标仍为 macOS 15+）；工具链差异与踩坑记录见 [发布流程](docs/releasing.md)。

## 贡献指南

提交代码前请阅读 [AGENTS.md](AGENTS.md)。每个可独立交付的变更单元应确保编译与测试通过，并同步更新相关文档。

## 许可证

[MIT](LICENSE)，第三方代码许可说明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
