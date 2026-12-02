// Low-latency network tuning for streaming, plus the facts the iPhone's stats overlay and the
// Orion window show (Wi-Fi band, network category, offline-hotspot readiness).
#pragma once
#include <mutex>
#include <string>
#include <vector>

#include "../core/frame.hpp"

namespace orion::win {

// While alive: Wi-Fi "media streaming mode" (driver keeps the radio awake and stops power-save
// polling), background scans off, and the power plan's "Wireless Adapter: Power Saving Mode" set to
// Maximum Performance. Everything is put back by restore() / the destructor. The original power
// values are written to disk first, so a crash or power cut is undone on the next start.
class WifiTuning {
public:
    WifiTuning() = default;
    ~WifiTuning() { restore(); }
    json apply();  // {mediaStreaming, powerSaving, errors:[...]}; media streaming mode for the agent's lifetime
    void restore();
    void setStreaming(bool active);  // while an iPhone is connected: power saving off, background scans paused
    json state() const;

private:
    mutable std::mutex mu_;
    void* wlan_ = nullptr;  // HANDLE kept open: media streaming mode reverts when it closes
    std::vector<std::string> scanOffIfaces_;  // interface GUIDs where we turned background scan off
    bool powerChanged_ = false;
    bool streaming_ = false;
    void powerSavingOff(json& errors);
    void powerSavingRestore();
    json last_ = json::object();
};

struct WifiLink {
    bool connected = false;
    std::string ssid, band;  // band: "2.4 GHz" | "5 GHz" | "6 GHz" | ""
    int channel = 0, signal = 0, rxMbps = 0, txMbps = 0;
    std::string phy;  // "Wi-Fi 6", ...
};
WifiLink wifiLink();

struct NetCategory {
    std::string name, category;  // "Public" | "Private" | "Domain"
};
// Connected networks that matter for the iPhone (loopback and Tailscale adapters left out).
std::vector<NetCategory> networkCategories();
// Elevated (UAC) PowerShell that switches those Public networks to Private. Returns false if refused.
bool makeNetworksPrivate();

bool loopbackAdapterPresent();
// Installs the "Microsoft KM-TEST Loopback Adapter" (needs admin). 0 = ok, otherwise a Win32 error.
unsigned long installLoopbackAdapter(std::string* message);
// Root-enumerated device + driver from an .inf (devcon-style). Needs admin. 0 = ok.
unsigned long installRootDevice(const std::wstring& inf, const std::wstring& hardwareId, std::string* message);
// Runs this exe elevated with --install-loopback and waits. Returns true if it succeeded.
bool installLoopbackElevated(std::string* message);

}  // namespace orion::win
