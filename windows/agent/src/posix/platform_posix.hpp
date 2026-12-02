// Development/test platform for Linux/macOS. Not shipped: it has no display, power or audio
// control and reports those features as unsupported. Used by the protocol integration tests.
#pragma once
#include <atomic>

#include "../core/platform.hpp"

namespace orion {

class PosixPlatform : public Platform {
public:
    explicit PosixPlatform(std::filesystem::path home, bool autoApprovePairing = false);
    std::string hostName() override;
    bool saveSecret(const std::string& name, const std::string& data) override;
    std::optional<std::string> loadSecret(const std::string& name) override;
    std::optional<std::filesystem::path> folder(const std::string& key) override;
    void setFileTimes(const std::filesystem::path& file, int64_t createdMs, int64_t modifiedMs) override;
    std::vector<std::string> localAddresses() override;
    bool confirmPairing(const PairingPrompt& p) override;
    json power(const std::string& action) override;
    json displayGet() override;
    json displaySet(const json&) override;
    json displayConfirm() override;
    json privacyGet() override;
    json privacySet(bool, const std::string&) override;
    void privacyRestore() override {}
    json audioGet() override;
    json audioSet(const json&) override;
    json sunshineInfo() override;
    void sunshineApprovePairing(const std::string& deviceName, const std::string& pin) override;
    void sunshineUnpair(const std::string&) override {}
    json startupInfo() override;

    // Test hooks.
    std::atomic<bool> approve{true};
    std::atomic<int> powerCalls{0};
    json netStatus() override {
        return json{{"wifi", {{"connected", true}, {"band", "5 GHz"}, {"channel", 149}}}, {"hotspot", {{"on", false}}},
                    {"networks", json::array()}, {"publicNetwork", false}};
    }
    std::string lastPinDevice;
    std::string lastSas;

private:
    std::filesystem::path home_;
    bool autoApprove_;
};

}  // namespace orion
