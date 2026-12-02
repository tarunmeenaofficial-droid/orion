// Windows Mobile Hotspot control (laptop -> iPhone direct Wi-Fi link, no router, works offline).
#pragma once
#include <string>

namespace orion::win {

struct HotspotState {
    std::string state;   // "On" | "Off" | "InTransition" | "Unknown" | "noconnection" | "error"
    std::string ssid, pass, band, error, note, result;
    std::string source;         // shared connection: "internet" | "loopback" | "local"
    bool needLoopback = false;  // Windows refused for lack of a connection: offer the loopback setup
    int clients = 0;
    bool on() const { return state == "On"; }
};

// Each call runs a short PowerShell/WinRT script (1-5 s): call from a worker thread, never the UI thread.
HotspotState hotspotQuery();
HotspotState hotspotSet(bool on);  // on: prefers 5 GHz, keeps the hotspot on while idle

bool hotspotAutoStart();           // persisted preference: start the hotspot whenever Orion starts
void setHotspotAutoStart(bool on);

// Runs a PowerShell script hidden and returns its output (empty on failure or timeout).
std::string runPowerShellScript(const std::string& script, unsigned long timeoutMs);

}  // namespace orion::win
