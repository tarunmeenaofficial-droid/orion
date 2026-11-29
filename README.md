# ORION

Your iPhone 16 Pro as a low-latency **touchscreen, trackpad, keyboard, speaker, file-transfer tool and
projector remote** for your Windows PC (built for an HP Victus: i5-13420H + RTX 4050).

| Part | What it is |
|---|---|
| `ios/` | Native SwiftUI + UIKit iPhone app (VideoToolbox, Metal-backed AVSampleBufferDisplayLayer, AVAudioEngine) |
| `windows/agent/` | **Orion Agent** — C++20 tray app: QR pairing, files, power, display/projector, privacy, audio controls |
| Sunshine (installed by the installer) | Proven open-source streaming host: capture + Quick Sync/NVENC + Opus |
| `third_party/` | moonlight-common-c, mbedTLS 3.6 LTS, nlohmann/json, Nayuki QR (pinned, see `third_party/VERSIONS.txt`) |

Start here: **[docs/SETUP.md](docs/SETUP.md)** (everything is free — no Mac needed).
Design: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) · Protocol: [docs/PROTOCOL.md](docs/PROTOCOL.md) ·
Decisions: [docs/DECISIONS.md](docs/DECISIONS.md) · Test report: [docs/TESTING.md](docs/TESTING.md) ·
Maintenance: [docs/MAINTENANCE.md](docs/MAINTENANCE.md) · Licenses: [LICENSES.md](LICENSES.md)

## Build commands
| Target | Command | Needs |
|---|---|---|
| Agent tests (Linux/macOS) | `cmake -S tests -B build/tests -G Ninja && cmake --build build/tests && build/tests/agent_tests && build/tests/ios_native_tests` | CMake, C++20 |
| Agent `.exe` from Linux/macOS | `pip install ziglang && tools/build_agent_zig.sh` | Python 3 |
| Agent `.exe` on Windows | `cmake -S windows/agent -B build/agent -A x64 && cmake --build build/agent --config Release` | VS 2022 Build Tools |
| iPhone app (no Mac) | push to GitHub → Actions → **iOS** → download `Orion-unsigned-ipa` | free GitHub account |
| iPhone app (with a Mac) | `cd ios && xcodegen generate && open Orion.xcodeproj` | Xcode 16 |
