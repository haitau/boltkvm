# 2026-12-29 主控端麦克风回传（Pro → mini 腾讯会议）

## 1. 结论

用户实报：mini 上启动腾讯会议时，Pro 端收听正常，但 Pro 端麦克风说话传不到 mini、进不了腾讯会议。仓库此前只有服务端 → 客户端单向系统音频（`PacketType.audio = 9`），没有主控端麦克风采集或被控端音频注入通道。

本次新增**可选的客户端 → 服务端麦克风回传**：

- 新协议包 `PacketType.micAudio = 21`（只追加，不重排），载荷固定为 48 kHz 双声道 signed 16-bit interleaved PCM，走 QUIC 的 audio 流等级；
- 主控端用 `AVAudioEngine` 采集默认输入，转换成线上格式后发送；CLI 用 `--mic`，GUI 在主机编辑器里勾选「麦克风回传」（`client.mic` / 每主机 `mic` 字段），默认关闭；
- 被控端用固定输出设备的 `AudioPlayer` 播放回传 PCM；`--mic-output <设备名|UID>` 可显式指定，`--audio` 开启且存在 `BlackHole 2ch` 时自动选它；
- 被控端会议软件（如腾讯会议）把麦克风选为 `BlackHole 2ch` 即可收到 Pro 端语音。

实现完成并做过本机完整链路（含真实麦克风采集）、Pro→mini 链路与防回声验证；**GUI 版首次麦克风授权与腾讯会议端到端语音尚未由用户实机确认**（见 §4）。

## 2. 实现

### 2.1 协议与传输

- `WireFormat.swift`：追加 `PacketType.micAudio = 21`，注释固定格式；老服务端解码为 `.unknown` 并跳过，老客户端永远不会发送。
- `Transport.swift`：`.micAudio` 与 `.audio` 同属 `StreamClass.audio`，QUIC 上与视频/bulk 隔离。
- `SessionPump.swift`：客户端收到 `.micAudio` 时忽略（客户端不会收到该方向包）。
- `Server+Session.swift` / `Server+Audio.swift`：服务端读循环处理 `.micAudio`，交给 `micPlayer.enqueue`；未配置输出设备时丢弃并只记一次日志。

### 2.2 主控端采集

- 新增 `MicrophoneCapture`：`AVAudioEngine` 默认输入 → `AVAudioConverter`（支持采样率/声道转换）→ 48 kHz stereo int16 → 20 ms 分块 → `.micAudio`。
- 权限：`AVCaptureDevice.authorizationStatus` / `requestAccess`；拒绝时记录日志并通过 `onFailure` 接到 GUI 状态行，不影响视频/输入。
- 输入设备变化：监听 `AVAudioEngineConfigurationChange`，重建输入图。
- 失败处理：发送失败即停止采集并记录，不拖垮会话。
- 诊断阀门：`BOLTKVM_MIC_TEST_TONE=<Hz>` 用生成正弦波替代麦克风，走同一转换/统计/发送路径，便于无 TCC 自动验证。

### 2.3 被控端播放

- `AudioPlayer` 增加可选 `outputDevice` 参数，固定输出设备播放；找不到设备时重试，不回退默认输出。
- 新增 `AudioDeviceLookup`（设备枚举、名称/UID 匹配、输出能力判断、Aggregate 成员判断）。
- **Aggregate 保护**：如果目标设备是当前默认输出 Aggregate/Multi-Output 的成员（mini 的默认输出「多输出设备」包含 `BlackHole 2ch`），直接打开该成员会在 `AudioUnitSetProperty`/`AudioDeviceCreateIOProcID` 卡住 coreaudiod。此时改为播放到默认聚合输出（仍会进入 BlackHole），并记录日志。
- `Server.start()` 创建 `micPlayer`，`Server.stop()` finish；CLI `serveAcceptedSession` 计算 `--mic-output` / 自动选择。

### 2.4 GUI

- 主机编辑器新增「麦克风回传 / Microphone return」开关；`SavedHost.mic` 随 `hosts.json` 持久化，旧文件缺字段保持 nil。
- `Prefs.mic`（`client.mic`）默认 false；连接时 `sendMic` 传入 `ClientSession`。
- `ClientSession` 在首个 format 后启动 `MicrophoneCapture`，每轮重连重建、teardown/断开时 stop。
- `Packaging/Info.plist` 新增 `NSMicrophoneUsageDescription`。

## 3. 验证

环境：Pro（Apple M5 Pro，macOS 27.2.1，6016×3384）与 mini（macOS 27.2.1，虚拟屏 3008×1692 / 6016×3384），应用版本 0.30.1 (514)；后续线程安全/包长护栏改动后重新构建为 0.30.1 (517) 并部署双端，短测通过。

### 3.1 单元测试

新增：

- `MicrophoneTests.testTestToneSends48kStereoInt16MicAudioPackets`：测试音经 `MicrophoneCapture` 发出 `.micAudio`，校验包头类型、长度、4 字节帧对齐与非静音峰值；
- `ProtocolTests.testMicrophoneReturnPacketValueAndStreamClass`：钉住 `micAudio == 21` 与 audio 流等级；
- `HostListDedupTests.testSavedHostMicrophoneCodableRoundTrip`：`SavedHost.mic` 编解码往返与旧 JSON 兼容；
- `AudioDevicePlaybackTests.testFixedBlackHoleOutputAcceptsTone`：默认 skip，`BOLTKVM_AUDIO_DEVICE_TEST=1` 时验证固定输出到 BlackHole。

全量命令与结果：

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build
```

```text
Executed 472 tests, with 2 tests skipped and 0 failures (0 unexpected) in 52.066 (52.099) seconds
```

（2 skip = 既有硬件音频路由用例 + 新增的 `BOLTKVM_AUDIO_DEVICE_TEST` 门控用例。）

### 3.2 固定输出到 BlackHole（本机硬件）

```bash
ffmpeg -y -f avfoundation -i ":0" -t 4 -ac 2 -ar 48000 /tmp/blackhole_test.wav &
BOLTKVM_AUDIO_DEVICE_TEST=1 \
  swift test --disable-sandbox --scratch-path .build --filter AudioDevicePlaybackTests
```

服务端日志：

```text
audio: playing to BlackHole 2ch [uid=BlackHole2ch_UID] (initial; graph #1)
audio done frames=96000 (2.0s) rms=-14.0 dBFS kb=375 graphs=1 format=int16
```

ffmpeg 录到 4 s，2 s 测试音；`astats` Peak −13.98 dBFS / RMS −25.30 dBFS（含静音段），DFT 峰值 440 Hz。

### 3.3 本机完整链路：客户端 `--mic` → 服务端 → BlackHole

服务端（新 dist helper，external 采集，固定输出 BlackHole）：

```bash
dist/BoltKVM.app/Contents/MacOS/boltkvm-server server \
  --width 1728 --height 1117 --port 7475 --bind 127.0.0.1 \
  --virtual-display external \
  --audio --mic-output "BlackHole 2ch"
```

客户端（同机回环，诊断测试音，无真实麦克风/TCC）：

```bash
ffmpeg -y -f avfoundation -i ":0" -t 9 -ac 2 -ar 48000 /tmp/mic_return_pro.wav &
BOLTKVM_MIC_TEST_TONE=440 .build/release/boltkvm client \
  --host 127.0.0.1 --port 7475 --seconds 6 --mic --no-clipboard
```

客户端：

```text
mic: test tone 440 Hz (BOLTKVM_MIC_TEST_TONE)
mic done frames=271680 (5.7s) rms=-14.0 dBFS kb=1061
```

服务端：

```text
audio: playing to BlackHole 2ch [uid=BlackHole2ch_UID] (initial; graph #1)
audio: microphone return playing to BlackHole 2ch
audio.win frames=271680 rms=-14.0 dBFS mbps=1.40 gap p50=19.8ms p95=23.3ms max=24.7ms n=282
audio done frames=271680 (5.7s) rms=-14.0 dBFS kb=1061 graphs=1 format=int16
```

BlackHole 录制（9 s 含静音）：Peak −13.98 dBFS、RMS −19.00 dBFS，DFT 峰值 **440 Hz**；客户端与服务端帧数均为 271,680。

真实麦克风（不使用测试音；当前进程已获麦克风授权）：

```bash
env -u BOLTKVM_MIC_TEST_TONE .build/release/boltkvm client \
  --host 127.0.0.1 --port 7475 --seconds 5 --mic --no-clipboard
```

客户端：

```text
mic: capturing default input (48000 Hz 1 ch → 48 kHz stereo int16)
mic done frames=215424 (4.5s) rms=-46.3 dBFS kb=842
```

服务端：

```text
audio.win frames=215424 rms=-46.3 dBFS mbps=1.33 gap p50=96.0ms p95=106.7ms max=106.7ms n=44
audio done frames=215424 (4.5s) rms=-46.3 dBFS kb=842 graphs=1 format=int16
```

BlackHole 录制（8 s 含静音）：Peak −36.42 dBFS、RMS −51.86 dBFS，确认真实输入采集与回传播放均工作（数值为环境底噪/输入信号，未做声学校准）。帧数 215,424 与客户端一致。

注意：`AVAudioEngine` 输入 tap 在本机每次回调交付 4,800 帧（48 kHz 下约 100 ms），`audio.win gap p50` 约 96 ms；这是当前采集路径的延迟下限，不影响链路正确性，但实时通话会有可感知的单向延迟。

### 3.4 Pro → mini 实际链路

mini 默认输出为「多输出设备」，成员包含 `BlackHole 2ch`。新 helper 启动后日志：

```text
audio: microphone return auto-selected BlackHole 2ch
audio: 'BlackHole 2ch' is part of the default aggregate output; playing to the default output instead
audio: playing to 多输出设备 [uid=~:AMS2_StackedOutput:0 volume=n/a mute=n/a] (initial; graph #1)
audio: microphone return playing to BlackHole 2ch
```

Pro 端 CLI 发送诊断测试音：

```bash
BOLTKVM_MIC_TEST_TONE=440 .build/release/boltkvm client \
  --host <mini> --port 7474 --seconds 6 --mic --no-clipboard --transport tcp
```

客户端：

```text
mic done frames=277440 (5.8s) rms=-14.0 dBFS kb=1084
```

mini 服务端：

```text
audio.win frames=277440 rms=-14.0 dBFS mbps=1.42 gap p50=19.8ms p95=23.6ms max=24.8ms n=288
audio done frames=277440 (5.8s) rms=-14.0 dBFS kb=1084 graphs=1 format=int16
```

帧数一致（277,440），说明 `.micAudio` 经真实 TCP 链路到达 mini 并进入播放器。

QUIC 复核（`--transport quic`）：

```bash
BOLTKVM_MIC_TEST_TONE=440 .build/release/boltkvm client \
  --host <mini> --port 7474 --seconds 4 --mic --no-clipboard --transport quic
```

客户端 `connected to <mini>:7474 (QUIC, TLS 1.3)`，`mic done frames=180480 (3.8s) rms=-14.0 dBFS`；mini 服务端 `client connected (QUIC, auto)`，`audio.win frames=180480 rms=-14.0 dBFS mbps=1.36 ...`，帧数一致。`.micAudio` 走 QUIC 的 audio 流等级正常。

### 3.5 防回声（SCK 排除本进程音频）

Pro 客户端同时 `--audio --audio-record` 与 `--mic` 测试音，mini 端把测试音播放到多输出设备：

```bash
BOLTKVM_MIC_TEST_TONE=440 .build/release/boltkvm client \
  --host <mini> --port 7474 --seconds 6 --audio \
  --audio-record /tmp/mini_echo_test.caf --mic --no-clipboard --transport tcp
```

客户端录制：

```text
audio.win frames=278400 rms=-120.0 dBFS mbps=2.21 ...
audio done frames=278400 (5.8s) rms=-120.0 dBFS kb=1631 graphs=1 format=int24
```

`astats` 全部 `-inf`，未出现 440 Hz：服务端 `excludesCurrentProcessAudio = true` 将本进程播放的麦克风回传排除在 SCK 系统音频采集之外，没有把 Pro 自己的语音再传回 Pro。

### 3.6 10 分钟麦克风回传稳定性冒烟（0.30.1 / 514）

```bash
BOLTKVM_MIC_TEST_TONE=440 .build/release/boltkvm client \
  --host <mini> --port 7474 --seconds 600 --audio --mic \
  --no-clipboard --transport tcp
```

客户端：

```text
audio done frames=28789440 (599.8s) rms=-120.0 dBFS kb=168688 graphs=1 format=int24
mic done frames=28789440 (599.8s) rms=-14.0 dBFS kb=112459
```

mini 服务端：

```text
audio done frames=28789440 (599.8s) rms=-14.0 dBFS kb=112459 graphs=1 format=int16
```

599.8 s 内客户端/服务端帧数完全一致（28,789,440），无重连、无 mic 发送失败；期间 `audio.win` 的 `gap p50` 约 19.3–19.7 ms、`p95` 约 23.7–26.9 ms；结束时服务端恢复本地输出（`audio: restored local output ... aggregate members`）。

0.30.1 (517) 增加 `micPlayer` 读写锁与 64 KiB 单包上限后，双端重新部署；本机回环短测（3 s）客户端/服务端均为 131,520 帧、RMS −14.0 dBFS，回归通过；全量测试仍为 472 项 / 2 skip / 0 失败。

## 4. 未验证 / 使用前提

- **真实麦克风采集**：本机 Pro 回环已验证（当前进程已有麦克风授权）；但 GUI 版首次连接仍会在 Pro 上弹出系统麦克风授权提示，需要用户点「允许」。未在 mini 上验证真实麦克风（mini 是会议端，不采集）。
- **腾讯会议端到端语音未验证**：需要用户在被控端把腾讯会议的麦克风设为 `BlackHole 2ch`，并确认实际说话能进入会议。
- **使用步骤**：
  1. Pro 端「编辑」mini 主机，勾选「麦克风回传」并保存（或 CLI 加 `--mic`）；
  2. 首次连接按系统提示允许 BoltKVM 使用麦克风；
  3. mini 端确认 BoltKVM 音频已开启（`--audio`）且已安装 `BlackHole 2ch`；服务端会自动选择；若没有自动选，启动参数加 `--mic-output "BlackHole 2ch"`；
  4. 在 mini 的腾讯会议「麦克风」里选择 `BlackHole 2ch`。
- **mini 的 BlackHole 直接录制未验证**：SSH 会话里 `ffmpeg`/AVCaptureSession 访问 BlackHole 会被 TCC 阻塞；本机 Pro 已直接录到 BlackHole 输入并确认 440 Hz，mini 侧确认播放到包含 BlackHole 的多输出设备且服务端帧数一致。
- 回传固定 48 kHz 双声道 int16，没有增益/静音/输入设备选择；默认输入设备即采集源。
- 默认关闭，未勾选或未传 `--mic` 不采集麦克风。
- 采集延迟：`AVAudioEngine` 输入 tap 在 macOS 27 上每次回调 4,800 帧（48 kHz ≈ 100 ms），实测 `audio.win gap p50` 约 96 ms；后续可改用 AUHAL/AudioQueue 小缓冲降低延迟。

## 5. 复跑命令

```bash
# 全量单测
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build

# 定向单测
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build \
  --filter 'MicrophoneTests|ProtocolTests|HostListDedupTests'

# 本机 BlackHole 硬件（需本机有 BlackHole 2ch）
ffmpeg -y -f avfoundation -i ":0" -t 4 -ac 2 -ar 48000 /tmp/blackhole_test.wav &
BOLTKVM_AUDIO_DEVICE_TEST=1 \
  swift test --disable-sandbox --scratch-path .build --filter AudioDevicePlaybackTests

# 发布构建
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build -c release --disable-sandbox --scratch-path .build
```

## 证据分级

- 【事实】472 项测试 / 2 skip / 0 失败；本机固定输出到 BlackHole 的 `audio done` 与 ffmpeg 录制 440 Hz；本机客户端/服务端帧数 271,680 一致；真实麦克风采集客户端/服务端帧数 215,424 一致；Pro→mini TCP 客户端/服务端帧数 277,440 一致，QUIC 客户端/服务端帧数 180,480 一致；10 分钟冒烟 28,789,440 帧一致、0 重连；mini 日志确认播放到含 BlackHole 的多输出设备；回声测试录制全静音（`-inf`）；517 短测 131,520 帧一致。
- 【推断】mini 多输出设备的成员列表包含 `BlackHole2ch_UID`，因此播放到该聚合设备的音频会进入 BlackHole 输入；SCK 的 `excludesCurrentProcessAudio` 是回声测试静音的机制。
- 【未经核实】GUI 版首次麦克风授权后的实际采集（本机 CLI 已用已授权进程验证）、腾讯会议实际选择 BlackHole 后的语音进会效果、mini 本机直接录制 BlackHole 输入、长时间运行的稳定性。
