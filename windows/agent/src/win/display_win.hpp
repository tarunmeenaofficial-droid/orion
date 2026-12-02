// Display topology (Win+P equivalents), per-display modes and privacy mode, all through the
// documented QueryDisplayConfig / SetDisplayConfig / ChangeDisplaySettingsEx APIs.
#pragma once
#include <functional>
#include <mutex>
#include <thread>
#include <vector>

#include "../core/frame.hpp"
#include "privacy_overlay_win.hpp"
#include "win_common.hpp"

namespace orion::win {

class DisplayManager {
public:
    using Notify = std::function<void(const json&)>;
    explicit DisplayManager(Notify notify);
    ~DisplayManager();

    json state();
    json setTopology(const std::string& mode);  // "internal" | "clone" | "extend" | "external"
    json setMode(const std::string& displayId, int w, int h, int hz);
    json confirm();
    json setPrimary(const std::string& displayId);  // stream this display (Sunshine streams the primary)
    json restoreOriginal();                         // back to the layout before Orion's first change
    void rollbackNow();

    json privacyState();
    json privacySet(bool active, const std::string& method = "auto");
    void privacyRestore();
    void restoreAfterCrashIfNeeded();  // called at startup
    void onDisplayChange();            // WM_DISPLAYCHANGE

private:
    struct SavedConfig {
        std::vector<DISPLAYCONFIG_PATH_INFO> paths;
        std::vector<DISPLAYCONFIG_MODE_INFO> modes;
        bool valid = false;
    };
    SavedConfig capture();
    bool apply(const SavedConfig& c);
    bool persist(const SavedConfig& c, const wchar_t* name);
    SavedConfig loadPersisted(const wchar_t* name);
    void armRollback();
    std::string currentTopology();
    bool hasVirtualDisplay(std::string* name = nullptr);
    void privacyPanelOff();  // throws ApiError
    void rememberOriginal();
    void dropStrayVirtual();

    Notify notify_;
    std::recursive_mutex mu_;
    SavedConfig beforeChange_;
    SavedConfig original_;
    std::wstring pendingModeDevice_;  // non-empty while a mode change awaits confirmation
    uint64_t rollbackAt_ = 0;
    std::thread rollbackThread_;
    bool stop_ = false;
    bool privacyActive_ = false;
    std::string privacyMethod_ = "off";
    std::string privacyNote_;
    PrivacyOverlay overlay_;
    SavedConfig beforePrivacy_;
};

}  // namespace orion::win
