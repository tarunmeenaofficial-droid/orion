# ORION test report

**Environment where tests were run:** Linux sandbox (Ubuntu 24.04, 2-core Xeon 2.1 GHz VM), GCC 13, Zig 0.17
(clang + MinGW-w64) for the Windows cross-build. **No Windows machine, iPhone, Mac/Xcode or Sunshine host was
available to this build**, so nothing below claims hardware results. Results dated 2026-11-29.

## Executed and passing
| Suite | What it covers | Result |
|---|---|---|
| `tests/agent_tests` — unit | hex/base64url, framing (oversize, truncated, non-object, JSON depth bomb), filename sanitizing (traversal, reserved `CON/COM1`, ADS `:`, control chars, Unicode, 300-char names), path resolution (`..`, absolute, `//`, symlink escape), collision naming, SHA-256 vector, SAS stability + shared vector `360526`, uniform PIN digits, identity generation | **pass** |
| `tests/agent_tests` — integration (real TLS 1.3 + 1.2 over loopback, same server code as Windows) | wrong pin → client aborts (MITM); no client cert / unknown device rejected; pairing: wrong code, correct QR nonce, SAS equality on both sides, Sunshine PIN relay, **nonce replay rejected**, manual code (case-insensitive), **local decline**, brute-force window close after 5 attempts; hello/epoch; **duplicate command not re-executed**; stale epoch rejected; parallel control connections; invalid action; unsupported feature reported honestly | **pass** |
| ″ file transfer | 5 MB upload byte-exact + SHA-256; duplicate name → `name (1).ext`; `../../../evil.sh` stays inside the folder; checksum mismatch → error + no file left; empty file; invalid tid; 2^60-byte offer → `no_space`; **resume after dropped connection** at exact offset; download from offset with SHA-256; listing; `..` / unknown folder rejected | **pass** |
| ″ large file / memory | 512 MiB streamed upload: **77–132 MiB/s over loopback TLS on a 2-core VM, RSS growth ≤ 1 MiB** (bounded memory) | **pass** |
| ″ robustness | 8 concurrent clients × 20 requests; malformed frame → `invalid` without crash; revoke closes sessions and blocks reconnect | **pass** |
| Same suite under **AddressSanitizer + UBSan** | memory errors, UB, leaks | **100/100 pass, no sanitizer reports** (RSS check skipped: ASan shadow memory) |
| `tests/ios_native_tests` | the iPhone's C layer: **moonlight-common-c + ENet + nanors + mbedTLS (PSA) compiled without errors**; RSA-2048 identity, PEM↔DER, cert signature extraction, sign/verify (+ tamper and wrong-key rejection), AES-128-ECB FIPS-197 vector, a full **GameStream pairing handshake** (client ↔ simulated Sunshine) | **18/18 pass** |
| Windows cross-build | `OrionAgent.exe` x64, GUI subsystem, static, **0 warnings**, imports only Windows system DLLs + UCRT; 1.8 MB | **built** |

Totals: **101 agent tests + 18 native tests passing** (also re-pairing a trusted phone and parallel control connections).

## Defined, not yet executed (need GitHub Actions or hardware)
| Item | How it runs | Status |
|---|---|---|
| Swift app compiles; XCTest (coordinate mapping at 16:9 corners/center/margins, zoom anchor & clamping, frame encoding, SAS vector, QR parsing, Annex-B→AVCC, Tailscale detection, Hold-Keys state machine) | `.github/workflows/ios.yml` on macOS 15 / Xcode 16 | **not run** — no Swift toolchain here |
| MSVC build + CLI smoke test | `.github/workflows/windows.yml` | **not run** |

## Acceptance matrix (spec §17-19) — hardware tests
All **BLOCKED** until run on the HP Victus + iPhone 16 Pro. Procedures:

| ID | Procedure | Expected | Status |
|---|---|---|---|
| UI-01 | Fresh install → Pair; relaunch app | Saved launch connects with no taps; Cancel works; offline reason accurate | blocked |
| UI-02 | Stream landscape; swipe handle | No header/icons; full 16:9; drawer opens/closes without session restart | blocked |
| UI-03 | Mousepad ↔ Keyboard ↔ Touch ×10 | Same live desktop on top; cursor/session preserved | blocked |
| IN-01 | Tap all 4 corners + center at 100/125/150 % scaling; pinch; rotate | Clicks land on target; margins ignored | blocked |
| IN-02 | Win+P, Ctrl+Shift+Esc, Alt+Tab, sticky Ctrl, arrows, typing "नमस्ते/日本"; airplane mode while holding Ctrl + left button | Shortcuts work; held Ctrl/button released on host | blocked |
| NET-01 | Router WAN unplugged | Discover, pair, stream, input all work | blocked |
| NET-02 | iPhone on 5G, PC at home (Tailscale); then join home Wi-Fi | Internet route works; falls back/changes route automatically | blocked |
| NET-03 | Congestion/loss (e.g. microwave, `clumsy` on PC), router restart | Recovers; input stays responsive | blocked |
| AUD-01/02 | Music + movie + game; iPhone/Laptop/Both; AirPods; phone call interruption; screen lock (audio only) | Clean audio, routing restored on disconnect | blocked |
| FILE-01/02 | HEIC, ProRAW DNG, ProRes MOV, Live Photo, PDF, ZIP, 10 GB file, pause/resume, airplane mode mid-transfer | SHA-256 match; names/metadata preserved; no false success | blocked (protocol part passes off-device) |
| SYS-01 | Reboot PC | Agent starts with no window; tray present; idle 0 % CPU, no encoding | blocked |
| SYS-02 | HDMI projector: 4 modes, mode change, unplug during change | Correct target, rollback works | blocked |
| SYS-03 | Privacy with/without virtual display; kill app; kill agent; Ctrl+Alt+Shift+F12 | Panel physically off; auto-restore; unsupported shown honestly | blocked |

## Performance (to measure on hardware)
Targets from the brief: first local frame 1–3 s, input-to-photon p50 20–50 ms on good LAN. Measure with a 240 fps
slow-motion video of the phone and laptop screens (tap → laptop change) — 30+ trials, report p50/p95/p99.
The app's drawer shows **measured** RTT (moonlight-common-c estimate), decoded FPS and bitrate — never fixed values.
