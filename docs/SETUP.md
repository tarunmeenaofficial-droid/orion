# ORION setup (Windows laptop + iPhone, no Mac, no cost)

## 1. Windows PC (≈ 5 minutes)
1. Download `Orion-Windows.zip` (from this repo's GitHub Actions → **Windows agent**, or build it — see README).
2. Extract, right-click **install.ps1 → Run with PowerShell**, approve the admin prompt, answer **Y**.
   The script:
   - installs **Sunshine** with winget (if missing) and gives it a random admin password,
   - installs **Orion Agent** to `C:\Program Files\Orion`, stores Sunshine's password **DPAPI-encrypted**,
   - adds one firewall rule (TCP 47900, only from your LAN and Tailscale's 100.64.0.0/10),
   - registers the **OrionAgent** scheduled task (starts at sign-in, no window, restarts if it crashes),
   - optionally installs **Tailscale**, then shows the **pairing QR code**.
3. Optional, for Privacy mode: install the signed **Virtual Display Driver**
   (https://github.com/VirtualDrivers/Virtual-Display-Driver/releases). Without it the Privacy toggle is
   disabled with an explanation — Orion never fakes a "screen off" with a black overlay.

**Victus tips:** keep the laptop on AC power. In Windows *Settings › System › Display › Graphics*, leave Sunshine
on "Let Windows decide"; the PC encoder can be switched in the app (Auto / Intel Quick Sync / NVIDIA NVENC).
Quick Sync uses less power; NVENC has more headroom for 1440p/120.

## 2. iPhone app — build for free on GitHub (no Mac)
1. Create a free GitHub account, create a **public** repository (public repos get free macOS build minutes),
   and upload this whole folder (GitHub Desktop for Windows is easiest).
2. Open the repo → **Actions** → **iOS** → **Run workflow**. In ~15 minutes it compiles the app and runs the
   unit tests on an iPhone 16 Pro simulator.
3. Open the finished run → **Artifacts** → download **Orion-unsigned-ipa** and unzip it on the laptop.

## 3. Install on the iPhone with Sideloadly (free Apple ID)
1. Install **iTunes (Apple's website version, not Microsoft Store)** and **Sideloadly** (https://sideloadly.io) on Windows.
2. Connect the iPhone by USB, tap *Trust*. Drag `Orion-unsigned.ipa` into Sideloadly, enter your Apple ID, **Start**.
3. On the iPhone: *Settings › General › VPN & Device Management* → trust your Apple ID.
   *Settings › Privacy & Security › Developer Mode* → **On** (iPhone restarts).
4. Free Apple IDs sign apps for **7 days**: re-run Sideloadly weekly (enable its "auto refresh" with the
   Sideloadly daemon to do it over Wi-Fi). A paid Apple Developer account ($99/yr) signs for 1 year.

## 4. Pair (once)
Open Orion on the iPhone → **Pair PC** → scan the QR (allow camera + Local Network when asked) → check that the
**6-digit code** on the phone matches the PC → click **Yes** on the PC. The phone pairs with the agent and
Sunshine in one go and opens the desktop. Next launches connect automatically.
No camera? Tap *Enter code manually* and type the 8-character code and an address from the PC window.

## 5. Away from home (Internet) — Tailscale
1. Install Tailscale on the PC (installer offers it) and the iPhone (App Store), sign in with the **same account**.
2. That's it: the agent reports its Tailscale address and the app tries it automatically
   (*Settings › Route*: **LAN first** (default) / **Internet first** / **Fastest**). You can also type the
   Tailscale name (e.g. `victus`) in *Settings › Connection*.
Traffic is end-to-end encrypted (WireGuard) and usually peer-to-peer; no ports are opened on your router.

## 6. Direct hotspot, no internet (lowest lag)
The laptop's own Wi-Fi hotspot gives the iPhone a one-hop link — no router, no internet needed.
1. Open Orion on the PC › **Start hotspot**. If the laptop has no internet, the button says
   **Set up offline hotspot**: click it once and approve the admin prompt. Orion adds Microsoft's built-in
   *KM-TEST Loopback Adapter* (a virtual network card that is always "connected") and shares that, because
   Windows refuses to start Mobile Hotspot without some connection to share. Keep the laptop's Wi-Fi switched on.
2. On the iPhone, scan the QR code in the Orion window with the Camera (or join the network in Settings › Wi-Fi).
3. Open the app — it finds the PC at `192.168.137.1`.

While Orion runs it also: keeps Wi-Fi power saving off (restored on exit), turns on Wi-Fi *media streaming mode*,
pauses Wi-Fi background scans while the iPhone is connected (they cause a lag spike every ~minute), and writes
Sunshine's low-latency NVENC settings (P1, no 2-pass, 1-frame VBV, GPU clocks up). If Windows labels your network
**Public**, the Orion window shows an orange warning — click it to switch the network to Private.

## Using it
* **Landscape (default):** the whole 16:9 desktop, no header. Swipe up on the small bottom handle for controls.
  Tap = click · hold = right click · hold then drag = drag · two fingers = scroll · pinch = zoom.
* **Mousepad / Keyboard:** portrait, live desktop on top. Ctrl/Alt/Shift/Win: tap = next key only, tap twice = lock.
* **Display & projector:** PC only / Duplicate / Extend / Second screen only. If the stream doesn't come back in
  15 s, Windows reverts automatically.
* **Audio:** iPhone / Laptop / Both. iPhone-only keeps the laptop silent (Sunshine virtual speaker).
* **Files:** originals both ways, SHA-256 verified, resumable. Received files are in the Files app › Orion › Received.
* **Stats overlay:** control drawer › **Stats** (or Settings › Stream). Shows ≈ latency (PC encode + half the
  ping + iPhone receive/decode), ping, FPS, bitrate, packet loss, and the link (e.g. *PC hotspot 5 GHz*).
* **Stream settings:** Settings › Stream › Frame rate (60 / 120) and Codec (HEVC / H.264) apply immediately.
  **Adaptive quality** (on by default) lowers bitrate → frame rate → resolution when Wi-Fi gets busy and goes
  back up after ~20 s of clean link; each change restarts the picture for about a second.

## Troubleshooting
| Symptom | Fix |
|---|---|
| "Local Network access is off" | iPhone Settings › Privacy & Security › Local Network › Orion **on** |
| "Device offline" at home | PC awake? Same Wi-Fi (not guest network)? Tray icon present? Router "AP/client isolation" off |
| Connects, but "no video arrived" | Windows firewall must allow Sunshine (UDP 47998-48000, TCP 47984/47989/48010) — re-run install.ps1 |
| "Not authorized" | Pair again (the PC was reset or the device revoked) |
| Laptop screen stays dark | Press **Ctrl+Alt+Shift+F12** on the laptop, or tray › Restore laptop display (also automatic after 20 s without the phone) |
| App stops opening after a week | Re-sign with Sideloadly (free Apple ID limit) |
| Hotspot "No connection to share" | Orion window › **Set up offline hotspot** (one-time, admin). Laptop Wi-Fi must be on |
| Orange "network is Public" line | Click it (or tray › *make it Private*). Public networks block the iPhone by design |
| Logs | PC: tray › Open log folder (`%LOCALAPPDATA%\Orion\agent.log`). iPhone: Console.app filter `app.orion.remote` |

## Revoke / uninstall
* iPhone: *Settings › Forget PC* (revokes on the PC too). PC tray: *Trusted devices › Revoke*.
* Uninstall: run `C:\Program Files\Orion\uninstall.ps1` (asks before deleting keys or Sunshine).
