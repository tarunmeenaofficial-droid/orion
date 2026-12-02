#pragma once
#include <memory>

#include "../core/platform.hpp"
#include "display_win.hpp"
#include "sunshine_win.hpp"

namespace orion::win {

class WinPlatform : public Platform {
public:
    // consent: shows the Allow/Deny prompt on the UI thread and blocks the caller until answered.
    using ConsentUi = std::function<bool(const PairingPrompt&)>;
    using PairingDone = std::function<void(bool, const std::string&)>;
    WinPlatform(ConsentUi consent, PairingDone done);
    ~WinPlatform() override;

    std::string hostName() override;
    bool saveSecret(const std::string& name, const std::string& data) override;
    std::optional<std::string> loadSecret(const std::string& name) override;
    std::optional<std::filesystem::path> folder(const std::string& key) override;
    void setFileTimes(const std::filesystem::path& file, int64_t createdMs, int64_t modifiedMs) override;
    bool reveal(const std::filesystem::path& target, bool select) override;
    std::vector<std::string> localAddresses() override;
    bool confirmPairing(const PairingPrompt& p) override { return consent_(p); }
    void pairingFinished(bool ok, const std::string& n) override {
        if (done_) done_(ok, n);
    }
    json power(const std::string& action) override;
    json displayGet() override { return display_->state(); }
    json displaySet(const json& req) override;
    json displayConfirm() override { return display_->confirm(); }
    json privacyGet() override { return display_->privacyState(); }
    json privacySet(bool active, const std::string& method) override { return display_->privacySet(active, method); }
    void privacyRestore() override { display_->privacyRestore(); }
    json audioGet() override;
    json audioSet(const json& req) override;
    std::string clipboardGet() override;
    void clipboardSet(const std::string& text) override;
    json sunshineInfo() override { return sunshine_->info(); }
    json sunshineConfigure(const json& req) override;
    void sunshineApprovePairing(const std::string& deviceName, const std::string& pin) override {
        sunshine_->approvePairingAsync(deviceName, pin);
    }
    void sunshineUnpair(const std::string& deviceName) override { sunshine_->unpair(deviceName); }
    json startupInfo() override;
    void wakeDisplay() override;
    json netStatus() override;
    // main_win supplies the current phone-hotspot state (owned by the UI thread).
    void setHotspotInfo(std::function<json()> f) { hotspotInfo_ = std::move(f); }
    SunshineClient& sunshine() { return *sunshine_; }

    DisplayManager& display() { return *display_; }

private:
    ConsentUi consent_;
    PairingDone done_;
    std::unique_ptr<DisplayManager> display_;
    std::unique_ptr<SunshineClient> sunshine_;
    std::function<json()> hotspotInfo_;
};

// DPAPI (CurrentUser) helpers, also used by --set-sunshine-creds.
bool dpapiSave(const std::filesystem::path& file, const std::string& plain);
std::optional<std::string> dpapiLoad(const std::filesystem::path& file);

}  // namespace orion::win
