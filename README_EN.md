<div align="center">
  <img src="docs/assets/app-icon.png" alt="BoltKVM" width="96" height="96" />
  <h1>BoltKVM</h1>
  <p><strong>Ultra-low-latency, pixel-equivalent direct KVM between two Macs</strong></p>
  <p>
    <a href="https://github.com/haitau/boltkvm/releases"><strong>v0.31.0</strong></a> ·
    macOS 15+ (Apple Silicon) ·
    Swift 6 ·
    <a href="LICENSE">MIT License</a>
  </p>
  <p><a href="README.md">简体中文</a> · <strong>English</strong></p>
</div>

**BoltKVM** lets you control a remote (including headless) Mac from a window or fullscreen session on your primary Mac over a direct Thunderbolt Bridge cable—or wired Ethernet on the same subnet—with native-grade sharpness and minimal latency. A single app ships both **Server (Controlled)** and **Client (Controller)** roles with zero cloud relays, accounts, or hardware dummy plugs.

## Highlights

- **Pixel-Equivalent 6K HiDPI**: Built-in `CGVirtualDisplay` (default `3008×1692 @2x` → `6016×3384` backing) rendered 1:1 via Metal with crisp text and no blurry resampling.
- **Ultra-Low-Latency Pipeline**: Hardware VideoToolbox codecs (`auto-hybrid-prores` default since v0.30.1: Metal GPU 64×64 LZ4 dirty tiles + dynamic ProRes 422 fallback; optional ProRes 422, HEVC, Hybrid 4:4:4, and `gpu-raw`); the 2026-10-23 baseline measured P95 25–27 ms capture→decode and P95 33.2 ms capture→present; the auto-hybrid overnight soak measured p95 14.5 ms over 3h50m idle (SLO 230/230), and the 2026-12-20 8h 60 fps dynamic run measured p95 36.7 ms with SLO 480/480.
- **Fast Encrypted Transport**: Raw TCP (`writev` zero-copy, X25519 forward secrecy, hardware AES-256-GCM, and T12 256 KiB chunked AEAD with pooled receive buffers) plus optional **4-stream QUIC** on macOS 26+ (single-layer TLS 1.3 + Bonjour discovery).
- **Zero-Leak Audio & Lazy-Fetch Clipboard**: Zero audio bytes unless enabled; automatically mutes host speakers while streaming and pauses remote media on disconnect or headphone switch. Optional microphone return (controller → controlled Mac's BlackHole for meeting apps such as Tencent Meeting) is available. Clipboard syncs text, rich text, images, and folders with Promise lazy-fetch (zero bytes transferred until pasted).
- **Native Ergonomics**: One-way control topology, automatic reconnect, hardware cursor sync, remote system shortcuts (`⌃⌥←/→` Spaces, `⌃⌥↑/↓` Mission Control/App Exposé, `⇧⌘Space` Spotlight), and optional lock-on-disconnect.

## Measured Performance

> Evidence boundary: each row cites its **latest** measurement window (dated
> inline); raw data and conditions live in the linked reports. 2026-10-23 is
> the v0.13-era baseline (three 45–60 s runs, low-motion desktop); the
> 0.19/v0.20 performance work is measured in the December reports.

| Metric | Target | Measured | Window |
|---|---|---|---|
| Visual fidelity | SSIM > 0.98 | SSIM **0.984** (text region 0.990) | 2026-10-23 ([B5 report](docs/reports/2026-10-23-b5-latency.md)) |
| Decode throughput / frame rate | 60 fps | **59.4 fps** (render.win, TCP) on a real 6K ProRes session; GUI frame-pumped rendering at 60.0 fps | 2026-12-10 ([v0.20.1 notes](docs/reports/2026-12-10-v0.20.1-release.md)) / 2026-10-23 |
| Capture-to-decode latency | P95 < 33 ms | P95 **25.4–27.0 ms** | 2026-10-23 ([B5 report](docs/reports/2026-10-23-b5-latency.md); no dedicated re-run since) |
| GUI capture-to-present latency | P95 < 50 ms | P50 **31.0 ms**, P95 **33.2 ms** | 2026-10-23 ([B5 report](docs/reports/2026-10-23-b5-latency.md); no dedicated re-run since) |
| Memory footprint | Bounded, no pathology | Client physical memory **410.9 MB, 0 swap** over a 65 s 6K ProRes session (15.9 GB before the fix), live heap 24.8 MB | 2026-12-10 ([v0.20.1 notes](docs/reports/2026-12-10-v0.20.1-release.md)) |
| Crypto throughput | — | 4 MiB frame, hardware AES-256-GCM whole-frame: seal **0.53 ms** / open 0.58 ms (chunked 0.59 / 0.68); 8.66× vs the ChachaPoly baseline | 2026-12-10 ([T12 report](docs/reports/2026-12-10-chunked-aead.md)) / 2026-12-08 ([perf gate](docs/reports/2026-12-08-perf-slimming-gate.md)) |
| Transport (control plane under saturated 1GbE) | — | P95 **QUIC 11.7 ms** vs TCP 46.2 ms (clean steady state: both stacks equal) | 2026-12-08 ([perf gate](docs/reports/2026-12-08-perf-slimming-gate.md), experiment B) |
| Stability | 8-hour soak | **8h soak (2026-12-20, 6K `auto-hybrid-prores` / TCP / 60 fps dynamic): 28800.79 s, 0 reconnects, SLO 480/480 (100%), client RSS +13.5%, server RSS −57%, 0 runtime drops**; v0.30.0 `auto-hybrid-prores` 3h50m idle overnight soak: p95 14.5 ms / SLO 230/230; earlier 8h00m01s baseline: 0 disconnects / 0 decode errors | 2026-12-20 ([8h soak report](docs/reports/2026-12-20-auto-hybrid-8h-soak.md)) / 2026-12-16 ([long-run report](docs/reports/2026-12-16-dual-machine-long-run.md)) / 2026-10-23 |
| Audio | 0 bytes by default | No capture unless the controller selects audio; when enabled 48 kHz stereo, 16-bit 1.54 Mbps or 24-bit 2.30 Mbps (route-change and close-pause fixes landed in 0.14+) | verified since 2026-10-23 ([audio route report](docs/reports/2026-10-26-audio-route-and-fullscreen-chrome.md)) |
| Input continuity | 8 hours without dropped events | 466 forwarded batches over 8h, 0 tap failures (CLI); GUI 8-hour run user-confirmed 2026-10-28 | 2026-10-23/28 |

Decode latency and GUI presentation latency are tracked separately: capture-to-decode P95 stays under 27 ms, while the GUI renderer triggers `MTKView.draw()` immediately upon frame arrival rather than waiting for the next display-link tick (`CAMetalLayer.displaySyncEnabled` stays on by default to keep 60 fps presentation). The server's 2-second `stats.win` rolling window (encLat p50/p95/p99, queue, inFlight, qwait/send) and `BOLTKVM_STATS_JSONL` are documented in [CLI & Ops](docs/cli-and-ops.md). The 0.19–0.20.3 performance work and triage (writev zero-copy, hardware AES-GCM, memory-pathology fix, chunked AEAD, large-clipboard Promise fix, and QUIC/Hybrid analysis) are measured in the [perf gate report](docs/reports/2026-12-08-perf-slimming-gate.md) and the release notes.

## Architecture

![BoltKVM System Architecture](docs/assets/architecture-en.png)

- **Transport & Security**: Default raw TCP with a 20-byte big-endian frame header (`TCP_NODELAY` enabled, `writev` zero-copy send path). After HMAC-SHA256 challenge–response authentication, both peers exchange ephemeral X25519 public keys and derive directional session keys with HKDF-SHA256 over the pre-shared key, providing forward secrecy. During the X25519 upgrade, both ends negotiate hardware-accelerated AES-256-GCM (measured 8.66× faster than ChaCha20-Poly1305 on 4 MiB frames; falls back to ChaCha20-Poly1305 automatically for older peers) and chunked AEAD (frames ≥256 KiB are sealed in independent 256 KiB chunks into pooled receive buffers in `FrameBufferPool`, avoiding whole-frame allocation page-fault storms under memory pressure; falls back to whole-frame sealing automatically).
- **Optional QUIC Four-Stream Transport (macOS 26+)**: Selectable per host in the Host Editor or via `--transport auto|quic` (TCP stays the default). Isolates control, audio, video, and bulk (clipboard/files) onto four independent QUIC bidirectional streams to prevent head-of-line blocking; runs single-layer TLS 1.3 encryption (removing redundant app-layer AEAD while keeping the PSK auth gate). The GUI controlled Mac enables `--transport auto --advertise` by default for dual TCP/QUIC listening and Bonjour discovery. Note: under sustained 6K ProRes bursts (0.6–2 Gbps), QUIC currently drops more video frames than TCP; pinning the host to `TCP` (or pairing with `--codec hybrid`) is recommended for heavy-motion 6K sessions (see [Known Limitations](docs/known-limitations.md)).
- **Video Codec**: Defaults to `auto-hybrid-prores` since v0.30.1 ([ADR-0007](docs/adr/0007-auto-hybrid-prores-default.md)): a Metal compute pass diffs 64×64 tiles, compresses dirty regions with LZ4 over `tileFrame`, and dynamically falls back to ProRes 422 intra frames when dirty area, compressed bytes, encode time, or queue pressure exceed budget (2-frame soft-overshoot hysteresis, ≤20% / 1 MiB / 8 ms; verified in the [dual-machine long-run report](docs/reports/2026-12-16-dual-machine-long-run.md) at 14.5 ms p95 with 100% SLO hits). Optional codecs include `--codec prores` ([ADR-0003](docs/adr/0003-prores-422-primary.md)), `--codec hevc`, `--codec hybrid`, `--codec hybrid-prores`, and `--codec gpu-raw` (uncompressed 64×64 BGRA tiles, 1.1–1.6 ms diff+pack at 4K on M5 Pro, see [gpu-raw report](docs/reports/2026-12-15-gpu-raw-tile.md)). All six codecs are isolated behind the `VideoEncodingPipeline` protocol (`AutoHybridProRes`, `PureVideo`, `SCDirtyRectHybrid`, `GpuRaw`) to encapsulate per-mode state, `requestKeyframe` re-anchoring, and teardown. Missed-tile invariant: fallback ProRes frames advance the GPU baseline only after `onEncoded` confirms enqueue, and tile queues enforce 32-frame / 32 MiB caps with rate-limited `requestKeyframe` (300 ms) re-anchoring. Startup explicitly probes hardware ProRes encode/decode and warns base-tier M1/M2/M3 Macs rather than silently software-encoding.
- **Session Profiles & Unicode Text Injection**: Server settings expose three presets (**Auto / Quality / Latency**) without needing `defaults write`. The controller's **Paste as Unicode Text** injects committed text directly via `CGEventKeyboardSetUnicodeString` without clobbering the remote clipboard or triggering IME composition. `boltkvm doctor` reports Metal, codec, profile, TCC permissions, and auto-bind interface decisions.

## Quick Start

### Option 1: Download Prebuilt App

Download `BoltKVM-<version>.zip` and `.sha256` from [Releases](https://github.com/haitau/boltkvm/releases) (latest: **v0.31.0**), verify the checksum, and launch `BoltKVM.app`.

> Release archives are ad-hoc signed; allow the app once in **System Settings → Privacy & Security**. For persistent TCC permissions across rebuilds, create a local `BoltKVM Local` signing identity and build from source (see [User Guide](docs/user-guide.md)).

### Option 2: Build & Install from Source

Clone the repository and run from the project root:

```bash
./scripts/install-app.sh   # Release build, sign, install to /Applications, and launch
```

### Connect in 3 Steps

1. **Server Mac**: Launch `BoltKVM.app`, pick **Controlled (Server)**, and grant **Screen Recording** and **Accessibility** permissions. Copy the generated 8-character password (or switch to a 256-bit static key) and listening IP shown in the menu bar.
2. **Client Mac**: Launch `BoltKVM.app`, pick **Controller (Client)**, and add the server from the automatic **Nearby** Bonjour list—or enter its Thunderbolt Bridge / wired IP, port (`7474`), and password (allow **Local Network** access on macOS 15+).
3. **Control**: Double-click the host to connect. Press `⌃⌘F` for 1:1 fullscreen with an auto-hiding top capsule HUD.

## Requirements

- **OS & Silicon**: macOS 15+ on Apple Silicon; optional 4-stream QUIC requires macOS 26+ (older systems automatically use TCP).
- **Hardware Codecs**: Default `auto-hybrid-prores` (with ProRes 422 full-frame fallback) requires an Apple Silicon Pro/Max/Ultra chip with hardware ProRes engines; base M1/M2/M3 Macs should use `--codec hevc`.
- **Network**: Direct Thunderbolt Bridge recommended; wired Ethernet on the same subnet is supported as a fallback (use HEVC + 256-bit key); Wi-Fi is unsupported.
- **Building from Source**: Swift 6 / Xcode Command Line Tools (macOS 26+ SDK required to compile QUIC support).

## Documentation

Detailed documentation in `docs/` is maintained in Chinese:

| Document | Contents |
|---|---|
| [User Guide](docs/user-guide.md) | App roles, TCC & signing certs, keys, Bonjour, color modes, shortcuts, audio & clipboard |
| [CLI & Operations](docs/cli-and-ops.md) | `boltkvm` CLI flags, deploy/soak scripts, reboot recovery |
| [Known Limitations](docs/known-limitations.md) | Network/security boundaries, hardware constraints, lock screen & audio caveats |
| [Project Charter](docs/design/project-charter.md) | Design goals, technical boundaries, layered architecture & SLOs |
| [Releasing](docs/releasing.md) | Versioning, CI/Release workflows & signing |
| [Open Items](docs/plans/open-items.md) | Release evolution, troubleshooting notes & open tasks |
| [ADRs](docs/adr/README.md) · [Reports](docs/reports/README.md) | Architecture Decision Records & verification/release reports |

## Contributing & License

Please read [AGENTS.md](AGENTS.md) before opening a PR. Licensed under [MIT](LICENSE); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party attributions.
