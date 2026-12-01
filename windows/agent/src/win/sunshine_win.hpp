// Talks to the local Sunshine web API (https://127.0.0.1:47990) with the admin credentials the
// installer generated. Only loopback is ever contacted.
#pragma once
#include <atomic>
#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "../core/frame.hpp"

namespace orion::win {

class SunshineClient {
public:
    using CredLoader = std::function<bool(std::string& user, std::string& pass)>;
    explicit SunshineClient(CredLoader creds) : creds_(std::move(creds)) {}

    json info();  // {installed, running, version, httpsPort, encoder}
    // Waits (up to 90 s, on a background thread) for the Moonlight pairing request from
    // deviceName and approves it with pin.
    void approvePairingAsync(const std::string& deviceName, const std::string& pin);
    bool unpair(const std::string& deviceName);
    json setEncoder(const std::string& encoder);  // "auto" | "quicksync" | "nvenc"
    // Writes Orion's low-latency NVENC settings into Sunshine's config if they differ.
    // Returns {changed, applied:{...}} and, when changed and `restartIfIdle`, restarts Sunshine
    // so the encoder picks them up (only safe while nobody is streaming).
    json applyLowLatencyProfile(bool restartIfIdle);
    static const std::vector<std::pair<std::string, std::string>>& lowLatencyProfile();

private:
    struct Resp {
        int status = 0;
        std::string body;
    };
    Resp request(const wchar_t* method, const std::wstring& path, const std::string& body = {}, const std::string& csrf = {});
    std::string csrfToken();
    CredLoader creds_;
};

bool sunshineServiceRunning(bool* installed = nullptr);

}  // namespace orion::win
