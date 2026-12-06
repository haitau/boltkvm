# 雷雳降级为有线（同一网段）兼容：绑定回退、提示与验证（2026-12-06）

## 背景

实际拓扑：两台 Mac 同时有雷雳桥（独立子网）与同一有线 LAN（mini 内置网口与主控端 USB 千兆网卡，1GbE 同网段）。此前 `--bind auto` 只认 `bridge*`，拔掉雷雳线改走有线时被控端永远不监听（菜单栏停在「虚拟屏就绪，等待网络」），即「从雷雳降级为有线还没有兼容」。本次工作让 auto 在无桥地址时自动回退绑定同机有线以太网，并补齐安全/带宽提示与状态显示。

## 变更清单

- `Sources/BoltKVMCore/Protocol.swift`：
  - `pickAutoBind(from:)` 选择矩阵：`bridge*` 带 IPv4 时行为与历史完全一致（不查 flags）→ 否则有线候选（`en<N>` 名字 + SIOCGIFMEDIA 媒体类 `IFM_ETHER(0x20)` + UP/RUNNING；全球/私网地址优先于 169.254，仅剩 link-local 时也选用——两台 Mac 裸网线直连自分配的就是它；按 en 序号确定性排序）→ 无候选抛 2002，仍走「保持虚拟屏等待网络」路径；
  - `gatherInterfaceSnapshots()`：getifaddrs 快照，en<N> 候选逐个 `queryMediaType`（SIOCGIFMEDIA ioctl，号 `0xc02c6938`）；
  - `TCPListener` 暴露 `bindKind`/`bindBaudBps`；2002 文案与瞬态注释更新。
- `Sources/BoltKVMCore/CLI.swift`：有线回退监听时打两条提示日志（端口对全网段可达→建议面板 256 位静态密钥；ProRes 满动态超 1GbE→建议 `--codec hevc` 并降分辨率）；`doctor` 列出 `--bind auto` 看到的全部候选与最终选择；usage 更新。
- `Sources/BoltKVMCore/Protocol.swift` + `Support.swift`：**顺带修复 `--seconds N` 不生效**——deadline 此前只在 `acceptAsync` 前检查，accept(2) 无限阻塞导致无客户端时进程永不退出；新增 `TCPListener.acceptOrTimeout`（poll 有界等待），`--seconds` 模式用有界分片 accept，`seconds=0` 永久模式行为不变。
- `Sources/BoltKVMCore/App/ServerAppController.swift`：菜单「监听中」显示实际绑定接口与地址（`server.status.listeningAt`，新增键，zh/en 两表同步）；「等待网络」文案去掉雷雳专属措辞。
- `Packaging/Info.plist` 版本 0.18.0；README 中英同步支持范围与提示。

## 关键实测发现（坑）

【事实】getifaddrs 对 Wi-Fi 接口（本机 en0）报告 `ifi_type == IFT_ETHER (0x06)`——「Wi-Fi 是 IFT_IEEE80211 (0xdd)」的文档假设在 macOS 实测不成立（clang 探针 + doctor 双重确认）。仅靠 ifi_type 会把 Wi-Fi 当有线候选。SIOCGIFMEDIA 读媒体类才可靠：本机实测 en0(Wi-Fi)=`0x80`(IFM_IEEE80211)、en7/en9(有线)=`0x20`(IFM_ETHER)。单元测试按实测形态钉死：`ifi=0x06 + media=0x80` 的组合必须排除，`media=nil`（ioctl 失败）不得成为候选。

## 已验证（本机，2026-12-06）

| 项 | 命令 | 结果 |
|---|---|---|
| 全量单测 | `scripts/test.sh` | 151 tests, 1 skipped, 0 failures【事实】 |
| release 编译 | `swift build -c release --product boltkvm` | 通过【事实】 |
| doctor 候选枚举 | `boltkvm doctor` | en0(Wi-Fi) 标 `wifi`、en7/en9 标 `wired`；`bind auto → bridge0 <主控端桥 IP> [kind: bridge]`——桥在时行为不变（回归）【事实】 |
| auto 监听回归 | `boltkvm server --bind auto --seconds 2 --insecure` | `listening on bridge0 <主控端桥 IP>:7474`，3.0 s 正常退出（修复前该命令挂死）【事实】 |
| loopback E2E | server `--bind 127.0.0.1 --seconds 8 --key <测试口令>`；client `--host 127.0.0.1 --seconds 4 --key <同>` | auth ok（X25519 前向保密）、decoded=58 failed=0、fps=31.8、recv p50=8.8 ms【事实】 |
| 选择矩阵 | `WiredFallbackTests` 15 例 | 桥优先 / Wi-Fi 永不选 / 未知 media 不选 / link-local 降级、仅剩时可用 / en 序号确定序 / anpi·utun 排除 / 2002 保持瞬态 / accept 超时有界 全过【事实】 |

## 双端验证（2026-12-06 19:35–19:50 回填）

### 部署与版本

- `scripts/deploy-app.sh mini`：0.18.0（build 304），输出「签名身份未变，保留现有 TCC 授权」【事实】；
- 双端版本核对：mini 与主控端 Info.plist 均 0.18.0【事实】；
- 部署后 mini helper `listening on bridge0 <mini 桥 IP>:7474`——**auto 回归：桥在时仍绑桥，wired 回退不抢占既有路径**【事实】；
- 主控端 GUI 客户端自动重连并恢复出流（重连循环无尝试上限、间隔封顶 5 s；`time sync rtt≈0.3 ms` 行证明活跃）【事实】。

### 有线网段传输/认证级 E2E【事实】

mini app 内 helper（`--bind <mini 有线 IP>` + `--virtual-display external`，不建第二虚拟屏）+ 主控端 CLI 客户端：

```
auth: key fingerprint 0B1E 31D7 4163 AB33   ← 两端一致
auth: forward secrecy on (X25519)
auth ok
client connected
```

「同一网段下有线」场景的可达性、PSK 认证、握手全部走通。主控端 CLI 客户端 Local Network TCC 预检通过（先连 mini 的 ssh 端口确认，未占用 7474）。

### 帧级有线流的边界（如实登记）

- 【事实】app 内 `boltkvm-server` 从 ssh 单独启动时 Screen Recording 前置 FAIL（`boltkvm 1001`，fail-closed 正常工作）——采集授权归因于 GUI 启动链，CLI 测试实例只能到 auth；
- 【事实】双 server 被 `~/Library/Application Support/BoltKVM/server.pid` 的 flock 单实例拦截（第一轮 19:05 实测发现）；测试窗口内 app helper 退避、GUI 持续重连，窗口结束后自动收敛（helper 绑 bridge0、GUI 重连出流）；
- 【推断】帧级有线流需要「GUI 授权 helper 绑定有线口」⇔「桥让出 auto 选择」，而双端无免密 sudo 不能临时下桥——**帧级有线流未取得**，登记为未经核实；带宽维度由 R-6（mini 网口协商 1000baseT、1GbE 线速饱和注入）与 ADR-0003 码率估算覆盖，解码/传输代码路径与桥上会话完全同一套。

### mini 实机 doctor（0.18.0 二进制）【事实】

```
bind candidate: bridge0 <mini 桥 IP>  ifi=209 media?   up
bind candidate: en0    <mini 有线 IP> ifi=6   wired     up
bind candidate: en1    <mini Wi-Fi IP> ifi=6  wifi      up   ← 内核把 Wi-Fi 报成 ifi=6，媒体类纠正生效
bind candidate: en5    169.254.x       ifi=6  media0x26 up   ← 非标准媒体类，保守排除（只认 0x20）
bind auto → bridge0 <mini 桥 IP> [kind: bridge]
```

mini 裸 CLI 二进制（即使同签名）TCC 全 FAIL——授权绑定在已安装 app bundle 上，进一步印证上一条。

## 未验证 / 边界

- 【未经核实】物理拔掉雷雳线后 auto 自动落到有线的整链：双端均无免密 sudo，不能临时 down 桥；由单测矩阵 + doctor 实机候选枚举覆盖逻辑层，2002 等待路径由既有端口占用场景覆盖。
- 【事实】iPhone USB 共享（en<N> NCM 接口）等非典型有线口若在线也会成为候选；罕见场景，接受。Wi-Fi、隧道、loopback、anpi 明确排除。
- Wi-Fi 仍不在支持范围；`--bind <ipv4>` 显式指定不做任何回退（行为不变）。
- 【事实】本机冒烟不带 `--virtual-display` 也会创建临时虚拟屏（CLI 既有行为，秒级退出恢复），验证时注意。

## 复跑命令

```bash
scripts/test.sh
swift build -c release --product boltkvm
.build/release/boltkvm doctor
.build/release/boltkvm server --bind auto --seconds 2 --insecure   # 会短暂创建临时虚拟屏
# loopback E2E（口令自定，勿用生产口令）
.build/release/boltkvm server --bind 127.0.0.1 --seconds 8 --key <测试口令> &
.build/release/boltkvm client --host 127.0.0.1 --seconds 4 --key <测试口令>
```
