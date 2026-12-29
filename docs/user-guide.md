# BoltKVM 使用指南

本指南涵盖应用模式、权限与本地签名、色彩模式、音频隔离、剪切板同步、零配置发现及远端快捷键的详细说明。

## 应用模式（单应用双角色）

首次启动 `BoltKVM.app` 时选择角色，后续可随时在顶部菜单「角色」中切换。

### 被控端（菜单栏常驻，无主窗口）

- 设置面板显示分辨率、画面质量、端口、连接密码与指纹、服务状态、版本号与构建号，并提供权限设置与日志入口；
- 屏幕采集与虚拟屏创建由应用包内的 `boltkvm-server` 子进程执行，子进程异常退出后 3 秒自动重启；
- 点击「重新生成密码…」会生成新口令并重启服务，旧密码立即失效。

### 主控端（单窗口，SwiftUI 三面板 + Metal 渲染）

- 启动后显示被控端列表（含局域网 Bonjour 附近发现）并自动选中上次条目，双击或回车即可连接；点击「编辑」可按主机配置名称、地址、端口、分辨率、连接密码、色彩模式、传输层（`TCP / QUIC / auto`）及键鼠/音频/剪切板开关；
- 连接后窗口按 **1:1** 适配（一个码流像素对一个物理像素）：屏幕放得下直接 1:1，放不下则等比缩小并在工具栏尾部显示缩放百分比；全屏（`⌃⌘F`）在尺寸匹配的屏幕上为 100%，文字最清晰；
- 工具栏居中提供「调度中心」与「桌面 / 还原窗口」两个远端系统操作；最右侧实时显示 `fps · Mbps` 与生效传输层（`TCP` / `QUIC`）；
- 全屏下使用顶边悬浮胶囊 HUD（自动隐藏，指针停留在屏幕顶部中央、胶囊对应区域片刻后浮现；顶边左右两侧不触发也不拦截点击，远端菜单栏照常可用），不挤压或重新缩放远端画面；
- 仅当指针位于画面内时转发键鼠事件；指针移出、窗口失焦或断线时自动抬起已按下的按键与鼠标键，并在每次按键注入前对齐修饰键掩码防止卡死；
- 开启该主机音频并播放时，键盘音量加/减/静音键保留在主控端调整本地输出；未选音频时照常转发。

## 权限要求与本地稳定签名

| 角色 | 所需权限 | 用途 |
|---|---|---|
| 被控端 | 屏幕录制 | `ScreenCaptureKit` 采集屏幕，缺失时无法启动服务 |
| 被控端 | 辅助功能 | `CGEvent` 注入键鼠事件，缺失时仅可看画面、无法控制 |
| 主控端 | 本地网络（macOS 15+） | 访问雷雳网桥或局域网地址；缺失时返回 `No route to host` |

主控端应用使用窗口内 `NSEvent` 本地监听捕获键鼠，无需「输入监控」权限（仅 CLI 全屏 `--input` 模式使用 `CGEventTap` 时需要）。

被控端设置面板与菜单栏均固定提供「屏幕录制权限…」和「辅助功能权限…」入口并显示勾选状态；任一缺失时状态点变橙。

### 跨重编译保留 TCC 授权

Release 预编译包为 ad-hoc 签名，首次打开需在「系统设置 → 隐私与安全性」中放行。本地源码编译若每次使用 ad-hoc 签名，二进制 `cdhash` 变化会导致 macOS TCC 要求重新授权。可一次性生成并信任本机稳定证书：

```bash
./scripts/make-signing-identity.sh    # 生成并信任 "BoltKVM Local"
./scripts/install-app.sh              # 优先使用该证书签名并安装到 /Applications
```

`install-app.sh` 与 `deploy-app.sh` 会对比新旧应用的 designated requirement：签名身份未变时保留 TCC 授权；首次安装、从 ad-hoc 切到稳定证书或传 `--reset-permissions` 时清除旧记录再启动重新勾选。若系统设置开关已开但仍报未授权，可在菜单栏选择「重置权限并重新授权…」或手动执行：

```bash
tccutil reset ScreenCapture io.github.boltkvm
tccutil reset Accessibility io.github.boltkvm
```

## 连接密码、密钥与零配置发现

- **8 位连接密码**：首次启动自动写入 `~/.boltkvm-key`（权限 `0600`），由小写字母与数字组成（剔除 `0/o/1/l/i`），输入时忽略大小写、空格与连字符；通过 PBKDF2-SHA256（60 万次迭代 + 独立随机盐）拉伸为 32 字节密钥。
- **256 位静态密钥**：有线局域网等更高安全要求场景，可在被控端面板点击「256 位密钥…」生成 64 位十六进制随机密钥，直接粘贴到主控端密码栏。
- **指纹核对**：两端展示 16 位十六进制指纹（SHA-256 前 8 字节），一致即密钥匹配。
- **凭据存储**：主控端密码按主机存于 `~/Library/Application Support/BoltKVM/keys/`（`0600`），不经过系统钥匙串，避免重签名后频繁弹窗。
- **字面 IP 建议**：连接地址请填雷雳网桥或有线网字面 IP（照抄被控端菜单栏显示的监听地址），避免填主机名被本机代理软件劫持为 fake-ip。

### 零配置发现（Bonjour 同机一行）与传输层建议

被控端以 `--transport auto`（GUI 模式默认）运行时，会在雷雳桥或有线以太网广播 `_boltkvm._udp`。主控端打开主机列表自动浏览，并将地址或指纹前缀与已保存主机匹配的发现条目合并到同一行（显示「在线 · 链路 · QUIC」），不会重复列出。Wi-Fi / 未知链路仅展示「不自动直连」，绝不参与自动选择。

> **传输层建议**：通过 Bonjour 添加支持 QUIC 的主机时默认设为 `auto`（优先 QUIC）。若在 6K ProRes 满动态场景下感到画面偶发卡顿或丢帧，建议在主控端「编辑被控端」中将传输层固定为 **`TCP`**（详见 [2026-12-11 卡顿归因报告](reports/2026-12-11-quic-video-lag-triage.md)）。

## 分辨率与色彩模式

分辨率预设由被控端菜单、设置面板和主机编辑面板共用：默认目标尺寸为 `3008×1692`（雷雳桥 / 32 寸显示器）与 `1728×1117`（MacBook Pro 内置屏），另有 `1920×1080`、`2560×1440`、`2880×1620`、`3840×2160` 及本机自定义尺寸。画质「标准」限最大宽度 3840，「清晰」按 2× 真实像素传输（上限 8192）。

主控端「编辑 → 色彩」支持两种模式（随 `config` 包下发服务端）：

| 模式 | 采集格式 | 编码 | 码率（6016×3384 桌面） | 适用场景 |
|---|---|---|---|---|
| 标准（默认） | 8-bit 4:2:0 BT.709 | ProRes 422 | 静态桌面实测 ~1.1–1.9 Gbps；满动态按目标码率估算可达 ~2.9 Gbps | 日常使用（雷雳桥直连） |
| 广色域 | 10-bit 4:2:2 Display P3 | ProRes 422（P3 标记） | ~1.85 Gbps（静态桌面实测） | 渐变更平滑；直接采集物理 P3 显示器时获得真广色域 |

说明：虚拟屏自身帧缓冲为 sRGB，因此虚拟屏下广色域模式只减少中间量化、不扩大色域；真广色域收益出现在 `--display-id` 直接采集物理 P3 显示器时（客户端工具栏尾部显示 `P3` 标识）。ProRes 422 线上本身是 10-bit 4:2:2，客户端一律按 10-bit 解码；HEVC 路径为 8-bit 4:2:0。

### 切换编码器（ProRes / HEVC / Hybrid / Hybrid-ProRes / GPU-Raw / Auto-Hybrid-ProRes）

被控端 GUI 面板的「会话档位」覆盖常见组合，改完自动重启 helper；无需再手工 `defaults write`：

| 档位 | codec / 质量 | 适用 |
|---|---|---|
| Auto | `auto-hybrid-prores` / 原生像素 | 默认档（0.30.1 起）：GPU 精确差分 + LZ4 脏块（3h50m 静置夜间长验 p95 14.5 ms、SLO 230/230；8h 60fps 动态 p95 36.7 ms、SLO 480/480），超预算回退 ProRes 422 整帧 |
| Quality | `hybrid-prores` / 原生像素 | 无损脏矩形贴片 + ProRes 422 回退（4:4:4） |
| Latency | `hybrid` / 限宽流 | 打字/小改动走 LZ4 脏矩形（到屏 P50 ~3 ms），大幅动态回退 HEVC（6K 动态编码延迟偏高） |

更细粒度的模式（`prores` 像素完美整帧、`hevc`、`gpu-raw` 裸块直传仅适合低动态）仍可用下面的高级方式设置后重启服务：

```bash
defaults write io.github.boltkvm server.codec hybrid   # 可选 prores / hevc / hybrid / hybrid-prores / gpu-raw / auto-hybrid-prores
```

### 粘贴为 Unicode 文本

主控菜单栏「管理 → 粘贴为 Unicode 文本」读取主控剪贴板的纯文本，按已提交（committed）文本经 Unicode 键盘事件注入被控端，**不走远端剪贴板 + ⌘V**：不会覆盖远端剪贴板，也不会在中文/emoji 输入法下产生中间 composition 状态。非常适合中文、emoji 与验证码等需要一次成字的内容；大段文本仍建议用剪贴板同步。

诊断：`boltkvm doctor` 输出 Metal 设备、可用 codec、当前会话档位、TCC 权限与 `--bind auto` 候选；`boltkvm selftest` 验证线格式、输入事件与 Unicode 分块边界（无 XCTest 环境也可运行）。

## 远端系统快捷键

| 快捷键 | 作用 | 说明 |
|---|---|---|
| `⌃⌥←` / `⌃⌥→` | 切换被控端左/右虚拟桌面 | 翻译为语义命令，带原生动画；`Ctrl+←/→` 保留给主控本机切桌面 |
| `⌃⌥↑` | 打开/关闭被控端调度中心 | 覆盖层开合式触发 |
| `⌃⌥↓` | 打开/关闭被控端应用窗口（App Exposé） | 覆盖层开合式触发 |
| `⇧⌘Space` | 唤起被控端聚焦搜索（Spotlight） | `⌘Space` 保留给主控本机 |
| `⌃⌘F` | 切换主控端全屏模式 | 100% 像素等价 + 顶边悬浮胶囊 HUD |

完整快捷键清单也可在主控端工具栏「快捷键」按钮（或菜单「远端 → 快捷键…」）中随时查看。实现细节见 [空间切换与远端快捷键转发报告](reports/2026-12-02-space-switch-forwarding.md)。

## 音频隔离与防外放保护

在被控端应用模式下开启音频转发：

```bash
defaults write io.github.boltkvm server.audio -bool true
```

随后在菜单栏停止并重启服务即可生效。音频线格式在认证后自动协商 48 kHz 双声道 packed 24-bit PCM（约 2.30 Mbps），旧端自动回退 16-bit（约 1.54 Mbps）。

- **默认零字节隔离**：主控端未为该主机勾选音频时，服务端不采集、不发送、不暂停、不静音任何播放。
- **选中即静音本机**：主控端勾选音频并收到首包后发送 `muteLocalOutput`，服务端通过 `AudioOutputMute` 静音本机默认输出但**保持源继续播放**（`ScreenCaptureKit` 在设备静音前取音），声音仅从主控端输出。
- **关闭窗口防外放**：主控端关窗时先发 `pauseMedia` 暂停被控端 Now Playing，服务端尽力确认停止后再恢复本地输出（播放器不响应 MediaRemote 时最多等 1.5 s + 0.5 s 静音宽限后恢复）。
- **输出设备热切换保护**：主控端蓝牙耳机重连或拔插有线耳机导致默认输出变更时，主控端立即静音整机默认输出并暂停被控端 Now Playing，重建一次音频图稳定 2.5 s 后恢复主控端系统声音（被控端不自动恢复播放）。

### 麦克风回传（Pro → 被控端）

远程会议场景（例如在 mini 上开腾讯会议、人在 Pro 前说话）可把主控端麦克风回传到被控端：

1. 主控端在主机编辑器勾选「麦克风回传」并保存（CLI 客户端用 `--mic`）；
2. 首次连接按系统提示允许 BoltKVM 使用麦克风（`NSMicrophoneUsageDescription` 已声明）；拒绝或失败只在状态行提示，不影响画面/键鼠；
3. 被控端开启音频（GUI 的 `server.audio`，或服务端 `--audio`）并安装 `BlackHole 2ch`；服务端会自动把回传 PCM 播放到 `BlackHole 2ch`，也可用 `--mic-output <设备名|UID>` 显式指定；
4. 在被控端会议软件的「麦克风」里选择 `BlackHole 2ch`。

默认关闭：未勾选「麦克风回传」/未传 `--mic` 时不采集麦克风。回传固定 48 kHz 双声道 int16，采集源是主控端默认输入设备，暂不支持指定输入设备、增益或独立静音。若被控端默认输出是包含 `BlackHole 2ch` 的多输出设备（mini 常见配置），服务端会播放到该默认聚合输出（避免直接打开成员设备导致 coreaudiod 卡住）；主控端已选音频时物理输出会被静音，`ScreenCaptureKit` 的 `excludesCurrentProcessAudio` 会排除本进程播放的回传音频，不会把主控端语音再采回主控端。

## 剪切板同步与通用剪贴板排障

两台 Mac 连接后默认双向同步剪切板：

- **支持类型**：纯文本（`public.utf8-plain-text`）、富文本（HTML / RTF，附纯文本回退）、图片（PNG，TIFF 自动转 PNG）及文件/文件夹（传内容落盘到 `~/Downloads/BoltKVM Clipboard/`，同名自动加序号，逐文件 SHA-256 校验；暂不支持符号链接）。
- **Promise 懒拉取与流式传输**：双端协商能力后，>256 KiB 大条目仅发元数据，**粘贴时**才经 `clipboardRequest` 按需拉取（复制动作零字节传输；v0.20.3 修复了大条目 Offer `totalBytes` 未计入 bundle 头导致粘贴溢出的问题，单向升级发送端即可恢复该方向粘贴）。文件夹/多文件走相对路径清单 + 进程内流式直写 staging 目录（多根默认按整批提交，重复根名直接拒绝），每个 chunk 实时校验配额与 SHA-256，断线自动清理 `.incoming-*`。**兼容矩阵**：内存条目只发给已宣告 Promise 能力（`.capability` bit0）的对端；未宣告该能力的旧对端不接收任何内存条目（发送端记录 `clipboard: peer predates promise capability; item not sent`），文件/目录同样只走流式 promise 清单，旧版 ditto zip 路径与 legacy flat 清单在 v0.19 起已移除。因此双端需 v0.19+（推荐同版本）才能互传剪贴板；大条目 >256 KiB 的双向粘贴需 v0.20.3+。
- **安全与防回环**：自动跳过密码管理器常用的 `ConcealedType` / `TransientType` / `AutoGeneratedType`；从不模拟 `⌘V`；用 `NSPasteboard.changeCount` + 内容 SHA-256 防回环，写入时标记 `currentHostOnly`。
- **开关与配额**：可在主控端「编辑被控端」勾选框或 `defaults write io.github.boltkvm client.clipboard -bool false`（服务端 `--no-clipboard`）关闭；非文件默认上限 512 MB（`client.clipboardMaxMB`），文件默认按「可用磁盘 − 20 GB」收紧（可用 `client.clipboardMaxGB` 设更紧上限）。

### 粘贴弹出「粘贴自 xxx…」或卡顿（macOS 通用剪贴板冲突）

这是同 iCloud 账号的 macOS **通用剪贴板（Handoff）**抢占粘贴所致（日志可见 `clipboard: skipped Universal Clipboard item`），并非 BoltKVM 链路问题。可在受影响的 Mac 上单独关闭系统通用剪贴板（不影响 App 接力，BoltKVM 自身加密剪贴板不受影响）：

```bash
defaults write com.apple.coreservices.useractivityd ClipboardSharingEnabled -bool false
killall useractivityd
```

如需恢复，将 `false` 改回 `true` 再执行一次即可。
