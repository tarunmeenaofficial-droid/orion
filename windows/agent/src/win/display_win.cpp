#include "display_win.hpp"

#include <algorithm>
#include <fstream>
#include <map>
#include <set>

#include "../core/util.hpp"

namespace orion::win {

namespace {

constexpr uint64_t kRollbackMs = 15000;

struct Target {
    std::string id, name;
    bool internal = false, virt = false, active = false, primary = false;
    std::wstring gdiName;  // \\.\DISPLAYn when active
    int x = 0, y = 0, w = 0, h = 0, hz = 0;
};

bool isInternalTech(DISPLAYCONFIG_VIDEO_OUTPUT_TECHNOLOGY t) {
    return t == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INTERNAL || t == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EMBEDDED ||
           t == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_UDI_EMBEDDED || t == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_LVDS;
}

bool queryConfig(UINT32 flags, std::vector<DISPLAYCONFIG_PATH_INFO>& paths, std::vector<DISPLAYCONFIG_MODE_INFO>& modes,
                 DISPLAYCONFIG_TOPOLOGY_ID* topo = nullptr) {
    for (int attempt = 0; attempt < 5; attempt++) {
        UINT32 np = 0, nm = 0;
        if (GetDisplayConfigBufferSizes(flags, &np, &nm) != ERROR_SUCCESS) return false;
        paths.resize(np);
        modes.resize(nm);
        LONG rc = QueryDisplayConfig(flags, &np, paths.data(), &nm, modes.data(), topo);
        if (rc == ERROR_INSUFFICIENT_BUFFER) continue;  // topology changed between calls
        if (rc != ERROR_SUCCESS) return false;
        paths.resize(np);
        modes.resize(nm);
        return true;
    }
    return false;
}

std::string targetId(const LUID& l, UINT32 id) {
    return std::to_string((long)l.HighPart) + "-" + std::to_string((unsigned long)l.LowPart) + "-" + std::to_string(id);
}

std::vector<Target> enumerateTargets() {
    std::vector<DISPLAYCONFIG_PATH_INFO> paths;
    std::vector<DISPLAYCONFIG_MODE_INFO> modes;
    std::map<std::string, Target> out;
    if (!queryConfig(QDC_ALL_PATHS, paths, modes)) return {};
    for (auto& p : paths) {
        if (!p.targetInfo.targetAvailable) continue;
        std::string id = targetId(p.targetInfo.adapterId, p.targetInfo.id);
        bool active = (p.flags & DISPLAYCONFIG_PATH_ACTIVE) != 0;
        auto it = out.find(id);
        if (it != out.end() && (it->second.active || !active)) continue;
        Target t;
        t.id = id;
        t.active = active;
        DISPLAYCONFIG_TARGET_DEVICE_NAME tn{};
        tn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
        tn.header.size = sizeof tn;
        tn.header.adapterId = p.targetInfo.adapterId;
        tn.header.id = p.targetInfo.id;
        if (DisplayConfigGetDeviceInfo(&tn.header) == ERROR_SUCCESS) {
            t.name = narrow(tn.monitorFriendlyDeviceName);
            t.internal = isInternalTech(tn.outputTechnology);
            t.virt = tn.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED ||
                     tn.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL;
        }
        std::string lower = t.name;
        std::transform(lower.begin(), lower.end(), lower.begin(), ::tolower);
        if (lower.find("virtual") != std::string::npos || lower.find("vdd") != std::string::npos ||
            lower.find("iddsample") != std::string::npos)
            t.virt = true;
        if (t.name.empty()) t.name = t.internal ? "Laptop display" : (t.virt ? "Virtual display" : "External display");
        if (active) {
            DISPLAYCONFIG_SOURCE_DEVICE_NAME sn{};
            sn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            sn.header.size = sizeof sn;
            sn.header.adapterId = p.sourceInfo.adapterId;
            sn.header.id = p.sourceInfo.id;
            if (DisplayConfigGetDeviceInfo(&sn.header) == ERROR_SUCCESS) {
                t.gdiName = sn.viewGdiDeviceName;
                DEVMODEW dm{};
                dm.dmSize = sizeof dm;
                if (EnumDisplaySettingsExW(t.gdiName.c_str(), ENUM_CURRENT_SETTINGS, &dm, 0)) {
                    t.x = dm.dmPosition.x;
                    t.y = dm.dmPosition.y;
                    t.w = (int)dm.dmPelsWidth;
                    t.h = (int)dm.dmPelsHeight;
                    t.hz = (int)dm.dmDisplayFrequency;
                    t.primary = t.x == 0 && t.y == 0;
                }
            }
        }
        out[id] = t;
    }
    std::vector<Target> v;
    for (auto& [k, t] : out) v.push_back(t);
    return v;
}

json modesOf(const std::wstring& gdi) {
    std::set<std::tuple<int, int, int>> seen;
    DEVMODEW dm{};
    dm.dmSize = sizeof dm;
    for (DWORD i = 0; EnumDisplaySettingsExW(gdi.c_str(), i, &dm, 0); i++) {
        if (dm.dmBitsPerPel != 32 || dm.dmPelsWidth < 800 || dm.dmPelsHeight < 600) continue;
        seen.insert({(int)dm.dmPelsWidth, (int)dm.dmPelsHeight, (int)dm.dmDisplayFrequency});
    }
    json arr = json::array();
    for (auto it = seen.rbegin(); it != seen.rend(); ++it)
        arr.push_back({{"w", std::get<0>(*it)}, {"h", std::get<1>(*it)}, {"hz", std::get<2>(*it)}});
    return arr;
}

const char* topoName(DISPLAYCONFIG_TOPOLOGY_ID t) {
    switch (t) {
        case DISPLAYCONFIG_TOPOLOGY_INTERNAL: return "internal";
        case DISPLAYCONFIG_TOPOLOGY_CLONE: return "clone";
        case DISPLAYCONFIG_TOPOLOGY_EXTEND: return "extend";
        case DISPLAYCONFIG_TOPOLOGY_EXTERNAL: return "external";
        default: return "unknown";
    }
}

UINT32 topoFlag(const std::string& m) {
    if (m == "internal") return SDC_TOPOLOGY_INTERNAL;
    if (m == "clone") return SDC_TOPOLOGY_CLONE;
    if (m == "extend") return SDC_TOPOLOGY_EXTEND;
    if (m == "external") return SDC_TOPOLOGY_EXTERNAL;
    return 0;
}

// Process-wide "keep the PC awake" request (survives worker threads exiting).
HANDLE g_awake = nullptr;
void keepAwake(bool on) {
    if (on) {
        if (!g_awake) {
            REASON_CONTEXT rc{};
            rc.Version = POWER_REQUEST_CONTEXT_VERSION;
            rc.Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING;
            rc.Reason.SimpleReasonString = (LPWSTR)L"Orion privacy mode: remote session active";
            g_awake = PowerCreateRequest(&rc);
        }
        if (g_awake) PowerSetRequest(g_awake, PowerRequestSystemRequired);
    } else if (g_awake) {
        PowerClearRequest(g_awake, PowerRequestSystemRequired);
    }
}

}  // namespace

DisplayManager::DisplayManager(Notify n) : notify_(std::move(n)) {
    rollbackThread_ = std::thread([this] {
        for (;;) {
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
            std::lock_guard<std::recursive_mutex> lk(mu_);
            if (stop_) return;
            if (rollbackAt_ && monotonicMs() >= rollbackAt_) {
                OLOGW("display change not confirmed in time; rolling back");
                rollbackNow();
            }
        }
    });
}

DisplayManager::~DisplayManager() {
    {
        std::lock_guard<std::recursive_mutex> lk(mu_);
        stop_ = true;
    }
    if (rollbackThread_.joinable()) rollbackThread_.join();
}

DisplayManager::SavedConfig DisplayManager::capture() {
    SavedConfig c;
    c.valid = queryConfig(QDC_ONLY_ACTIVE_PATHS, c.paths, c.modes);
    return c;
}

bool DisplayManager::apply(const SavedConfig& c) {
    if (!c.valid || c.paths.empty()) return false;
    auto paths = c.paths;
    auto modes = c.modes;
    LONG rc = SetDisplayConfig((UINT32)paths.size(), paths.data(), (UINT32)modes.size(), modes.data(),
                               SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
    if (rc != ERROR_SUCCESS) OLOGW("SetDisplayConfig(restore) failed: %s", lastErrorText(rc).c_str());
    return rc == ERROR_SUCCESS;
}

std::string DisplayManager::currentTopology() {
    std::vector<DISPLAYCONFIG_PATH_INFO> p;
    std::vector<DISPLAYCONFIG_MODE_INFO> m;
    DISPLAYCONFIG_TOPOLOGY_ID topo{};
    if (!queryConfig(QDC_DATABASE_CURRENT, p, m, &topo)) return "unknown";
    return topoName(topo);
}

bool DisplayManager::hasVirtualDisplay(std::string* name) {
    for (auto& t : enumerateTargets())
        if (t.virt) {
            if (name) *name = t.name;
            return true;
        }
    return false;
}

json DisplayManager::state() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    json displays = json::array();
    int externals = 0;
    for (auto& t : enumerateTargets()) {
        if (!t.internal && !t.virt) externals++;
        json d{{"id", t.id}, {"name", t.name}, {"internal", t.internal}, {"virtual", t.virt}, {"active", t.active},
               {"primary", t.primary}};
        if (t.active) {
            d.update({{"x", t.x}, {"y", t.y}, {"width", t.w}, {"height", t.h}, {"refreshHz", t.hz}, {"modes", modesOf(t.gdiName)}});
        }
        displays.push_back(d);
    }
    return json{{"t", "display.state"}, {"mode", privacyActive_ ? "privacy" : currentTopology()}, {"displays", displays},
                {"externalCount", externals}, {"pendingConfirm", rollbackAt_ != 0},
                {"rollbackInMs", rollbackAt_ ? (int64_t)(rollbackAt_ - std::min(rollbackAt_, monotonicMs())) : 0}};
}

void DisplayManager::armRollback() { rollbackAt_ = monotonicMs() + kRollbackMs; }

json DisplayManager::setTopology(const std::string& mode) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    UINT32 flag = topoFlag(mode);
    if (!flag) throw ApiError("invalid", "mode must be internal, clone, extend or external");
    if (privacyActive_) throw ApiError("busy", "turn off privacy mode first");
    int externals = 0;
    for (auto& t : enumerateTargets())
        if (!t.internal) externals++;
    if (mode != "internal" && externals == 0) throw ApiError("unsupported", "no second screen or projector is connected");
    if (!rollbackAt_) beforeChange_ = capture();
    LONG rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | flag);
    if (rc != ERROR_SUCCESS) throw ApiError("unsupported", "Windows rejected this mode: " + lastErrorText(rc));
    armRollback();
    OLOGI("display topology -> %s (awaiting confirmation)", mode.c_str());
    json s = state();
    s["pending"] = true;
    return s;
}

json DisplayManager::setMode(const std::string& displayId, int w, int h, int hz) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (w < 640 || h < 480 || hz < 23 || hz > 500) throw ApiError("invalid", "unsupported mode values");
    for (auto& t : enumerateTargets()) {
        if (t.id != displayId) continue;
        if (!t.active) throw ApiError("invalid", "display is not active");
        DEVMODEW dm{};
        dm.dmSize = sizeof dm;
        if (!EnumDisplaySettingsExW(t.gdiName.c_str(), ENUM_CURRENT_SETTINGS, &dm, 0)) throw ApiError("io", "cannot read mode");
        dm.dmPelsWidth = w;
        dm.dmPelsHeight = h;
        dm.dmDisplayFrequency = hz;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        if (ChangeDisplaySettingsExW(t.gdiName.c_str(), &dm, nullptr, CDS_TEST, nullptr) != DISP_CHANGE_SUCCESSFUL)
            throw ApiError("unsupported", "the display does not support this mode");
        LONG rc = ChangeDisplaySettingsExW(t.gdiName.c_str(), &dm, nullptr, 0, nullptr);  // dynamic, not persisted yet
        if (rc != DISP_CHANGE_SUCCESSFUL) throw ApiError("io", "mode change failed (" + std::to_string(rc) + ")");
        pendingModeDevice_ = t.gdiName;
        armRollback();
        json s = state();
        s["pending"] = true;
        return s;
    }
    throw ApiError("not_found", "display not found");
}

json DisplayManager::confirm() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!pendingModeDevice_.empty()) {  // persist the confirmed mode
        DEVMODEW dm{};
        dm.dmSize = sizeof dm;
        if (EnumDisplaySettingsExW(pendingModeDevice_.c_str(), ENUM_CURRENT_SETTINGS, &dm, 0)) {
            dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
            ChangeDisplaySettingsExW(pendingModeDevice_.c_str(), &dm, nullptr, CDS_UPDATEREGISTRY, nullptr);
        }
    }
    pendingModeDevice_.clear();
    rollbackAt_ = 0;
    beforeChange_ = SavedConfig{};
    return state();
}

void DisplayManager::rollbackNow() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!pendingModeDevice_.empty()) {
        ChangeDisplaySettingsExW(pendingModeDevice_.c_str(), nullptr, nullptr, 0, nullptr);  // back to registry mode
        pendingModeDevice_.clear();
    } else if (beforeChange_.valid && !apply(beforeChange_)) {
        SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL);  // safe fallback: laptop panel on
    }
    rollbackAt_ = 0;
    beforeChange_ = SavedConfig{};
    if (notify_) notify_(json{{"t", "event.display"}, {"rolledBack", true}});
}

// ---- persistence of the pre-privacy configuration (crash safety) -----------------------
bool DisplayManager::persist(const SavedConfig& c, const wchar_t* name) {
    std::ofstream f(dataDir() / name, std::ios::binary | std::ios::trunc);
    uint32_t np = (uint32_t)c.paths.size(), nm = (uint32_t)c.modes.size();
    std::string topo = currentTopology();
    uint32_t tl = (uint32_t)topo.size();
    f.write((const char*)&np, 4).write((const char*)&nm, 4).write((const char*)&tl, 4).write(topo.data(), tl);
    f.write((const char*)c.paths.data(), np * sizeof(DISPLAYCONFIG_PATH_INFO));
    f.write((const char*)c.modes.data(), nm * sizeof(DISPLAYCONFIG_MODE_INFO));
    return (bool)f;
}

DisplayManager::SavedConfig DisplayManager::loadPersisted(const wchar_t* name) {
    SavedConfig c;
    std::ifstream f(dataDir() / name, std::ios::binary);
    uint32_t np = 0, nm = 0, tl = 0;
    if (!f.read((char*)&np, 4) || !f.read((char*)&nm, 4) || !f.read((char*)&tl, 4) || np > 64 || nm > 128 || tl > 32) return c;
    std::string topo(tl, '\0');
    f.read(topo.data(), tl);
    c.paths.resize(np);
    c.modes.resize(nm);
    f.read((char*)c.paths.data(), np * sizeof(DISPLAYCONFIG_PATH_INFO));
    f.read((char*)c.modes.data(), nm * sizeof(DISPLAYCONFIG_MODE_INFO));
    c.valid = (bool)f;
    if (!c.valid) c.paths.clear();
    return c;
}

json DisplayManager::privacyState() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    std::string vname;
    bool supported = hasVirtualDisplay(&vname);
    json j{{"t", "privacy.state"}, {"supported", supported || privacyActive_}, {"active", privacyActive_}};
    if (!supported && !privacyActive_)
        j["reason"] = "Needs the Orion virtual display (install option) so Windows keeps a screen to stream while the laptop panel is off.";
    else
        j["virtualDisplay"] = vname;
    return j;
}

json DisplayManager::privacySet(bool active) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!active) {
        privacyRestore();
        return privacyState();
    }
    if (privacyActive_) return privacyState();
    if (rollbackAt_) confirm();
    if (!hasVirtualDisplay()) throw ApiError("unsupported", "virtual display not installed");
    beforePrivacy_ = capture();
    if (!beforePrivacy_.valid || !persist(beforePrivacy_, L"privacy-restore.bin"))
        throw ApiError("io", "cannot save current display layout; privacy not enabled");

    auto targets = enumerateTargets();
    int realExternals = 0;
    for (auto& t : targets)
        if (!t.internal && !t.virt) realExternals++;
    LONG rc;
    if (realExternals == 0) {
        rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTERNAL);  // virtual display only
    } else {
        // Projector connected: keep it exactly as it is, only drop the internal panel's path.
        SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTEND);  // make sure the virtual display is active
        SavedConfig now = capture();
        std::vector<DISPLAYCONFIG_PATH_INFO> keep;
        for (auto& p : now.paths) {
            DISPLAYCONFIG_TARGET_DEVICE_NAME tn{};
            tn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
            tn.header.size = sizeof tn;
            tn.header.adapterId = p.targetInfo.adapterId;
            tn.header.id = p.targetInfo.id;
            bool internal = DisplayConfigGetDeviceInfo(&tn.header) == ERROR_SUCCESS && isInternalTech(tn.outputTechnology);
            if (!internal) keep.push_back(p);
        }
        rc = keep.empty() ? ERROR_INVALID_PARAMETER
                          : SetDisplayConfig((UINT32)keep.size(), keep.data(), (UINT32)now.modes.size(), now.modes.data(),
                                             SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
    }
    // Verify the panel is really off; never report "active" on a black overlay or a failed call.
    bool internalStillOn = false;
    for (auto& t : enumerateTargets())
        if (t.internal && t.active) internalStillOn = true;
    if (rc != ERROR_SUCCESS || internalStillOn) {
        apply(beforePrivacy_);
        std::error_code ec;
        std::filesystem::remove(dataDir() / L"privacy-restore.bin", ec);
        throw ApiError("unsupported", "Windows did not turn the laptop panel off: " + lastErrorText(rc));
    }
    privacyActive_ = true;
    keepAwake(true);
    OLOGI("privacy mode ON (laptop panel off, PC kept awake)");
    if (notify_) notify_(json{{"t", "event.privacy"}, {"active", true}});
    return privacyState();
}

void DisplayManager::privacyRestore() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!privacyActive_) return;
    if (!apply(beforePrivacy_)) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTEND);
    bool internalOn = false;
    for (auto& t : enumerateTargets())
        if (t.internal && t.active) internalOn = true;
    if (!internalOn) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL);  // last resort
    privacyActive_ = false;
    keepAwake(false);
    std::error_code ec;
    std::filesystem::remove(dataDir() / L"privacy-restore.bin", ec);
    OLOGI("privacy mode OFF (laptop panel restored)");
    if (notify_) notify_(json{{"t", "event.privacy"}, {"active", false}});
}

void DisplayManager::restoreAfterCrashIfNeeded() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    std::error_code ec;
    if (!std::filesystem::exists(dataDir() / L"privacy-restore.bin", ec)) return;
    OLOGW("previous session ended with privacy mode on; restoring laptop display");
    SavedConfig c = loadPersisted(L"privacy-restore.bin");
    bool internalOn = false;
    if (!apply(c)) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTEND);
    for (auto& t : enumerateTargets())
        if (t.internal && t.active) internalOn = true;
    if (!internalOn) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL);
    std::filesystem::remove(dataDir() / L"privacy-restore.bin", ec);
}

void DisplayManager::onDisplayChange() {
    if (notify_) notify_(state());
}

}  // namespace orion::win
