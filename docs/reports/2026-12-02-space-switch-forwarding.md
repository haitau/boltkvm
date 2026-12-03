# 2026-12-02 ⌃⌥←/→ 切换被控端虚拟桌面（A-7，v0.15.0）

## 背景与需求

用户日常把工作分在多个虚拟桌面（主控 Pro 与被控 mini 各自都有），习惯用 Ctrl+←/→ 切桌面。远控 mini 时按下该键，实际切的是 **Pro** 的桌面（Dock 的调度中心热键在窗口服务器层消费了事件，GUI 的 `NSEvent` 本地监听根本看不到）；期望远控时能用键盘切 **mini** 的桌面。两条硬约束（与用户往返确认后定稿）：

1. **Ctrl+←/→ 切回主控的行为必须原样保留**——「误切 Pro 桌面」客观上是远控时用键盘回到主控的既定出口，用户经常全屏使用，全屏空间里无处可点，该出口只能靠键盘；
2. 不新增配置项、不新增 TCC 权限、全屏与窗口行为一致。

交互模型经四选一确认，采纳「极简换键」（方案三）：Ctrl+←/→ 永远归 Pro，**⌃⌥←/→ 归 mini**。基于焦点的捕获（CGSSetGlobalHotKeyOperatingMode 让路）被否决——全屏下「失焦自动还原」自相矛盾（全屏空间无处可点，唯一出口键恰是被捕获的键）；显式开关被否决——多一步操作。

## 根因（两段，均已实测）

- **主控端捕获盲区**：窗口模式 `NSEvent.addLocalMonitorForEvents` 只能看到投递给本应用的事件；Ctrl+←/→ 被 Dock 注册的调度中心热键在窗口服务器层消费，不投递前台应用（Apple 事件文档明确监听器看不到 ⌘Tab 类系统消费事件）。不是事件泄漏（转发管道没有任何事件进入），是入口进不来。用户确认：按 Ctrl+←/→ 时 mini 零反应、只切 Pro。
- **被控端裸键注入无效**：mini 的 Dock 无视合成 ⌃箭头。本次在 mini（macOS 27.2.1/26B131）实测复认：通过协议触发既有 `postShortcut(.spaceRight)`（HID 系统状态源 + `kCGHIDEventTap`，即社区验证的标准姿势，参见 spacekit 对 26.5 的实测），服务端日志确认已 post（`command: posted spaceRight ⌃→`），CGS 探针显示活跃空间 **纹丝不动**（active=1 → 1）。B1 当年对 ⌃↑ 的实测结论在 27.2.1 上对 ⌃←/→ 同样成立。

## 实现（无新增配置项、无新增权限）

| 位置 | 改动 |
|---|---|
| `InputCapture.swift` `SpaceSwitchHotkey` | 纯决策助手：keyCode 123/124 且 ⌃⌥ 同时按下 → `.spaceLeft/.spaceRight`；其余（含裸 ⌃←/→、⌃⌥↑↓）一律不翻译 |
| `InputSender.sendAction` | 语义命令通道（`critical: true`，绕过 64 包丢弃上限——丢一条读作「按了没反应」） |
| `WindowInputCapture.handle` | 窗口模式拦截 ⌃⌥←/→ 的 keyDown/keyUp：发命令、本地吞掉；修饰键 flagsChanged 维持原转发；连按（含 repeat）连续切换；指针不在画面内时不拦截（与其余按键同一门槛） |
| `InputCapture.handle`（CLI tap） | 同样的翻译（tap 在 Dock 匹配之前看到事件，全屏 CLI 会话任意指针位置生效） |
| `RemoteActionPerformer.postShortcut` | 合成箭头事件补 `SecondaryFn` 位（Hammerspoon #1946 同款技巧；macOS 26/27 只接受带 fn 位的合成 ⌃箭头） |
| `CLI.runClient` + `usage` | `--remote-action N`：握手成功后发一条 command 包再退出（验证旗标，普通运行不带此行为） |
| 测试 | `SpaceSwitchHotkeyTests` 5 条：⌃⌥箭头映射、裸 ⌃箭头不翻译、单修饰键不翻译、其他按键不翻译、rawValue 4/5 钉死 |

兜底链（若 SecondaryFn 在后续 macOS 失效，按序启用）：① `osascript System Events key code`（crossdesk 2026-12-01 真机验证；但 boltkvm-server 是 background accessory，历史上自动化权限 -1743 拿不到授权提示，需先解决 TCC）；② SkyLight `CGSManagedDisplaySetCurrentSpace`（yabai/AeroSpace 同款，瞬时无动画，需可见序号→spaceID 映射并补 activate）；③ Dock 手势注入（带原生滑动动画，macOS 27 需改走 `CGEventSetHIDEvent` 的 IOHIDEvent 路径，参考 Mac Mouse Fix / dockswipe）。

## 验证（2026-12-02 夜间窗口）

- `swift build -c release` 通过；`scripts/test.sh` **117 项 / 1 skip（历史遗留）/ 0 failures**（基线 112 + 新增 5）。
- **Spike（mini，0.15.0 部署前）**：CGS 探针（dlopen SkyLight `CGSGetActiveSpace`，只读免 TCC）显示 mini 4 空间 `[1, 4, 6, 5]`。CLI `--remote-action` 驱动：
  - 旧主路径：`sent 5` 后活跃空间 1 → 1（死，复认）；
  - 补 SecondaryFn 后：`1 →(right) 4 →(right) 6 →(left) 4 →(left) 1`——双向、连按连续切、到边界不回绕（与原生一致），带原生动画。
- **最终部署**：签名身份未变、TCC 保留。预发布部署 0.15.0 (281)：mini 复测 `1 → 4 → 1` 通过；提交后重打包双端 0.15.0 (283) 复测 `4 → 6 → 4` 通过（起点因部署重启的虚拟屏重建从 1 漂到 4——B9/B11 家族的部署期现象，与本功能无关），功能侧已还原 mini 到原空间 1 并用探针确认。
- 验证工具沉淀：mini 上的 `/tmp/sp_probe`（CGS 活跃空间探针）与 CLI `--remote-action`，后续回归可直接复用。

## 未验证边界（晨检 30 秒）

- **GUI 窗口模式物理按键端到端**：夜间 Pro 处于锁屏（`CGSSessionScreenIsLocked=Yes`，loginwindow 持有 Secure Input），合成按键无法驱动 GUI，故「物理按下 ⌃⌥→ → 本地监听收到 → 命令发出 → mini 切桌面」最后一环未人工验证。该环节属非热键按键的常规投递路径（本地监听能看到一切未被系统消费的按键），风险低；路由决策已单测钉死。
- 晨检步骤：解锁 Pro → BoltKVM 连 mini → 按 **⌃⌥→**（mini 应切右，客户端日志出现 `input: ⌃⌥arrow → remote spaceRight`）→ 按 **Ctrl+→**（应切 Pro 自己的桌面，mini 不动）。若 GUI 无反应：`boltkvm inputprobe --seconds 20` 期间再按 ⌃⌥→，探针无记录即说明有第三方工具把 ⌃⌥←/→ 注册成了全局热键（Pro 上现跑着 UURemote 等，需逐一排除）。
- CLI `--input` 全屏模式的物理按键端到端同理未人工验证（tap 在热键之前，机制上不受第三方热键影响）。
- 长跑类（8 小时输入连续性）未做：本次改动只新增两条命令包路径，不触碰既有转发路径；按仓库节奏并入下次夜间长跑即可。

## 2026-12-03 增补：⌃⌥↑ 调度中心、⌃⌥↓ App Exposé

用户追加需求：远控全屏时用 ⌃⌥↑ 触发 mini 的调度中心（与 ⌃↑ 主控本机行为对称），随后追加 ⌃⌥↓ 触发 App Exposé。实现：

- `RemoteHotkeyTranslation`（原 `SpaceSwitchHotkey` 改名）新增 keyCode 126 → `.missionControl`（=1）、125 → `.appWindows`（=3）；
- 调度中心复用工具栏「调度中心」按钮已验证的 Dock 私有通知通道（`com.apple.expose.awake`，B1）；
- **App Exposé 改走合成 ⌃↓ 热键路径**：B1 实测其 Dock 通知（`com.apple.expose.front.awake`）被接受但无视觉效果（工具栏按钮因此移除），而补 `SecondaryFn` 位后的合成 ⌃箭头（←/→ 同族）2026-12-02 已实测可用，服务端 `performRemoteAction(.appWindows)` 因此去掉死路通知、直接 `postShortcut`；
- 触发策略区别：空间切换按住重复触发（连续切），调度中心 / App Exposé 是开合式覆盖层只在首按触发（`shouldFire(_:isRepeat:)`）。

测试 117 → 120 项全绿。部署边界：⌃⌥↑ 仅需客户端更新；⌃⌥↓ 需 mini 服务端同步更新（`.appWindows` 路径变更），与 GUI 物理按键端到端晨检项一起由用户择机断会话部署（当日上午 Pro 未锁屏、存在活跃会话，未自动化驱动 GUI / 未中断会话部署）。

## 2026-12-03 增补（续）：⇧⌘Space 被控端聚焦搜索 + 快捷键面板

用户追加：⌘Space 是主控聚焦搜索热键（盲区家族），远端入口定为 **⇧⌘Space**（macOS 默认无绑定，窗口/tap 两条捕获路径都可见）。实现：

- 协议新增 `RemoteAction.spotlight = 11`（A-6 追加模式，旧服务端忽略未知字节）；
- 服务端 `Shortcut` 泛化出修饰键规格（⌃+fn 箭头族 / ⌘ Spotlight / 无修饰 F11），`performRemoteAction(.spotlight)` 发合成 ⌘Space（HID 源 + HID tap）后**异步**用 CGWindowList（owner 前缀 `Spotlight`）确认面板出现，1.2 s 未出现自动退回 `open -a Spotlight`（LSOpen 免授权）再确认 1.5 s；异步执行避免阻塞注入主线程；
- 客户端 `RemoteHotkeyTranslation` 新增 `spotlightKey = 49`（⌘+⇧ 命中，翻译签名扩为四修饰键）；shouldFire 归入覆盖层（首按触发）；
- **快捷键面板**：工具栏新增「快捷键」按钮 + 菜单「远端 → 快捷键…」，非模态小窗列出全部翻译键位（⌃⌥←/→、⌃⌥↑、⌃⌥↓、⇧⌘Space、⌃⌥⌘Q、Ctrl+箭头本机保留），zh-Hans/en 双语。

测试 120 → 122 项全绿（新增 ⇧⌘Space 映射、裸 ⌘Space 不翻译、rawValue==11 钉死）。部署：双端更新（服务端 spotlight=11 + 客户端翻译）。

**Spotlight 实测两个坑（2026-12-03 上午，均已修）**：① 27 的 Spotlight 面板由 **WindowManager** 进程承载（layer 16 浮层），按 owner 前缀 "Spotlight" 永远找不到；② mini 熄屏（虚拟屏待机）时窗口 `onScreen` 标记全 false，`onScreenOnly` 检测恒空——两者叠加使首版检测必然误报"未出现"。已改为全量窗口表 + `owner == WindowManager && layer >= 16` 判定，部署后 `--remote-action 11` 日志实测 `spotlight panel visible`（检测路径生效）。**`open -a Spotlight` 在 27 上 launchd 报 RBSRequestError 5 拒绝拉起**，但请求仍会唤醒面板（layer-16 窗口实测出现）——兜底保留兼容老系统，错误码无害。未验证（需用户接会话目视）：合成 ⌘Space 对面板的开/关响应（熄屏无头环境无法目视判定）、⌃⌥↓ 的 App Exposé 视觉效果。实测遗留：熄屏前召唤的面板窗口仍挂在 mini（layer 16），用户重连后按一下 Esc 即可关闭（Esc 走常规键转发，可用）。

## 2026-12-03 崩溃修复：快捷键面板 × 鼠鬚管输入法

面板上线后用户实机即崩（查看快捷键列表时按 ⇧⌘Space，或关闭面板时）。三份崩溃报告（100956/101437/101623）同签名：主线程 `objc_release` in `AutoreleasePoolPage::releaseUntil`（pool 排空时过度释放，按压后数秒延迟崩）。根因：面板用 **NSTextView** 展示键位——NSTextView 是文本输入上下文，按键进入输入法会话；用户输入法为**鼠鬚管（Rime）**，第三方输入法与宿主的交互把 BoltKVM 带进过度释放。修复：面板行改用 `NSTextField.label`（非文本输入上下文，输入法不被咨询），窗口强引用保留 + `isReleasedWhenClosed = false` + 复用（消除局部变量 NSWindow 的双重释放风险面）。

复现矩阵（修复后 0.15.0 (289)，鼠鬚管环境，全部存活）：面板内 ⇧⌘Space ×3 + 8s 观察通过（修复前必崩）；关面板、重开 ×2 通过；会话内 ⌃⌥→ / ⇧⌘Space 翻译路径通过且 mini 日志 `spotlight panel visible`（⇧⌘Space 端到端实锤）；+10s 延迟观察通过。

## 参考

- spacekit（macOS 26.5 实测合成 ⌃箭头需 HID 源 + HID tap；26 上 Dock 仍无视普通源合成事件）：https://github.com/cehbz/spacekit
- crossdesk PR #396（2026-12-01，macOS 远控真机验证 ⌃箭头兜底链）：https://github.com/kunkundi/crossdesk/pull/396
- Hammerspoon #1946（箭头键补 SecondaryFn 位）：https://github.com/Hammerspoon/hammerspoon/issues/1946
- Jump Desktop「Send system shortcuts to the host」（业界对照：焦点即模式 + 保留本地键 + Ctrl+Option+箭头映射远程 Spaces）：https://docs.jumpdesktop.com/viewer/session/system-shortcuts/
- Apple 事件处理文档（监听器看不到系统消费的事件）：https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/MonitoringEvents/MonitoringEvents.html
