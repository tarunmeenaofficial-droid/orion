# ORION

**Turn an iPhone into a low-latency remote desktop for a Windows PC:** live screen, touch, trackpad, keyboard,
speaker, clipboard and lossless file transfer, over Wi-Fi, a direct laptop hotspot, USB cable or the Internet.

[![iOS](https://github.com/tarunmeenaofficial-droid/orion/actions/workflows/ios.yml/badge.svg)](https://github.com/tarunmeenaofficial-droid/orion/actions/workflows/ios.yml)
[![Windows agent](https://github.com/tarunmeenaofficial-droid/orion/actions/workflows/windows.yml/badge.svg)](https://github.com/tarunmeenaofficial-droid/orion/actions/workflows/windows.yml)
![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue)
![Platforms](https://img.shields.io/badge/platforms-iOS%2017%2B%20%7C%20Windows%2011-lightgrey)

Developed and tested on an iPhone 16 Pro + HP Victus (i5-13420H, RTX 4050).

---

## Highlights

- **Hardware-accelerated streaming:** NVENC / Quick Sync encode on the PC, VideoToolbox decode on the iPhone,
  60 or 120 FPS, HEVC or H.264, with an **adaptive quality ladder** (bitrate → FPS → resolution) that backs off
  on a busy link and recovers after it clears.
- **One-scan secure pairing:** QR code + mutual TLS + a 6-digit verification code
  (`SHA-256(agentFP ‖ clientFP ‖ nonce)`) computed independently on both devices, so a man-in-the-middle is
  detected even when pairing manually. Single-use nonces, brute-force lockout, revoke from either side.
- **Lossless file transfer:** untouched originals (HEIC, ProRAW, HEVC, ProRes) with metadata, SHA-256 verified on
  the wire *and* after writing to disk, resumable at the exact byte offset, path-traversal-safe.
  **~104 MiB/s** over loopback TLS in the agent benchmark with flat memory.
- **Direct-hotspot low-latency mode:** the laptop's own hotspot gives a one-hop link with no router or Internet.
  The agent tunes Wi-Fi power saving, media-streaming mode and background scans only while a phone is connected.
- **Away from home:** Tailscale (WireGuard) route, end-to-end encrypted, no open ports. The app probes every route
  with a real TLS handshake and switches with hysteresis.
- **Live stats overlay:** measured latency, ping, FPS, bitrate, packet loss and link band, never fixed numbers.
- **Tiny, quiet PC agent:** C++20 + Win32, statically linked, ~1.8 MB, 0 % CPU when idle, runs as a tray app.

## Architecture

```
 iPhone (Orion iOS, Swift)                              Windows PC
 ┌─────────────────────────────┐   Moonlight protocol   ┌───────────────────────────────┐
 │ SwiftUI UI · UIKit gestures │ ◄─── video (RTP+FEC) ──│ Sunshine (capture + NVENC/QSV)│
 │ VideoToolbox → AVSample-    │ ◄─── audio (Opus) ─────│                               │
 │   BufferDisplayLayer        │ ──── input (AES-GCM) ─►│                               │
 │ moonlight-common-c + mbedTLS│                        └───────────────────────────────┘
 │                             │   mTLS, TCP 47900      ┌───────────────────────────────┐
 │ AgentClient (Network.fw)    │ ─────────────────────► │ Orion Agent (C++20, Win32)    │
 │  pairing · files · power ·  │                        │  QR pairing, file transfer,   │
 │  display · privacy · audio  │                        │  power, display/projector,    │
 └─────────────────────────────┘                        │  privacy, Wi-Fi tuning, tray  │
                                                        └───────────────────────────────┘
```

**What is mine vs. what is reused.** Screen capture and encoding use [Sunshine](https://github.com/LizardByte/Sunshine)
and the client protocol uses [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c), both
proven open-source projects, instead of a from-scratch engine (reasoning in [DECISIONS.md](docs/DECISIONS.md)).
ORION's own code is the **native iPhone app** (UI, gestures, decode/render pipeline, audio jitter buffer, adaptive
quality, route selection, session state machine) and the **Orion Agent** (pairing protocol, mTLS server, file
transfer, display/power/privacy control, Wi-Fi tuning, installer).

Deep dives: [Architecture](docs/ARCHITECTURE.md) · [Protocol](docs/PROTOCOL.md) ·
[Decisions](docs/DECISIONS.md) · [Testing](docs/TESTING.md) · [Setup](docs/SETUP.md)

## Testing

- **101 agent tests** (unit + integration over real TLS 1.2/1.3): pairing, MITM and replay rejection, idempotent
  commands, file transfer with resume, path traversal, 8 concurrent clients, malformed frames.
- The same suite runs under **AddressSanitizer + UBSan** in CI with no reports.
- **18 native tests** for the iPhone's C layer, including a full GameStream pairing handshake against a simulated host.
- iOS **XCTest unit + UI smoke tests** on the simulator in CI (coordinate mapping, Annex-B → AVCC, adaptive ladder, QR parsing).

Hardware latency (input-to-photon) measurements are in progress; see [TESTING.md](docs/TESTING.md) for the method.

## Getting started

Everything is free and **no Mac is needed**. Full guide: **[docs/SETUP.md](docs/SETUP.md)**.

1. **PC:** download `OrionSetup.exe` from [Releases](https://github.com/tarunmeenaofficial-droid/orion/releases/latest) and run it (sets up Sunshine + Orion Agent, shows a pairing QR).
2. **iPhone:** download `Orion.ipa` from the same release and install it with Sideloadly.
3. **Pair:** open Orion → *Pair PC* → scan the QR → confirm the 6-digit code on the PC.

## Build from source

| Target | Command | Needs |
|---|---|---|
| Agent tests (Linux/macOS) | `cmake -S tests -B build/tests -G Ninja && cmake --build build/tests && build/tests/agent_tests && build/tests/ios_native_tests` | CMake, C++20 |
| Agent `.exe` from Linux/macOS | `pip install ziglang && tools/build_agent_zig.sh` | Python 3 |
| Agent `.exe` on Windows | `cmake -S windows/agent -B build/agent -A x64 && cmake --build build/agent --config Release` | VS 2022 Build Tools |
| iPhone app (no Mac) | push to GitHub → Actions → **iOS** → download `Orion-unsigned-ipa` | free GitHub account |
| iPhone app (with a Mac) | `cd ios && xcodegen generate && open Orion.xcodeproj` | Xcode 16 |

## Tech

Swift · SwiftUI · UIKit · VideoToolbox · AVFoundation · Network.framework · C++20 · Win32 · mbedTLS ·
moonlight-common-c · Sunshine · CMake · GitHub Actions

## License

GPL-3.0-or-later, because ORION links moonlight-common-c and is built around Sunshine (both GPL-3.0).
Component versions and licenses: [LICENSES.md](LICENSES.md).

Built by **[Tarun Meena](https://github.com/tarunmeenaofficial-droid)** ·
[LinkedIn](https://www.linkedin.com/in/tarun-meena-b331a0444)
