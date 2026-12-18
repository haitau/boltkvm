# CLI 工具、运维脚本与故障恢复

`boltkvm` CLI 与 GUI 应用共享 `BoltKVMCore` 核心库，适用于无头部署、脚本化验证、诊断与长跑测试。

## 常用 CLI 命令

```bash
# 启动被控端服务
.build/release/boltkvm server --width 3840 --height 2160 --port 7474 --seconds 0

# 启动主控端（全屏 Metal 渲染 + 键鼠转发 + 自动重连）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 28800 \
  --render --switch-mode --input --reconnect

# 握手后发送一条语义命令后退出（1=调度中心 2=显示桌面 4=切左空间 5=切右空间）
.build/release/boltkvm client --host <被控端地址> --port 7474 --seconds 6 --remote-action 5

# 运行测试套件（XCTest 单元测试；仅装 CLT 时自动回退 CLI 自测）
./scripts/test.sh

# 协议与加密自测（无需任何系统权限）
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest

# 本地诊断与密钥工具
.build/release/boltkvm displays      # 查看当前显示器状态、逻辑与像素尺寸
.build/release/boltkvm doctor        # 检查 TCC 权限与 --bind auto 候选接口
.build/release/boltkvm keygen        # 生成连接密码并打印指纹
```

## 服务端与客户端参数

### 服务端常用参数

```bash
--virtual-display builtin          # 内建 CGVirtualDisplay（默认）；external 使用已有物理屏
--virtual-display-size 3008x1692   # 虚拟屏逻辑尺寸
--bind auto                        # 优先 bridge* 雷雳桥；无桥回退同机有线以太网 en*（绝不选 Wi-Fi）；本机回环传 127.0.0.1
--bind <ipv4>                      # 显式指定监听地址（不做回退）
--transport tcp|quic|auto          # 传输层（默认 tcp；quic 需 macOS 26+；auto 共存监听 TCP+QUIC）
--advertise                        # 开启 Bonjour 局域网广播（_boltkvm._udp，仅桥/有线链路）
--codec prores|hevc|hybrid|hybrid-prores|gpu-raw|auto-hybrid-prores   # 编码器（默认 auto-hybrid-prores=GPU 精确差分 + LZ4 脏块 + ProRes 动态回退；prores=像素完美整帧；hybrid=脏矩形 LZ4 + HEVC 回退；hybrid-prores=同脏矩形通路回退 ProRes 422；gpu-raw=Metal 裸块直传仅低动态）
--audio                            # 开启系统音频采集与转发（48 kHz 双声道，协商 16/24-bit）
--local-mute                       # 显式静音被控端默认输出（默认不静音）
--no-clipboard                     # 关闭剪切板同步
--clipboard-max-mb 512             # 非文件剪贴板单次上限（MB）
--clipboard-max-gb 0               # 文件传输额外上限（GB；0 表示按磁盘可用空间 − 20 GB 收紧）
```

### 客户端补充参数

- `--transport tcp|quic|auto`：默认 `tcp`；`auto` 优先尝试 QUIC，失败回退 TCP。
- `--lock-on-exit`：正常退出前向被控端发送锁屏命令（默认不锁屏）。
- `--remote-action N`：握手后立即发送语义命令并退出。

### GUI 应用偏好设置（`defaults write io.github.boltkvm ...`）

部分高级选项尚未暴露到 GUI 面板，可直接通过 `defaults write` 配置（修改 `server.*` 后需在被控端菜单栏重启服务生效）：

| 键名 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `server.codec` | `prores` / `hevc` / `hybrid` / `hybrid-prores` / `gpu-raw` / `auto-hybrid-prores` | `auto-hybrid-prores` | 被控端视频编码器（v0.30.1 起默认 `auto-hybrid-prores`，ADR-0007；`gpu-raw` 建议仅低动态） |
| `server.audio` | `bool` | `false` | 被控端启用音频采集与转发 |
| `client.clipboard` | `bool` | `true` | 主控端剪切板同步总开关 |
| `client.clipboardMaxMB` | `int` | `512` | 非文件剪贴板单次上限（MB） |
| `client.clipboardMaxGB` | `int` | `0` | 文件剪贴板额外上限（GB，`0` 表示按可用磁盘 − 20 GB 收紧） |

## 构建、部署与长跑辅助脚本

```bash
./scripts/install-app.sh                      # 编译 release、签名并安装到本机 /Applications 后启动
./Packaging/build-app.sh                      # 仅组装 dist/BoltKVM.app，不安装
./scripts/deploy-app.sh <被控端地址>            # 经 SSH 自动打包、上传、停旧进程并启动远端被控端

./scripts/soak-preflight.sh --host <地址>     # 长跑前检查 caffeinate、电源断言、端口与残留进程
./scripts/soak-monitor.sh --client-log <日志> # 每 5 分钟采样客户端存活与延迟指标到 monitor.tsv
./scripts/rescue.sh --host <地址>             # 一键检查 SSH (22) / VNC (5900) / BoltKVM (7474) 连通性
```

## 被控端重启故障恢复

```text
重启 ──► SSH 就绪 ──► 自动登录进入桌面会话
                          ├─ 登录项启动 BoltKVM.app
                          ├─ 应用拉起 boltkvm-server，创建虚拟屏并监听端口 7474
                          └─ 若停留在锁屏界面 → 通过系统屏幕共享 vnc://<地址> 解锁
```

- 建议通过 `BoltKVM.app` 的「开机自动启动」托管服务端，不要用 `launchd` 直接运行 CLI 二进制（`launchd` 缺少 GUI 责任进程身份，无法获取屏幕录制 TCC 权限）。
- 重启后若失联，运行 `./scripts/rescue.sh --host <地址>` 快速定位 SSH / VNC / BoltKVM 哪一层中断。
