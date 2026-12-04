// Orion Agent core: trust store, pairing window, authenticated command dispatch.
#pragma once
#include <condition_variable>
#include <deque>
#include <map>
#include <set>

#include "crypto.hpp"
#include "platform.hpp"
#include "tls.hpp"
#include "transfer.hpp"
#include "usbmux.hpp"

namespace orion {

struct TrustedDevice {
    std::string fingerprint;  // SHA-256 hex of client cert DER
    std::string id, name;
    std::set<std::string> perms;  // input, files, power, display
    int64_t addedMs = 0, lastSeenMs = 0;
};

struct PairingInfo {
    std::string qrUrl, manualCode, sas;
    std::vector<std::string> addresses;
    uint64_t expiresAtMs = 0;
};

class Agent {
public:
    explicit Agent(Platform& p);
    ~Agent();
    bool start(uint16_t port = 47900, const std::string& bindIp = "0.0.0.0");
    void stop();
    uint16_t port() const { return server_.port(); }

    const std::string& hostId() const { return hostId_; }
    const std::string& fingerprint() const { return identity_.fingerprintHex; }

    PairingInfo openPairingWindow(int ttlSeconds = 120);
    void closePairingWindow();
    bool pairingWindowOpen();

    std::vector<TrustedDevice> trustedDevices();
    bool revoke(const std::string& fingerprint);
    size_t liveSessions();
    // USB cable state for the PC window: {attached, ready, speedMbps, service}.
    json usbStatus() const;

private:
    struct DeviceState {
        std::deque<std::pair<std::string, json>> replay;  // (sid:id) -> response, last 256
    };
    struct Session {
        std::shared_ptr<TlsConnection> conn;
        std::string fp;
        std::string sid;  // per-connection epoch: commands from an older connection are stale
        bool control = false;
    };

    void handleConnection(std::shared_ptr<TlsConnection> conn);
    void handlePairing(TlsConnection& c, const Message* first = nullptr);
    void runSession(std::shared_ptr<TlsConnection> conn, TrustedDevice dev);
    json dispatch(TlsConnection& c, Session& s, const TrustedDevice& dev, const Message& m, UploadReceiver& up);
    void broadcast(const json& ev);
    bool loadState();
    bool saveTrust();
    std::optional<TrustedDevice> findTrusted(const std::string& fp);
    void onControlSessionEnded(const std::string& fp);

    Platform& p_;
    TlsServer server_;
    SegmentedUploads segs_;  // shared by all connections (one file may arrive over cable and Wi-Fi at once)
    std::unique_ptr<UsbLink> usb_;  // cable tunnels to the iPhone (Apple Mobile Device Service)
    crypto::Identity identity_;
    std::string hostId_;

    std::mutex mu_;  // guards everything below
    std::map<std::string, TrustedDevice> trust_;
    std::map<std::string, DeviceState> devices_;
    std::vector<std::shared_ptr<Session>> sessions_;
    struct Window {
        bool open = false;
        std::string nonce, manualCode;
        uint64_t expiresAt = 0;
        int failures = 0;
        bool busy = false;
    } window_;
    std::string privacyOwner_;
    uint64_t privacyGraceDeadline_ = 0;
    std::condition_variable graceCv_;
    std::thread graceThread_;
    bool stopping_ = false;
};

}  // namespace orion
