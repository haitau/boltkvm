# 2026-12-30 主控端麦克风回传采集低延迟（AUHAL 512 帧）

## 1. 结论【事实】

- 改造前（0.31.0）：主控端 `AVAudioEngine` 输入 tap 在 macOS 27 上每次回调 **4,800 帧**（48 kHz ≈ 100 ms），服务端 `audio.win` 回传到达间隔实测 p50 ≈ **96 ms**（[2026-12-29 报告](2026-12-29-microphone-return.md) §3.3）。
- 改造后：主控端采集改为 HAL 输出音频单元输入模式（AUHAL，`kAudioUnitSubType_HALOutput`），跟随默认输入设备的 512 帧 IO 缓冲。本机回环真实麦克风 6 s：客户端 `mic done` gap p50 = **10.7 ms** / p95 = 10.9 ms；服务端 `audio.win` gap p50 = **10.7 ms** / p95 = 10.9 ms / max = 11.3 ms（n = 520，约 93.75 包/s，每包 512 帧 ≈ 10.7 ms）；两端帧数 **266,752 完全一致**，RMS 均 −44.5 dBFS。
- 协议、线上格式（48 kHz 双声道 int16）、测试音阀门、TCC 授权流程、服务端播放均未改动。
- 全量测试：**473 项 / 3 skip / 0 失败**（新增 1 个硬件门控用例；3 skip = 既有 2 个硬件音频用例 + 该用例）。`swift build` 与 `./Packaging/build-app.sh`（0.31.0 / 525）通过。
- **部署后验证（0.31.0 / 529）**：长跑结束后部署双端；Pro→mini 真实麦克风 Pro `mic.win` gap p50=10.7 ms / p95=10.7 ms，mini `audio.win` gap p50=10.7 ms / p95=10.8 ms / max=14.1 ms（n=5625）；默认输入「外置麦克风 → MacBook Pro麦克风 → 外置麦克风」切换均自动重建成功（§4.5）。

## 2. 现状与选型【事实】

环境：Pro（Apple M5 Pro，macOS 27.2.1），默认输入「外置麦克风」48 kHz 单声道；`kAudioDevicePropertyBufferFrameSize` 读取为 **512 帧**（范围 15–4096），即设备本身可提供 10.67 ms 的 IO 回调。瓶颈在 `AVAudioEngine` 的输入 tap 聚合（4,800 帧回调 ≈ 100 ms）。

本机探针（独立 Swift 程序，均使用真实默认输入、已授权进程）：

| 方案 | 缓冲设置 | 实测回调间隔 | 每秒回调/帧数 |
|---|---|---|---|
| AVAudioEngine 输入 tap | `installTap(bufferSize: 1024)` | 每回调 4,800 帧（≈100 ms，2026-12-29 产品实测） | — |
| AudioQueue 输入 | 128/256/512 帧 | 回调按 1024 帧/21.3 ms 成组到达；p95 ≈ 21.3 ms | 约 285 次/3 s（512 帧缓冲） |
| AudioQueue 输入 | 1024 帧 | p50 ≈ 21.33 ms / p95 ≈ 21.38 ms | 约 145 次/3 s |
| AudioQueue 输入 | 2048 帧 | p50 ≈ 42.66 ms / p95 ≈ 42.72 ms | 约 74 次/3 s |
| **AUHAL 直连输入** | 设备 512 帧 | **p50 10.668 ms / p95 10.712 ms / max 10.759 ms** | 281 次 / 3 s，全部 512 帧 |

选择 AUHAL：可达到设备原生 512 帧粒度，且可直接取得指定的客户端格式数据；AudioQueue 在 512 帧及更小缓冲下最小有效粒度约 21.3 ms，故未采用。

## 3. 实现（`Sources/BoltKVMCore/Microphone.swift`）

- **采集图**：`kAudioUnitSubType_HALOutput`，输入元素（bus 1）启用、输出元素（bus 0）禁用，显式设置当前设备为默认输入设备（`kAudioHardwarePropertyDefaultInputDevice`）。客户端格式 = 设备原生采样率与声道数、交错 Float32；不依赖 AUHAL 内部 mono→stereo 声道映射（探针实测该路径 mono 输入只填左声道，右声道为 0），仍用原有 `AVAudioConverter` 转换为 48 kHz 双声道 int16。
- **回调**：静态 `AURenderCallback`（`refCon` 传 `self`）→ `AudioUnitRender(bus 1)` → 拷贝进 `AVAudioPCMBuffer` → 原 `convertAndSend` → `.micAudio` 包；48 kHz 单声道设备下每次回调 512 帧（2,048 字节负载），约 94 包/s。
- **设备切换**：新增 CoreAudio 属性监听（系统默认输入设备、当前设备 `DeviceIsAlive`、`NominalSampleRate`），触发原有 `restart()`（停止并重建采集）；替代原 `AVAudioEngineConfigurationChange`。
- **缓冲与生命周期**：渲染缓冲按 `max(MaximumFramesPerSlice, 8192)` 帧预分配；`stopEngineLocked` 顺序为移除监听 → `AudioOutputUnitStop`/`AudioUnitUninitialize` → 清空 `unit`/`inputFormat`/`converter` → `AudioComponentInstanceDispose`；渲染缓冲保留到 `deinit`，避免已进入回调的线程访问已释放内存。
- **诊断**：`mic.win` 与 `mic done` 行尾追加采集到达间隔 `gap p50=…ms p95=…ms max=…ms n=…`（仅追加，不影响既有字段与解析）。
- **测试**：`MicrophoneTests.testHardwareCaptureDeliversSmallPackets`，仅在 `BOLTKVM_MIC_DEVICE_TEST=1` 且已授权麦克风时运行（否则 skip）：1.5 s 内要求 ≥60 个 `.micAudio` 包、每包 ≤4,096 字节（≤约 21 ms）、4 字节对齐。

## 4. 验证

### 4.1 编译与全量测试

```bash
swift build
./Packaging/build-app.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build
```

```text
Build complete! (18.69秒)
==> version 0.31.0 (525)
...
Executed 473 tests, with 3 tests skipped and 0 failures (0 unexpected) in 52.030 (52.063) seconds
```

### 4.2 硬件门控用例（真实默认输入）

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
BOLTKVM_MIC_DEVICE_TEST=1 \
  swift test --disable-sandbox --scratch-path .build --filter 'MicrophoneTests'
```

```text
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)
mic done frames=41984 (0.9s) rms=-44.4 dBFS kb=164 gap p50=10.7ms p95=10.8ms
Executed 2 tests, with 0 failures (0 unexpected) in 1.036 (1.036) seconds
```

### 4.3 本机完整链路（真实麦克风 → server → BlackHole 2ch）

```bash
dist/BoltKVM.app/Contents/MacOS/boltkvm-server server \
  --width 1728 --height 1117 --port 7475 --bind 127.0.0.1 \
  --virtual-display external --audio --mic-output "BlackHole 2ch" \
  > /tmp/mic-server.log 2>&1 &

env -u BOLTKVM_MIC_TEST_TONE .build/release/boltkvm client \
  --host 127.0.0.1 --port 7475 --seconds 6 --mic --no-clipboard \
  > /tmp/mic-client.log 2>&1
```

客户端：

```text
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)
mic done frames=266752 (5.6s) rms=-44.5 dBFS kb=1042 gap p50=10.7ms p95=10.9ms
decode decoded=1 failed=0 elapsed=0.002s fps=431.6 recv p50=161.8ms p95=161.8ms decodeLatency p50=164.2ms p95=164.2ms max=164.2ms
WARNING: decode latency P95 164.2ms exceeds 33ms budget
```

服务端：

```text
audio: microphone return playing to BlackHole 2ch
audio.win frames=266752 rms=-44.5 dBFS mbps=1.38 gap p50=10.7ms p95=10.9ms max=11.3ms n=520
audio done frames=266752 (5.6s) rms=-44.5 dBFS kb=1042 graphs=1 format=int16
WARNING: drop ratio exceeds 1%
```

- 两条 WARNING 均来自该 6 s 空闲屏幕回环会话的视频路径启动（`decode decoded=1`、启动瞬态 `dropped=19`），与麦克风无关；mic 路径 0 错误、两端帧数一致。
- n = 520 个间隔 ≈ 5.55 s × 93.75/s，即每包 512 帧（约 10.7 ms）。
- 对比 2026-12-29 同机同链路真实麦克风：`audio.win gap p50=96.0ms p95=106.7ms max=106.7ms n=44` → 现在 `p50=10.7ms p95=10.9ms max=11.3ms n=520`，p50 约降低 **9×**。

### 4.4 新构建 10 分钟本机回环冒烟（真实麦克风）

```bash
env -u BOLTKVM_MIC_TEST_TONE .build/release/boltkvm client \
  --host 127.0.0.1 --port 7475 --seconds 600 --mic --no-clipboard \
  > /tmp/mic-smoke-client.log 2>&1
```

（server 同上，`--virtual-display external --audio --mic-output "BlackHole 2ch"`，端口 7475。）

客户端：

```text
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)
mic done frames=28782080 (599.6s) rms=-44.1 dBFS kb=112430 gap p50=10.7ms p95=10.9ms
WARNING: decode latency P95 162.7ms exceeds 33ms budget
```

服务端：

```text
audio.win ... gap p50=10.7ms p95=10.8ms max=16.8ms n=5626   （10 个 60 s 窗）
audio done frames=28782080 (599.6s) rms=-44.1 dBFS kb=112430 graphs=1 format=int16
WARNING: drop ratio exceeds 1%
```

- 两端帧数 **28,782,080 一致**、RMS 均 −44.1 dBFS；10 个 `audio.win` 窗 gap p50 全部 10.70 ms、p95 均值 10.86 ms；整段最大单次间隔 78.8 ms（与测试期间并行运行 `swift test`/编译的时间重合，属单次调度抖动，p95 未受影响）。
- 视频 WARNING 仍来自本机空闲屏幕回环的启动瞬态，与麦克风路径无关；`mic` 路径无错误、无重连。

### 4.5 部署后 Pro→mini 实测（0.31.0 / 529，真实麦克风）

长跑采集结束（03:02）后，用 `./scripts/deploy-app.sh mini` 与 `BOLTKVM_NO_LAUNCH=1 ./scripts/install-app.sh --no-build` + `open -a /Applications/BoltKVM.app --args --connect-last` 将包含本次修复（`a8a04d3`、`6407c15`）的本地构建 **0.31.0 (529)** 部署到 mini 与 Pro；签名需求一致，TCC 保留。新会话建立 75 s 后：

Pro（客户端）：

```text
connected to 10.0.20.2:7474
auth ok
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)
mic.win frames=2878464 rms=-44.7 dBFS mbps=1.54 gap p50=10.7ms p95=10.7ms max=10.8ms n=5621
```

mini（服务端）：

```text
client connected
audio: microphone return auto-selected BlackHole 2ch
audio: microphone return playing to BlackHole 2ch
audio.win frames=2874368 rms=-44.7 dBFS mbps=1.53 gap p50=10.7ms p95=10.8ms max=15.3ms n=5613
```

默认输入切换（CoreAudio 默认输入 setter：外置麦克风 → MacBook Pro麦克风 → 外置麦克风）：

```text
set default input -> MacBook Pro麦克风 (123) status=0
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)      # Pro，重建成功
mic.win frames=2875904 rms=-47.1 dBFS mbps=1.53 gap p50=10.7ms p95=10.7ms max=10.9ms n=5616
audio.win frames=2875904 rms=-47.1 dBFS mbps=1.53 gap p50=10.7ms p95=10.8ms max=100.6ms n=5617   # mini
set default input -> 外置麦克风 (135) status=0
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)      # Pro，重建成功（连发两行，见下）
mic.win frames=2880512 rms=-45.3 dBFS mbps=1.54 gap p50=10.7ms p95=10.7ms max=10.8ms n=5626
audio.win frames=2880000 rms=-45.3 dBFS mbps=1.54 gap p50=10.7ms p95=10.8ms max=14.1ms n=5625   # mini
```

- 新会话期间 Pro 无 `window: closed` / `reconnecting` / 读写错误（0）；双端版本均为 0.31.0 (529)。
- 切换到内置麦克风后 rms 从 −44.7 变为 −47.1 dBFS、帧数保持 48 kHz 节奏，说明采集确实换到了新设备；切回后恢复。
- 观察到切回外置麦克风时 `mic: capturing` 连续记录 2 行：多个 CoreAudio 属性通知连续触发 `restart()`，导致重建两次；最终采集正常，未做防抖处理。

## 5. 未验证 / 边界【未经核实】

- **Pro→mini 新构建链路**：已完成（§4.5，0.31.0 / 529 真实麦克风；Pro `mic.win` 与 mini `audio.win` gap p50 均 10.7 ms）。
- **默认输入设备切换**：切换到内置麦克风并切回已验证（§4.5）；AirPods 连接/断开、USB 麦克风插拔等物理事件未验证。
- **非 48 kHz / 多声道输入设备**：本机仅有 48 kHz 单声道默认输入。采样率与声道转换仍走原有 `AVAudioConverter`（未改）；AUHAL 客户端格式设为本机原生采样率/声道数，未在 44.1 kHz 或双声道/多声道设备上实测。
- **GUI 首次麦克风授权流程**：授权代码未改，本次未重测首次弹窗路径。
- **新构建的长稳**：本夜 8h 长跑为旧构建 v0.31.0(525)；新构建完成 10 分钟本机回环冒烟（§4.4）与部署后 Pro→mini 短测（§4.5），未做 8h 长稳。

## 6. 复跑命令汇总

```bash
# 调试构建 / 全量测试
swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build

# 发布应用包（写入 dist/BoltKVM.app，不替换 /Applications）
./Packaging/build-app.sh

# 硬件门控采集用例
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
BOLTKVM_MIC_DEVICE_TEST=1 \
  swift test --disable-sandbox --scratch-path .build --filter 'MicrophoneTests'

# 本机回环链路（真实麦克风）
dist/BoltKVM.app/Contents/MacOS/boltkvm-server server \
  --width 1728 --height 1117 --port 7475 --bind 127.0.0.1 \
  --virtual-display external --audio --mic-output "BlackHole 2ch"
env -u BOLTKVM_MIC_TEST_TONE .build/release/boltkvm client \
  --host 127.0.0.1 --port 7475 --seconds 6 --mic --no-clipboard
```

## 7. 证据分级

- 【事实】§4 的编译/测试/回环命令与原始输出；改造前后 `audio.win` gap 对比；独立探针的 AUHAL/AudioQueue 回调间隔测量结果。
- 【推断】服务端 `audio.win` 到达间隔反映主控端采集回调粒度（本机回环下两端包/帧一一对应、帧数一致）；设备 512 帧 IO 缓冲是 AUHAL 10.67 ms 回调的来源。
- 【未经核实】§5 列出的非 48 kHz/多声道设备、物理设备切换、Pro→mini 新构建链路、新构建长稳。
