# BoltKVM

[简体中文](README.md) | **English**

Low-latency screen control between two Macs. A single app bundle serves both roles: **Controlled Mac** (creates a virtual display and shares the screen, including headless Macs with no physical monitor attached) and **Controller** (renders the remote screen in a window or full screen and forwards keyboard, mouse, and trackpad scroll events). Designed primarily for direct Thunderbolt Bridge links—no relay servers, accounts, or internet access required. Both ends authenticate and encrypt traffic using a shared connection password. Without a Thunderbolt cable, the controlled Mac also listens automatically on wired Ethernet in the same subnet, including USB adapters (since 0.18.0 — see the bandwidth and security notes under Known Limitations).

## Key Characteristics

- **Pixel Equivalence**: Streams and renders at the controlled Mac's native 2× HiDPI backing resolution so text stays crisp without secondary scaling blur.
- **Low-Latency Interaction**: Capture-to-decode P95 < 33 ms; GUI capture-to-present P95 < 50 ms.
- **Audio Isolation by Default**: The controlled Mac captures and sends no audio, and does not pause, mute, or change its volume, unless the controller explicitly selects audio (or requests record-only capture) for that host. When selected, the controlled Mac mutes its local output but keeps the source playing, so the controller hears the full stream. Closing the controller sends a pause request first; the controlled Mac makes a best effort to confirm the player stopped before restoring output — if the player ignores MediaRemote, it waits at most 1.5 s plus a 0.5 s muted grace period and then restores anyway (a short leak is possible then; see Known Limitations).
- **Unidirectional Control**: The controller only captures input and renders video, while the controlled Mac only captures the screen and injects input—eliminating feedback loops by topology.
- **Automatic Reconnect**: If the controlled Mac restarts its capture helper (resolution change, update) or the link drops briefly, the controller reconnects and shows the attempt count instead of freezing on the last frame. A wrong key still fails immediately.

## Download & Install

Grab the latest `BoltKVM-<version>.zip` and its `.sha256` from [Releases](https://github.com/haitau/boltkvm/releases). The latest published release is **v0.20.2** (2026-12-10): T12 chunked AEAD (256 KiB per-chunk sealing on large frames + pooled receive buffers in `FrameBufferPool`, auto-falling back to whole-frame format with older peers) and modular splitting of five large source files with zero behavior change; see [v0.20.2 release notes](docs/reports/2026-12-10-v0.20.2-release.md) and [T12 report](docs/reports/2026-12-10-chunked-aead.md). Previous releases: **v0.20.1** (6K memory-pathology fix: 15.9 GB → 410.9 MB physical footprint, per-host QUIC transport selection, connect timeout covering 4-stream setup; [notes](docs/reports/2026-12-10-v0.20.1-release.md)), **v0.20.0** (TCP `writev` zero-copy, hardware AES-256-GCM negotiation, QUIC TLS 1.3 single-layer encryption, SwiftUI panels; [notes](docs/reports/2026-12-10-v0.20.0-release.md) & [perf gate](docs/reports/2026-12-08-perf-slimming-gate.md)), and **0.19.0** (10x upgrade T1–T11: fullscreen HUD, UDS control plane, hardware cursor sync, `--codec hybrid`, QUIC four streams & Bonjour, promise-based lazy clipboard; [spike report](docs/reports/2026-12-07-m3-spikes.md)).

```bash
V=0.20.2
unzip BoltKVM-$V.zip -d BoltKVM-$V
shasum -a 256 -c BoltKVM-$V.zip.sha256
open BoltKVM-$V/BoltKVM.app
```

Release builds are ad-hoc signed: allow the app in **System Settings → Privacy & Security** on first launch. For stable TCC grants, create and trust a local certificate as described under **Required Permissions**, or build from source.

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
| Stability | 8-hour soak | 8h00m01s: 0 disconnects, 0 decode errors, 0 watchdog rebuilds | 2026-10-23 (0.20.x night soak pending, see [open items](docs/plans/open-items.md)) |
| Audio | 0 bytes by default | No capture unless the controller selects audio; when enabled 48 kHz stereo, 16-bit 1.54 Mbps or 24-bit 2.30 Mbps (route-change and close-pause fixes landed in 0.14+) | verified since 2026-10-23 ([audio route report](docs/reports/2026-10-26-audio-route-and-fullscreen-chrome.md)) |
| Input continuity | 8 hours without dropped events | 466 forwarded batches over 8h, 0 tap failures (CLI); GUI 8-hour run user-confirmed 2026-10-28 | 2026-10-23/28 |

Decode latency and GUI presentation latency are tracked separately: capture-to-decode P95 stays under 27 ms, while the GUI renderer triggers `MTKView.draw()` immediately upon frame arrival rather than waiting for the next vsync tick. The 0.19–0.20.2 performance work (writev zero-copy, hardware AES-GCM, memory-pathology fix, chunked AEAD) is measured in the [perf gate report](docs/reports/2026-12-08-perf-slimming-gate.md) and the release notes.

## Architecture

```text
[Controlled Mac]                                  [Controller]
Virtual Display (app default 3008×1692 logical @2x → 6016×3384 pixels, configurable; CLI defaults to 3840×2160 capture with a 1920×1080 logical display)
        │
ScreenCaptureKit capture
        │
VideoToolbox encode (ProRes / HEVC / Hybrid) ── TCP / QUIC ──► VideoToolbox decode
                                     (Thunderbolt / Wired LAN)          │
CGEvent injection            ◄── input & audio ──────── CGEvent/NSEvent capture + Metal present
```

- **Transport & Security**: Default raw TCP with a 20-byte big-endian frame header (`TCP_NODELAY` enabled, `writev` zero-copy send path). After HMAC-SHA256 challenge–response authentication, both peers exchange ephemeral X25519 public keys and derive directional session keys with HKDF-SHA256 over the pre-shared key, providing forward secrecy. During the X25519 upgrade, both ends negotiate hardware-accelerated AES-256-GCM (measured 8.66× faster than ChaCha20-Poly1305 on 4 MiB frames; falls back to ChaCha20-Poly1305 automatically for older peers) and chunked AEAD (frames ≥256 KiB are sealed in independent 256 KiB chunks into pooled receive buffers in `FrameBufferPool`, avoiding whole-frame allocation page-fault storms under memory pressure; falls back to whole-frame sealing automatically).
- **Optional QUIC Four-Stream Transport (macOS 26+)**: Selectable per host in the Host Editor or via `--transport auto|quic` (TCP stays the default). Isolates control, audio, video, and bulk (clipboard/files) onto four independent QUIC bidirectional streams to prevent head-of-line blocking; runs single-layer TLS 1.3 encryption (removing redundant app-layer AEAD while keeping the PSK auth gate). The GUI controlled Mac enables `--transport auto --advertise` by default for dual TCP/QUIC listening and Bonjour discovery.
- **Video Codec**: Defaults to ProRes 422 ([ADR-0003](docs/adr/0003-prores-422-primary.md)); switchable to HEVC via `--codec hevc` or dirty-rect hybrid encoding via `--codec hybrid`. At startup the server probes the encoder with a hardware-*required* specification and only proceeds on a confirmed hardware encoder. ProRes encode engines exist only on M1 Pro/Max/Ultra and later Pro-class chips; a base M1/M2/M3 now gets an explicit log line and a client notice (software fallback, dropped frames at high resolution) instead of silently software-encoding. The client probes the hardware ProRes decoder the same way. In HEVC mode a client-side drop (decode queue full or decode failure) asks the server for an immediate forced keyframe (`requestKeyframe`, rate-limited to one per 300 ms), shrinking the corruption window from "until the next IDR (~1 s)" to a single frame; ProRes never sends this because its frames are independent.

## App Mode (Recommended)

```bash
./scripts/install-app.sh    # Build, sign, install to /Applications, and launch
```

Choose a role on first launch; switch anytime under the **Role** menu. To assemble `dist/BoltKVM.app` without installing it, run `./Packaging/build-app.sh`. The install script stages the previous bundle only for the duration of the swap, restores it on failure, and deletes it on success, so it never leaves a `.bak` in `/Applications`; signing prefers the stable local **BoltKVM Local** certificate.

A single app bundle supports both roles:

**Controlled Mac** (menu bar agent, no Dock icon or main window)

- The settings panel displays resolution, picture quality, port, connection password with fingerprint, version/build, service status, TCC permission shortcuts, and log access; the host list and controller window titles also show the version;
- Screen capture and virtual display creation run inside the bundled `boltkvm-server` helper process, which automatically restarts 3 seconds after an unexpected exit;
- Clicking **New password…** generates a fresh password and restarts the server, immediately invalidating the old password.

**Controller** (single window; host list, host editor, and server settings panels migrated to SwiftUI in v0.20.0)

- Opens to the saved host list (including nearby Bonjour-discovered hosts)—double-click a host to connect, or click **Edit** to configure display name, IP address, port, resolution, password, color mode, transport (`TCP / QUIC / auto`), and input/audio/clipboard toggles per host;
- After connecting, the window maps one stream pixel to one physical pixel (**1:1**) when it fits; otherwise it scales down proportionally to the visible area and the toolbar shows the scale percentage (only when below 100%). Full screen (⌃⌘F) on a matching display is 100%, giving the crispest text;
- The centered toolbar provides **Mission Control** and **Desktop** shortcuts for the remote Mac; **Desktop** becomes **Restore Windows** when pressed again. Live `fps · Mbps` metrics and the active transport badge (`TCP` / `QUIC`) sit on the right;
- In full screen a floating capsule HUD auto-hides at the top edge and reveals after a short dwell, showing remote controls, active transport, and live stats without resizing or squeezing the remote picture;
- Closing the video window disconnects the session and returns to the host list. If audio is being forwarded for this host, the client sends `pauseMedia` first and the server restores the controlled Mac's output after a best-effort pause confirmation (an unresponsive player costs a 0.5 s muted grace period, then output restores anyway; see Known Limitations);
- Keyboard and mouse events are forwarded only while the pointer is inside the video view. Pressing keys or mouse buttons and then moving the pointer out, unfocusing the window, or disconnecting automatically synthesizes release events; modifier flags are also reconciled before each key event to prevent stuck modifiers. When audio is selected and playing for this host, the hardware volume up/down/mute keys stay local; with audio unselected they are forwarded.

## Color Modes

The controller's **Edit → Color** offers two choices; the setting is sent to the server in the `config` packet:

| Mode | Capture | Encode | Bitrate (6016×3384 desktop) | When to use |
|---|---|---|---|---|
| Standard (default) | 8-bit 4:2:0 BT.709 | ProRes 422 | ~1.1–1.9 Gbps measured on a static desktop; full-motion content estimated at up to ~2.9 Gbps from Apple's target-bitrate formula | Everyday use (Thunderbolt bridge) |
| Wide gamut | 10-bit 4:2:2 Display P3 | ProRes 422 (P3 tagged) | ~1.85 Gbps (static desktop) | Smoother gradients; real wide-gamut gain only when capturing a physical P3 display |

ProRes 422 is VBR: a static desktop (editor, terminal) sits in the low-bitrate band, while fullscreen video, scrolling photo walls, and 3D apps approach the estimated ceiling. That scenario has not been measured end to end (the 8h soak used `inputprobe` mouse micro-moves) — it is a documented measurement boundary, not a verified capability.

To be precise: when the server uses a **virtual display**, that display's framebuffer is sRGB (measured: pure red in that space maps to P3 as `0.918 / 0.200 / 0.139`, i.e. sRGB red), so wide gamut does **not** widen the gamut at this layer—it only removes one intermediate quantization step. The real benefit appears when `--display-id` captures a physical P3 display. The controller shows a `P3` badge at the right end of the toolbar for a wide-gamut stream.

ProRes 422 is 10-bit 4:2:2 on the wire, so the client always decodes ProRes to 10-bit—even in Standard mode; the 8-bit figure above refers to the capture pixel format. The HEVC path remains 8-bit 4:2:0.

The UI is localized in English and Simplified Chinese (`Packaging/Resources/{en,zh-Hans}.lproj/Localizable.strings`).

## Required Permissions

| Role | Permission | Purpose |
|---|---|---|
| Controlled Mac | Screen Recording | Required by ScreenCaptureKit; the server cannot start without it |
| Controlled Mac | Accessibility | Required by CGEvent to inject keyboard and mouse events (view-only without it) |
| Controller | Local Network (macOS 15+) | Required to reach Thunderbolt Bridge or LAN addresses (`No route to host` if denied) |

The controller app uses window-local `NSEvent` monitors for keyboard and mouse capture and does not require **Input Monitoring** permission (only the CLI `--input` full-screen mode uses `CGEventTap` and requires Input Monitoring).

`build-app.sh` prefers the local, stable `BoltKVM Local` identity when it exists; only when that identity is absent does it fall back to ad-hoc signing (`-`). Because every rebuild changes the binary `cdhash` under ad-hoc signing, macOS TCC treats each build as a new application and re-prompts for permissions. Create and trust a persistent self-signed certificate once:

```bash
./scripts/make-signing-identity.sh                                  # Create and trust "BoltKVM Local"
BOLTKVM_CODESIGN_IDENTITY="BoltKVM Local" ./Packaging/build-app.sh
```

To regenerate the app icon: `swift scripts/make-icon.swift Packaging/AppIcon.icns`.

## Quick Start

### 1. Build and Deploy

```bash
./Packaging/build-app.sh
```

Copy `dist/BoltKVM.app` to `/Applications` on both Macs. If SSH access to the controlled Mac is configured, `./scripts/deploy-app.sh <remote-host>` builds, uploads, stops any previous instance, and launches the app automatically.

### 2. Set Up the Controlled Mac

Launch the app, select **As the controlled Mac**, grant **Screen Recording** and **Accessibility** permissions as prompted, and relaunch.

On first start, an 8-character connection password is written to `~/.boltkvm-key` (`0600`) and shown at the bottom of the panel:

```text
Connection password abcdefgh (enter once on the client)  Fingerprint E0AF 9869 0698 8829
```

To enable audio capture in app mode on the controlled Mac:

```bash
defaults write io.github.boltkvm server.audio -bool true
```

Then stop and restart the server from the menu bar icon.

### 3. Set Up the Controller

Launch the app, select **As the controller**, click **Add Remote Mac**, and enter the display name, the controlled Mac's Thunderbolt Bridge or wired LAN IP address, port (default `7474`), and the 8-character connection password from the controlled Mac. The controlled Mac's menu bar shows the interface and address it actually listens on (e.g. `en7 192.0.2.20 · port 7474`) — copy that.

- **8-Character Connection Password**: Lowercase letters and digits with lookalikes (`0/o/1/l/i`) removed; case, spaces, and hyphens are ignored on input. Stretched to a 32-byte key via PBKDF2-HMAC-SHA256 (600,000 iterations, per OWASP password-storage guidance). Since 0.17 every deployment generates its own **random salt** (line 2 of `~/.boltkvm-key`) and ships it to the client inside the auth challenge, so precomputation against one deployment cannot be replayed against another. Older clients keep authenticating through a compatibility path (fixed salt) and the server logs the hit; with both ends on the same version the panel fingerprints match, while mixed versions authenticate but the older panel shows the legacy derivation — keep both ends on the same version.
- **256-Bit Static Key**: For higher entropy, click **256-bit key…** on the controlled Mac panel to generate a 64-character hex key and paste it into the controller's password field.
- **Fingerprint Verification**: Both ends display a 16-character hex fingerprint (first 8 bytes of SHA-256) so you can confirm the keys match.
- **Credential Storage**: Controller passwords are stored per host under `~/Library/Application Support/BoltKVM/keys/` (`0600`) rather than the macOS Keychain, avoiding repeated Keychain prompts across local rebuilds.

**Note**: Always enter the literal IP address of the Thunderbolt Bridge interface rather than a `.local` or custom hostname—local proxy tools with fake-ip DNS interception can hijack hostnames and reset the connection.

### Zero-Config Discovery (One Row per Machine)

When the controlled Mac runs with QUIC co-listening (`--transport auto`, default in GUI mode), it advertises `_boltkvm._udp` over Bonjour on Thunderbolt Bridge or wired Ethernet links (Wi-Fi and unknown links are never advertised). The controller automatically browses nearby hosts and merges any discovered host whose resolved address or PSK fingerprint prefix matches a saved host into that single row (showing online status, link type, and QUIC availability) instead of duplicating it.

### 4. Connect

Double-click the host or click **Connect**. Changing the resolution in the host editor automatically rebuilds the remote virtual display on the next connection; picture quality (**Standard** caps stream width at 3840, **Sharp** streams the full 2× backing pixels, capped at 8192 wide for custom sizes over 4096 logical) can be toggled from the controlled Mac's menu bar or settings panel.

The controlled Mac's menu, the settings panel, and the host editor share one resolution catalog: the first two entries are this project's targets, 3008×1692 (Thunderbolt bridge / 32-inch display) and 1728×1117 (MacBook Pro panel), followed by 1920×1080, 2560×1440, 2880×1620, and 3840×2160. A custom size is added to this Mac's catalog and the controlled Mac's menu also lists the current custom size. Custom entries live in this Mac's preferences and are not synchronized to the other machine.

## Audio and Clipboard Behavior

Audio is opt-in per host. The controller writes an explicit selected/unselected/record-only value into byte 7 of the `config` packet; a new server then skips audio capture entirely for an unselected host. Older clients send 0 there, so a new server keeps the legacy "server decides" behavior for them. `--audio-record` sends 3 (capture only): the server still sends audio, but the client neither plays it nor asks the controlled Mac to mute. The wire format is negotiated after authentication: the server advertises 24-bit support in `authOk`, and the controller requests packed 24-bit PCM; old peers fall back to 48 kHz / 16-bit. Both formats are stereo; 96 kHz is not implemented. 24-bit samples are decoded to float32 for the mixer because an int32 player connection is rejected by the current macOS (`-10868`).

When audio is selected:

- The controlled Mac's default output is muted through `AudioOutputMute`; the source keeps playing, and ScreenCaptureKit taps it before the device mute, so the controller receives the complete stream. The original mute/volume state is saved and restored.
- Selecting audio does **not** pause the controlled Mac's Now Playing app.
- Closing the controller first sends `pauseMedia`. The server pauses the app again as a fallback, polls `MRMediaRemoteGetNowPlayingApplicationIsPlaying`, and only restores the output after the player reports stopped (plus a short settle window). If MediaRemote cannot confirm, the output stays muted a little longer rather than leaking a burst.
- A controller output-route change (Bluetooth headphones, wired headphones, a display with speakers) immediately stops local playback and mutes the controller's **whole** default output, pauses the controlled Mac's Now Playing app, then rebuilds the audio graph once and restores the controller output after 2.5 s. The controlled Mac's media does not resume automatically.

### Clipboard Sync

Clipboard sync is bidirectional and enabled by default. It carries plain text, HTML/RTF (with a plain-text fallback), PNG (TIFF is converted), and files/folders as content, not paths. Received files go to `~/Downloads/BoltKVM Clipboard/`, verified per file with SHA-256. Symlinks are not supported: the sender skips folders containing symlinks. Since T11 (2026-12) the two ends exchange a capability announcement at session start: towards **capable peers**, items over 256 KB are announced as metadata only (transferID/UTI/name/size) and the bytes are fetched on demand — via `clipboardRequest` — when the peer's user actually pastes, and folder trees stream as a relative-path manifest written straight into a staging directory (streaming SHA-256, cleaned up on disconnect). Zip packing/extraction and the archive entry safety checks are done in-process (Compression framework + direct central-directory parsing) — `/usr/bin/ditto`, `/usr/bin/unzip` and the `usleep` send pacing are gone. Towards **peers without the capability** (e.g. v0.18.0) the wire format is unchanged byte for byte: a ditto-style zip inside `fileTransfer` chunks (produced by the in-process writer, same container layout, extractable by old receivers); symlink entries are still refused **before** extraction, and the extracted tree is checked againafterwards. Each chunk is also checked against the size the manifest declared for its file; an overflowing chunk aborts the transfer immediately and notifies the peer instead of filling the disk first and failing the comparison at the end. The receiver skips `ConcealedType` / `TransientType` / `AutoGeneratedType`, never simulates ⌘V, and suppresses loops with `NSPasteboard.changeCount` plus a content hash. Items marked `com.apple.is-remote-clipboard` are skipped too: Handoff has already delivered them from another Apple device, and reading them in the background makes macOS fetch the bytes remotely and show the "Pasting From…" progress window. Everything BoltKVM writes back is marked `currentHostOnly`, so the synced item is not advertised through Universal Clipboard to the peer again. Limits are configurable (`client.clipboardMaxMB`, `client.clipboardMaxGB`; server `--clipboard-max-mb` / `--clipboard-max-gb`); non-file items default to 512 MB, and file transfers are bounded by free disk minus 20 GB rather than a fixed 2 GB cap. Interrupted transfers use a `.incoming-*` path and are cleaned up. Disable per host in the editor or with `defaults write io.github.boltkvm client.clipboard -bool false`; the server accepts `--no-clipboard`.

If pasting still shows the "Pasting from …" progress window or the UI stalls, that is macOS Universal Clipboard (Handoff) competing for the paste, not the BoltKVM link. Between devices signed into the same iCloud account with Bluetooth and Wi-Fi on, every single copy makes macOS insert a remote promise item into the other devices' pasteboards; when that promise is the newest item at paste time, macOS ignores the already-synced local content and fetches the bytes over Bluetooth/LAN instead — slow, and on macOS 27 there are confirmed system-level hangs where the fetch never returns. The `clipboard: skipped Universal Clipboard item` log line on either end is the tell. BoltKVM cannot switch the system channel off for you, but you can disable Universal Clipboard alone on the Mac where pasting stalls (app Handoff keeps working; the cost is that Universal Clipboard with your iPhone/iPad stops on that Mac):

```bash
defaults write com.apple.coreservices.useractivityd ClipboardSharingEnabled -bool false
killall useractivityd    # the daemon restarts on demand
```

Set the value back to `true` to restore. BoltKVM's own clipboard sync is unaffected — content always arrives through its own encrypted link within half a second; with the system channel off, ⌘V simply reads the local pasteboard and the popup is gone.

## Command-Line Interface (CLI)

The `boltkvm` CLI shares `BoltKVMCore` with the GUI app and is used for scripted verification and long-running soak tests:

```bash
# Start the server
.build/release/boltkvm server --width 3840 --height 2160 --port 7474 --seconds 0

# Start the client (full-screen Metal render + input capture + auto-reconnect)
.build/release/boltkvm client --host <server-ip> --port 7474 --seconds 28800 \
  --render --switch-mode --input --reconnect

# Run the test suite (all XCTest unit tests; falls back to CLI self-tests on CLT-only machines)
./scripts/test.sh

# Protocol and crypto self-tests (no TCC permissions required)
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest

# Diagnostics
.build/release/boltkvm displays      # List active displays with logical and pixel dimensions
.build/release/boltkvm doctor        # Check TCC permission status
.build/release/boltkvm keygen        # Generate a connection password and print its fingerprint
```

Common server flags:

```bash
--virtual-display builtin          # Built-in CGVirtualDisplay (default); "external" uses an existing display
--virtual-display-size 3008x1692   # Logical resolution of the virtual display
--bind auto                        # Address selection: bridge* Thunderbolt first; with no bridge, falls back to this Mac's wired Ethernet en* (never Wi-Fi); pass 127.0.0.1 for loopback tests
--bind <ipv4>                      # Bind an explicit address (LAN IP, 0.0.0.0, ...); explicit binds never fall back
--transport tcp|quic|auto          # Transport selection (default tcp; quic requires macOS 26+; auto listens on both TCP and QUIC)
--advertise                        # Advertise via Bonjour (_boltkvm._udp, bridge/wired only; requires QUIC listener)
--audio                            # Enable system audio capture (48 kHz stereo; negotiated 16/24-bit, ~1.5/2.3 Mbps)
--local-mute                       # Explicitly mute the controlled Mac's default output (off by default)
--codec prores|hevc|hybrid         # Video encoder (default prores; hybrid = dirty-rect hybrid codec)
--no-clipboard                     # Disable clipboard sync
--clipboard-max-mb 512             # Non-file clipboard item cap
--clipboard-max-gb 0               # Optional file-transfer cap (0 = disk minus 20 GB)
```

The CLI client also supports `--transport tcp|quic|auto` (default `tcp`), `--lock-on-exit` (lock the controlled Mac on clean exit), and `--remote-action N` (send a semantic command after handshake: `1` Mission Control, `2` Desktop, `4/5` Space Left/Right).

Soak and rescue helper scripts:

```bash
./scripts/soak-preflight.sh --host <ip>         # Verify caffeinate, power assertions, ports, and stale processes
./scripts/soak-monitor.sh --client-log <path>   # Sample client liveness and latency metrics every 5 minutes
./scripts/rescue.sh --host <ip>                 # Probe SSH (22), VNC (5900), and BoltKVM (7474) reachability
```

## Releases

Pushing a `v*` tag triggers GitHub Actions to build, run self-tests, package and sign the app bundle, and publish a GitHub Release:

```bash
git tag v0.20.2 && git push origin v0.20.2   # replace with the actual version
```

Pushing `main` alone never publishes a release—`release.yml` only runs for `v*` tags. Make sure CI is green on `main` before tagging.

## Recovery After a Controlled Mac Reboot

```text
Reboot ──► SSH ready ──► Auto-login into Aqua desktop session
                           ├─ Login Item launches BoltKVM.app
                           ├─ App spawns boltkvm-server, creates virtual display, listens on port 7474
                           └─ If stuck at the lock screen → unlock via macOS Screen Sharing (vnc://<ip>)
```

- Run `./scripts/rescue.sh --host <ip>` to check SSH (`22`), VNC (`5900`), and BoltKVM (`7474`) in one step;
- Use **Launch at Login** inside `BoltKVM.app` to supervise the server rather than running the raw CLI binary under `launchd` directly (`launchd` daemons lack a GUI responsible-process identity for Screen Recording TCC).

## Known Limitations

- **Pre-Shared Password Authority**: Any party holding the password can connect and control the remote Mac (past recorded sessions remain protected by X25519 forward secrecy). Rotate the password immediately via **New password…** if exposed; see [ADR-0004](docs/adr/0004-psk-over-pairing-code.md).
- **LAN Bandwidth and Security Boundaries**: The supported path is still a direct Thunderbolt bridge. Since 0.18.0, a controlled Mac without a bridge automatically falls back to listening on **wired Ethernet** (an `en*` interface whose media class is wired, including USB adapters; Wi-Fi and tunnel interfaces are never auto-selected) for the "downgraded from Thunderbolt to wired, same subnet" scenario. Know the boundaries: the default ProRes stream reaches an estimated ~2.9 Gbps under full-motion content (see the Color Mode table), beyond 1 GbE and every Wi-Fi link; audio, video, and clipboard share a single TCP connection, so a large video frame directly delays audio packets and a large clipboard file squeezes video bandwidth. On a wired LAN use `--codec hevc` at a reduced resolution (the server logs this advice when it binds a wired port while encoding ProRes). The default 8-character password's margin is designed for the physical-access threat model of a bridge ([ADR-0004](docs/adr/0004-psk-over-pairing-code.md)); a wired-LAN bind makes the port reachable from the whole subnet, so prefer the 256-bit static key from the panel (the server logs that reminder too). Wi-Fi remains unsupported and is never auto-selected.
- **Single Virtual Display**: Having two high-resolution virtual displays active simultaneously causes ScreenCaptureKit frame rates to drop to 3–8 fps. Use `boltkvm displays` to inspect active displays and terminate external virtual display tools if needed.
- **No Thunderbolt Bridge and No Wired Network**: The controlled Mac still creates and keeps its virtual display (so its resolution can be changed from the menu while accessed through a remote desktop or screen sharing), but does not listen for BoltKVM clients until a bridge or a wired port has an address. The menu bar shows "Display ready, waiting for network"; plugging in the cable starts listening without rebuilding the display, and the menu bar then shows the actual listen address. This prevents the helper from restarting in a loop and the desktop from flipping between two resolutions. `boltkvm doctor` lists every interface `--bind auto` considers and the one it picks.
- **Stale Server Processes**: Ensure no orphaned `boltkvm server` process is running before starting the CLI server manually, or `SCStream` initialization may hang.
- **Secure Input & Lock Screen**: macOS blocks session-level event capture and injection while the lock screen or a Secure Input password field is active; use built-in macOS Screen Sharing (VNC) to unlock a locked screen.
- **Remote Space Switching & System Shortcuts (`⌃⌥←/→/↑/↓`, `⇧⌘Space`)**: Pressing `⌃⌥←/→` switches Spaces on the controlled Mac (translated into semantic commands; `Ctrl+←/→` remains local to the controller). `⌃⌥↑` opens Mission Control, `⌃⌥↓` opens App Exposé, and `⇧⌘Space` opens Spotlight on the controlled Mac. See [2026-12-02 report](docs/reports/2026-12-02-space-switch-forwarding.md).
- **Lock on Disconnect**: Closing the controller window or quitting cleanly locks the controlled Mac via `SACLockScreenImmediate` (controlled by the controlled Mac panel's "Lock screen on disconnect" toggle, on by default; network drops/crashes do not lock; CLI requires explicit `--lock-on-exit`). See [2026-11-15 report](docs/reports/2026-11-15-lock-on-disconnect.md).
- **Single-Monitor Streaming**: The server creates and captures a single virtual display per session.
- **No Audio Output Device**: If `--audio` is enabled on a machine without a usable output device (e.g. a CI runner), the audio path degrades to silence and logs `audio: playback unavailable (...)`; video and input keep working, the server no longer crashes, and the client retries when a device appears.
- **Output Route Changes / Bluetooth Reconnect**: When Bluetooth headphones disconnect and reconnect, or a display with speakers is plugged in, the default output changes. The controller immediately stops forwarded playback and mutes its whole default output, asks the controlled Mac to pause Now Playing, rebuilds the audio graph once after the route settles (log: `audio: playing to <default device> (...; graph #n)`), and restores the controller output after 2.5 s. If audio is still silent, look for `audio: retrying output` / `audio: playback unavailable`. Selecting audio alone does not pause the controlled Mac; it mutes its output. Closing the controller does pause it; the server then makes a best-effort confirmation before restoring output (an unresponsive player costs a 0.5 s muted grace period, then output restores anyway). With audio unselected, the controller sends no mute/pause command and the server captures no audio.
- **Controlled Mac Output Mute**: After the controller selects audio, the server logs `audio: client selected audio; local output is muted`; Now Playing keeps playing. On a deliberate close, the controller sends `pauseMedia`, the server makes a best-effort confirmation (`audio: Now Playing confirmed paused; restoring output`) and then restores the saved mute/volume (`audio: restored local output ... aggregate members`). If a player ignores MediaRemote pause, the server logs `pause not confirmed` and holds the output mute a little longer (0.5 s) before restoring anyway.
- **Virtual Display Failure**: If the virtual display still cannot be created after retries, the server exits with status 3 and lets the supervisor restart it; it never falls back to streaming the operator's local desktop.

## Milestones

Background and target metrics are documented in the [Project Charter](docs/design/project-charter.md).

- [x] **M0 Preflight**: Virtual display and Thunderbolt Bridge baseline ([report](docs/reports/2026-10-21-m0-display.md); the display layer passed, while physical unplug/headless re-test, sleep/wake, audible audio, and the physical latency baseline remain tracked in [Open Items](docs/plans/open-items.md))
- [x] **M1 Visual Equivalence**: Capture → hardware encode → direct TCP → hardware decode → Metal present at 60 fps, SSIM 0.984 ([report](docs/reports/2026-10-21-m1-pipeline.md))
- [x] **M2 Input Pipeline**: System shortcuts, modifier synchronization, and continuous scroll phases ([report](docs/reports/2026-10-21-m2-input.md))
- [x] **M3 Stability**: TCC preflight, auto-reconnect, 8-hour soak ([soak report](docs/reports/2026-10-22-m3-soak-8h.md)) and 8-hour CLI input continuity ([night-run report](docs/reports/2026-10-22-night-run.md))
- [x] **App Packaging**: Dual-role app bundle, built-in virtual display, multi-host manager, optional audio, and CI releases ([report](docs/reports/2026-10-22-app-conversion.md))

## Documentation Index

> Detailed design documents, ADRs, plans, and verification reports under `docs/` are maintained in Chinese.

- [Project Charter](docs/design/project-charter.md)
- [Open Items](docs/plans/open-items.md)
- [Release Guide](docs/releasing.md)
- [v0.20.2 Release Notes](docs/reports/2026-12-10-v0.20.2-release.md) · [v0.20.1 Release Notes](docs/reports/2026-12-10-v0.20.1-release.md) · [v0.20.0 Release Notes](docs/reports/2026-12-10-v0.20.0-release.md)
- [T12 Chunked AEAD & Buffer Pool Report](docs/reports/2026-12-10-chunked-aead.md)
- [Performance Gate & Slimming Report](docs/reports/2026-12-08-perf-slimming-gate.md)
- [2026-12-07 M3 Spike Report (QUIC / Dirty-Rect / Clipboard)](docs/reports/2026-12-07-m3-spikes.md)
- [Wired LAN Fallback Report](docs/reports/2026-12-06-wired-lan-fallback.md)
- [Space Switch & Remote Shortcuts Report](docs/reports/2026-12-02-space-switch-forwarding.md)
- [Lock on Disconnect Report](docs/reports/2026-11-15-lock-on-disconnect.md)
- [B5 Frame Rate & Latency Report](docs/reports/2026-10-23-b5-latency.md) · [Audio & GUI Stability Report](docs/reports/2026-10-23-audio-and-gui-stability.md)
- [Verification Report Index](docs/reports/README.md)
- [Architecture Decision Records (ADR) Index](docs/adr/README.md), [Plans](docs/plans/)

## Requirements

- macOS 15+ on Apple Silicon; optional QUIC four-stream transport requires macOS 26+ (older systems automatically use TCP);
- **ProRes (default) needs a ProRes hardware engine**: M1 Pro / Max / Ultra and later Pro-class chips. Base M1/M2/M3 machines (MacBook Air, base Mac mini, …) do not have the engine and should use `--codec hevc`. The server probes automatically and announces the software fallback in its log and the client status; ProRes on those chips is software encoding and cannot hold 60 fps at 6K;
- Direct Thunderbolt Bridge connection; wired Ethernet in the same subnet is a supported compatibility path since 0.18.0 (the controlled Mac falls back to it automatically — see Known Limitations for bandwidth and security notes); Wi-Fi is unsupported;
- Swift 6 / Xcode Command Line Tools to build from source (macOS 26+ SDK required to compile the QUIC engine);
- Both CI and Release workflows run on `macos-26` runners (deployment target remains macOS 15+); toolchain notes and pitfalls are recorded in [docs/releasing.md](docs/releasing.md).

## Contributing

Read [AGENTS.md](AGENTS.md) before submitting changes. Every self-contained change must build cleanly, pass tests, and update relevant documentation in the same commit.

## License

[MIT](LICENSE). Third-party license notices are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
