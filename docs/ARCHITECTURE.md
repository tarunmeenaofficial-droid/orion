# ORION — Architecture

ORION turns an iPhone 16 Pro into a low-latency touchscreen, trackpad, keyboard, speaker,
file-transfer tool and projector remote for an HP Victus (i5-13420H, RTX 4050, Windows 11).

## 1. Key decision: proven streaming core + custom Orion Agent

| Concern | Built from scratch | Chosen |
|---|---|---|
| Desktop capture (DXGI/WGC), cross-adapter copy, cursor, device-lost | months, untestable without hardware | **Sunshine** (mature, used by millions of Moonlight users) |
| Hardware encode (Quick Sync / NVENC / AMF), low-latency tuning, FEC, adaptive bitrate | very hard | **Sunshine** |
| WASAPI loopback + Opus, virtual sink so audio can play on iPhone only | hard | **Sunshine** |
| SendInput, touch injection, UIPI/secure-desktop handling | medium | **Sunshine** |
| Client protocol, RTP depacketizer, FEC, encrypted control/input | very hard | **moonlight-common-c** compiled into the iOS app |
| QR pairing, file transfer, power, display/projector, privacy mode, trusted devices, startup status | not in Sunshine | **Orion Agent** (this repo, C++) |
| iPhone UI, VideoToolbox decode, Opus playback, gestures, keyboard | — | **Orion iOS** (this repo, Swift/SwiftUI/UIKit) |

Why: Sunshine + moonlight-common-c already deliver ~1-frame encode/decode latency with NVENC/QSV
and VideoToolbox, FEC, packet-loss recovery and IDR-on-loss. Re-implementing that would
produce a worse engine and leave no time for ORION's own features. Licensing consequence:
moonlight-common-c and Sunshine are **GPL-3.0**, so ORION is GPL-3.0 (see `LICENSES.md`).

```
 iPhone 16 Pro (Orion iOS)                              HP Victus (Windows 11)
 ┌────────────────────────────┐   Moonlight protocol   ┌──────────────────────────────┐
 │ SwiftUI UI / UIKit gestures│ ◄──── video (RTP+FEC) ─│ Sunshine service (SYSTEM)    │
 │ VideoToolbox → AVSample-   │ ◄──── audio (Opus) ────│  capture → QSV/NVENC → RTP   │
 │   BufferDisplayLayer       │ ──── input (AES-GCM) ─►│  WASAPI loopback → Opus      │
 │ moonlight-common-c + mbedTLS│ ── HTTPS 47984 pinned ►│  SendInput                    │
 │                            │                        └──────────────────────────────┘
 │ AgentClient (Network.fw)   │ ── TLS 1.2/1.3 mTLS ──►┌──────────────────────────────┐
 │  power / display / privacy │     TCP 47900          │ OrionAgent.exe (per-user)    │
 │  files / audio info / pair │                        │  tray, pairing QR, files,    │
 └────────────────────────────┘                        │  power, SetDisplayConfig,    │
                                                       │  privacy, Sunshine PIN relay │
                                                       └──────────────────────────────┘
```

## 2. Components

### 2.1 Sunshine (pinned release, installed by `windows/installer/install.ps1`)
Configured by the installer: random admin credentials (stored DPAPI-encrypted for the agent),
`origin_web_ui_allowed = lan`, encoder **auto** (agent can switch Auto / Intel QSV / NVIDIA NVENC),
`virtual_sink` used when the phone asks for iPhone-only audio. Runs as the `SunshineService`
Windows service, which launches the capture process in the active console session (never Session 0).

### 2.2 Orion Agent (`windows/agent`, C++20, Win32 + mbedTLS)
* Runs per user at logon via a Scheduled Task (`OrionAgent`), no window, tray icon only.
* TLS server on TCP **47900** (mbedTLS). Server identity = self-signed EC P-256 cert generated on
  first run, private key DPAPI-protected. Clients authenticate with the **same RSA-2048 client
  certificate they pair with Sunshine**; the agent only accepts certificate fingerprints in its
  trust store.
* Advertises `_orion._tcp` via Windows DNS-SD (`DnsServiceRegister`); Sunshine advertises `_nvstream._tcp`.
* Features: pairing (QR + verification code + local consent), Sunshine PIN relay, power,
  display topology & modes with rollback, privacy mode with watchdog restore, file transfer with
  SHA-256 + resume, audio endpoint info/volume/mute, startup status, trusted-device revoke.
* Idle cost: one blocked `accept()` thread + message loop; no polling, no capture, no encoding.

### 2.3 Orion iOS (`ios/`, Swift 5.10, iOS 17+)
* SwiftUI for screens; UIKit (`StreamView`) for the video layer and precise gestures.
* `MoonlightCore` local Swift package: moonlight-common-c + ENet + nanors + mbedTLS (PSA crypto)
  + `OrionCrypto` (C helpers for pairing: RSA keygen, X.509 self-signed cert, AES-ECB, signature
  verify). One identity (RSA key + cert) in the Keychain is used for Sunshine and the agent.
* Video: Annex-B NAL units → AVCC `CMSampleBuffer` → `AVSampleBufferDisplayLayer`
  (`DisplayImmediately`), hardware decode through VideoToolbox, no SwiftUI state per frame.
* Audio: Opus (libopus via `alta/swift-opus`) → `AVAudioEngine` source node with a bounded
  jitter buffer (≈ 40 ms target, 120 ms cap, drop-oldest).

## 3. Pairing (one QR pairs both channels)
1. User chooses **Pair iPhone…** in the tray (explicit local consent). Agent shows a window with a
   QR code valid for 120 s:
   `orion://pair?v=1&n=<host name>&id=<host id>&a=<ip,ip,...>&p=47900&fp=<agent cert SHA-256>&k=<nonce>&pin=<4 digits>`
2. iPhone scans (or types the 8-character manual code + IP), creates its identity if missing, opens
   TLS to the agent **pinning `fp`**, sends `pair.request{nonce, deviceName, deviceId}` with its
   client cert.
3. Both screens show the same 6-digit verification code `SAS = SHA256(agentFP‖clientFP‖nonce)`.
   The user clicks **Allow** on the PC. Nonce is single-use; expired/replayed nonces are rejected.
4. Agent stores the client fingerprint (trusted), then drives Sunshine: waits for the pending
   pairing from that device (`GET /api/pin`) and submits the PIN (`POST /api/pin`). The iPhone runs
   the standard Moonlight pairing handshake with the same PIN in parallel. Result: both Sunshine
   and the agent trust the same client certificate.
5. Revoke from either side: iPhone *Forget device*, or tray *Trusted devices → Revoke*, which
   removes the agent trust entry and unpairs it in Sunshine.

## 4. Connection & routing
Route candidates, in user-selected order (**Internet first / LAN first / Fastest**):
* LAN: Bonjour-resolved address, last-known LAN IPs (identity is the pinned certificate, never the IP).
* Internet: the PC's **Tailscale** address (100.x / MagicDNS). Tailscale gives an authenticated,
  WireGuard-encrypted, direct peer-to-peer path (DERP relay only if NAT blocks direct; relays
  cannot decrypt). No port forwarding, no public listener, no server to run, free.
Each candidate is probed with a real agent TLS handshake (proves the *host*, not just "internet").
Fastest = lowest handshake RTT. Hysteresis: a new route must win by ≥ 25 % for 3 probes before a
live session moves. On loss: release held inputs, reconnect with backoff 0.5, 1, 2, 4, 8, 15 s
(cap), resume stream (`/resume`), request IDR. Manual disconnect disables auto-reconnect until the
user taps Connect or relaunches (per preference).

## 5. State machine (iOS `SessionModel`)
`unpaired → pairing → saved → connecting → authenticated → negotiating → streaming →
reconnecting → (streaming | offline | disconnected)`. "Streaming" is entered only on the **first
decoded frame**, never on transport connect. Every state has a timeout, a cancel path and a
user-visible reason (`hostUnreachable`, `localNetworkDenied`, `authFailed`, `networkUnavailable`,
`sunshineNotRunning`, `pairingRequired`).

## 6. Privacy mode (honest implementation)
Goal: laptop panel physically dark, remote session still live, PC awake.
* **Preferred**: a signed virtual display (Virtual Display Driver, MIT, signed) installed only with
  explicit consent by the installer. Privacy ON = `SetDisplayConfig` topology "external only" onto the
  virtual display → internal panel is *off* (not black), Sunshine captures the virtual display.
* **Without** the virtual display, turning the only panel off leaves nothing to capture; the
  agent reports `unsupported: needs virtual display` and the UI disables the toggle with that
  reason. A black overlay is never presented as "panel off".
* Safety: original topology saved before change; restored on toggle-off, session loss
  (watchdog 20 s without heartbeat), agent exit, or local hotkey **Ctrl+Alt+Shift+F12**.
  Projector topology is preserved (privacy turns off only the internal panel path).

## 7. Display & projector
`QueryDisplayConfig` / `SetDisplayConfig` with `SDC_TOPOLOGY_INTERNAL | CLONE | EXTEND | EXTERNAL`
(the documented API behind Win+P). Modes per display are enumerated with `EnumDisplaySettingsEx`.
Every change is a **two-phase commit**: apply → phone must confirm within 15 s → otherwise
automatic rollback to the saved topology. The phone re-requests IDR after a change.

## 8. File transfer
Separate TLS stream to the agent (own connection, so bulk data never blocks control messages),
64-bit sizes/offsets, 1 MiB chunks, SHA-256 over the whole file, `.orionpart` temp file,
atomic rename only after hash match, resume by transfer ID + offset, collision-safe names,
path traversal/symlink/reserved-name rejection, free-space check. Upload throughput is paced
while a stream is active so input/audio/video keep priority.

## 9. Security summary
* No unauthenticated listener: agent rejects any client cert not in the trust store (except during
  an open, user-initiated 120 s pairing window, and then only with the QR nonce).
* Sunshine web UI bound to LAN, random admin password stored DPAPI-encrypted.
* Separate permissions per trusted device: `input`, `files`, `power`, `display` (default all on).
* Frame size caps (16 MiB), JSON depth/size limits, per-connection rate limits, command IDs for
  idempotency, session epoch to drop stale commands after reconnect.
* No secrets in logs. Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) on iOS,
  DPAPI (CurrentUser) on Windows. Crypto only from mbedTLS / CryptoKit / Security.framework.
