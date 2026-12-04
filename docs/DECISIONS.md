# Engineering decisions and changes vs. the brief

| # | Brief proposed | Implemented | Why it is better |
|---|---|---|---|
| 1 | Custom C++ capture/encode host, "evaluate Sunshine/WebRTC" | **Sunshine** for capture/encode/audio/input + **moonlight-common-c** in the app, plus our own **Orion Agent** for everything Sunshine lacks | Sunshine already has DXGI/WGC capture, Quick Sync/NVENC low-latency tuning, FEC, IDR/RFI recovery, Opus, touch injection and secure-desktop handling, proven at scale. A fresh engine could not be tested here and would be slower. Consequence: GPL-3.0. |
| 2 | QR with endpoint hints + nonce + fingerprint | Same, **without the Sunshine PIN in the QR**. PIN is delivered only after the PC user clicks Allow, over the pinned TLS channel | A photographed QR alone cannot pair a device |
| 3 | "Confirm code/fingerprint on both devices" | 6-digit SAS = SHA-256(agentFP ‖ clientFP ‖ nonce), computed independently on both sides; mismatch aborts | Detects a man-in-the-middle even for manual (no-QR) pairing |
| 4 | Separate credentials for stream and control | **One client identity** (RSA-2048 cert in the Keychain) for Sunshine and the agent | One pairing, one revoke; nothing to keep in sync |
| 5 | WebRTC/ICE/TURN or private overlay, server infra | **Tailscale** (WireGuard mesh) | Zero servers/cost, E2E encrypted, P2P with NAT traversal, no public listener. Relay (DERP) cannot decrypt. |
| 6 | Session epoch | **Per-connection** epoch + per-device idempotency cache | Parallel route probes and file connections never invalidate each other; replayed commands never execute twice |
| 7 | TLS library unspecified | **mbedTLS 3.6 LTS** on the agent (and for moonlight-common-c's PSA crypto on iOS) | Portable: the exact agent server code is integration-tested on Linux over real TLS, then cross-compiled to Windows; no OpenSSL binaries on iOS |
| 8 | Agent language unspecified | **C++20 + Win32 only**, statically linked (1.8 MB, no VC++ redistributable) | Tiny footprint; idle = blocked threads, 0 % CPU |
| 9 | Privacy: "documented display APIs/backlight" | Capture-excluded black window (`WDA_EXCLUDEFROMCAPTURE`) at brightness 0 (a virtual-display option existed until 1.6 and was removed in 1.7.0) | Works on every laptop with no driver install; the stream still sees the real desktop. Crash-safe restore + 20 s watchdog + local hotkey |
| 10 | Display changes with rollback | Two-phase commit: apply → phone confirms → else auto-rollback after 15 s | The phone can only confirm if the stream survived the change |
| 11 | Double tap = double click | Every tap is a click immediately; **Windows** forms the double-click | Removes ~250 ms delay from every single click |
| 12 | Custom QWERTY in portrait (reference image) | **Native iOS keyboard** + special-key strip (Esc/Tab/arrows/Del/Enter, F1-F12, Nav page) + Hold Keys | Real IME/multilingual typing, dictation, autocorrect off; shortcuts still send real key events |
| 13 | Render cursor locally | **Host-rendered cursor** (Sunshine) | A local cursor would duplicate Sunshine's; documented as a v2 item |
| 14 | HEVC optional, AV1 after testing | H.264 + HEVC Main negotiated; **AV1 not advertised** | AV1 needs device testing (A18 Pro can decode it) — kept out until measured |
| 15 | iOS build requires Xcode | **XcodeGen + GitHub Actions macOS runner** → unsigned IPA → **Sideloadly** | Free and works without owning a Mac |

## Known limitations (v1)
* **Ctrl+Alt+Del** cannot be injected (Windows SAS protection) — the app says so; Task Manager/Lock shortcuts provided.
* **Changing Windows' default output device** uses an undocumented API, so the app shows the device but doesn't switch it.
  iPhone-only audio uses Sunshine's virtual sink (no switching needed).
* **Bulk transfers in the background:** iOS suspends apps; keep Orion open for multi-GB transfers (they resume if interrupted).
* **Changing audio output iPhone ⇄ PC** restarts the stream (~1 s): Sunshine decides host playback at launch.
* **Orientation:** if Portrait Orientation Lock is on, iOS may refuse landscape; the viewer still works (aspect-fit).
