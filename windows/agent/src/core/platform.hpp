// Interface between the portable agent core and the OS (Windows implementation in src/win,
// a POSIX development/test implementation in src/posix).
#pragma once
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <vector>

#include "frame.hpp"

#ifndef ORION_VERSION
#define ORION_VERSION "1.0.0"
#endif

namespace orion {

struct PairingPrompt {
    std::string deviceName, sas, address;
};

class Platform {
public:
    virtual ~Platform() = default;

    virtual std::string hostName() = 0;
    // Protected at rest (DPAPI CurrentUser on Windows).
    virtual bool saveSecret(const std::string& name, const std::string& data) = 0;
    virtual std::optional<std::string> loadSecret(const std::string& name) = 0;
    // "downloads" | "documents" | "pictures" | "videos" | "desktop"
    virtual std::optional<std::filesystem::path> folder(const std::string& key) = 0;
    // Reachable IPv4 addresses (LAN + Tailscale), most useful first.
    virtual std::vector<std::string> localAddresses() = 0;

    // Shows the local consent prompt; blocks until the user decides or ~60 s elapse.
    virtual bool confirmPairing(const PairingPrompt& p) = 0;
    virtual void pairingFinished(bool ok, const std::string& deviceName) { (void)ok; (void)deviceName; }

    // Each returns the response header fields or throws ApiError.
    virtual json power(const std::string& action) = 0;
    virtual json displayGet() = 0;
    virtual json displaySet(const json& req) = 0;  // {mode} or {displayId,width,height,refreshHz}
    virtual json displayConfirm() = 0;
    virtual json privacyGet() = 0;
    virtual json privacySet(bool active) = 0;
    virtual void privacyRestore() = 0;  // safety restore (session lost / exit / hotkey)
    virtual json audioGet() = 0;
    virtual json audioSet(const json& req) = 0;
    virtual json sunshineInfo() = 0;  // {running, version, httpsPort, encoder}
    virtual json sunshineConfigure(const json& req) { (void)req; throw ApiError("unsupported", "not available"); }
    // Asynchronously approves the pending Moonlight pairing for deviceName with pin.
    virtual void sunshineApprovePairing(const std::string& deviceName, const std::string& pin) = 0;
    virtual void sunshineUnpair(const std::string& deviceName) = 0;
    virtual json startupInfo() = 0;  // {registered, runningAsTask}
    // Makes the screen produce a fresh frame (turns it on, nudges the cursor 1 px and back) so a
    // new stream gets its first picture even when the desktop is idle.
    virtual void wakeDisplay() {}
    // Link facts for the iPhone's stats overlay: {wifi:{band,...}, hotspot:{on,band}, networks:[...]}.
    virtual json netStatus() { return json::object(); }

    using EventSink = std::function<void(const json&)>;
    void setEventSink(EventSink s) { sink_ = std::move(s); }

protected:
    void emit(const json& ev) {
        if (sink_) sink_(ev);
    }
    EventSink sink_;
};

}  // namespace orion
