// USB cable link to the iPhone through Apple's usbmux service (on Windows: "Apple Mobile Device
// Service", installed with iTunes / Apple Devices, listening on 127.0.0.1:27015). It lets a program
// on the PC open a TCP connection to a port on the iPhone over the cable - the same channel iTunes
// and Xcode use. ORION runs its normal pinned TLS session through it, so the security is unchanged.
#pragma once
#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <condition_variable>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

namespace orion {

class TlsServer;

namespace usbmux {

struct Daemon {
    std::string host = "127.0.0.1";
    std::string port = "27015";
    static Daemon fromEnv();  // ORION_USBMUXD=host:port overrides (tests)
};

struct Device {
    int id = 0;
    std::string serial;          // the iPhone's UDID
    std::string connectionType;  // "USB" or "Network"
    int64_t speedBps = 0;        // negotiated USB speed: 480000000 (USB 2) or 5/10 Gbit (USB 3)
};

// Minimal XML plist helpers (the usbmux protocol uses small flat dictionaries).
std::string plistDict(const std::vector<std::pair<std::string, std::string>>& strings,
                      const std::vector<std::pair<std::string, int64_t>>& ints);
bool plistInt(const std::string& xml, const std::string& key, int64_t& out);
bool plistString(const std::string& xml, const std::string& key, std::string& out);
std::vector<Device> parseDeviceList(const std::string& xml);

bool listDevices(const Daemon& d, std::vector<Device>& out, std::string* err = nullptr);
// Raw TCP connection to `port` on the iPhone. Returns the socket (owned by the caller) or -1;
// `result` gets usbmux's code (0 ok, 2 bad device, 3 refused = the app isn't listening).
int connectToDevice(const Daemon& d, int deviceId, uint16_t port, int* result = nullptr);

}  // namespace usbmux

// Keeps spare cable tunnels to the iPhone app ready while it's plugged in and ORION is open, and
// hands each one to the TLS server; the iPhone uses one per connection (files, control).
class UsbLink {
public:
    UsbLink(TlsServer& server, usbmux::Daemon d = usbmux::Daemon::fromEnv(), uint16_t phonePort = 47901);
    ~UsbLink();
    void start();
    void stop();
    nlohmann::json status() const;  // {attached, ready, serial, speedMbps}

private:
    void loop();
    TlsServer& server_;
    usbmux::Daemon daemon_;
    uint16_t phonePort_;
    std::thread thread_;
    std::atomic<bool> running_{false};
    std::atomic<int> spare_{0};
    std::mutex wakeMu_;
    std::condition_variable wake_;  // a spare tunnel was used: open the next one right away
    bool used_ = false;             // guarded by wakeMu_
    mutable std::mutex mu_;
    usbmux::Device current_;
    bool attached_ = false;
    bool daemonSeen_ = false;
};

}  // namespace orion
