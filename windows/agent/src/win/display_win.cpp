#include "display_win.hpp"

#include <algorithm>
#include <fstream>
#include <map>
#include <set>

#include "../core/util.hpp"
#include "privacy_overlay_win.hpp"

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

struct PathKind {
    bool internal = false, virt = false;
};

PathKind classify(const DISPLAYCONFIG_PATH_INFO& p) {
    PathKind k;
    DISPLAYCONFIG_TARGET_DEVICE_NAME tn{};
    tn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
    tn.header.size = sizeof tn;
    tn.header.adapterId = p.targetInfo.adapterId;
    tn.header.id = p.targetInfo.id;
    if (DisplayConfigGetDeviceInfo(&tn.header) != ERROR_SUCCESS) return k;
    k.internal = isInternalTech(tn.outputTechnology);
    std::string lower = narrow(tn.monitorFriendlyDeviceName);
    std::transform(lower.begin(), lower.end(), lower.begin(), ::tolower);
    k.virt = tn.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL || lower.find("virtual") != std::string::npos ||
             lower.find("vdd") != std::string::npos || lower.find("iddsample") != std::string::npos ||
             (tn.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED && lower.empty());
    return k;
}

// Builds and applies a layout in which exactly the targets accepted by `want` are active (one
// path each, distinct sources), letting Windows choose positions/modes. Used where the Win+P
// topology presets would pick the wrong screens (they treat the virtual display as a projector).
LONG activateOnly(const std::function<bool(const PathKind&)>& want) {
    std::vector<DISPLAYCONFIG_PATH_INFO> all;
    std::vector<DISPLAYCONFIG_MODE_INFO> modes;
    if (!queryConfig(QDC_ALL_PATHS, all, modes)) return ERROR_GEN_FAILURE;
    std::vector<DISPLAYCONFIG_PATH_INFO> chosen;
    std::set<std::string> targetsDone, sourcesUsed;
    auto pick = [&](bool activeFirst) {
        for (auto& p : all) {
            if (!p.targetInfo.targetAvailable) continue;
            if (activeFirst != ((p.flags & DISPLAYCONFIG_PATH_ACTIVE) != 0)) continue;
            std::string tid = targetId(p.targetInfo.adapterId, p.targetInfo.id);
            std::string sid = targetId(p.sourceInfo.adapterId, p.sourceInfo.id);
            if (targetsDone.count(tid) || sourcesUsed.count(sid) || !want(classify(p))) continue;
            DISPLAYCONFIG_PATH_INFO q = p;
            q.flags |= DISPLAYCONFIG_PATH_ACTIVE;
            q.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            q.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            chosen.push_back(q);
            targetsDone.insert(tid);
            sourcesUsed.insert(sid);
        }
    };
    pick(true);   // keep displays that are already on where they are
    pick(false);  // then switch on the rest that are wanted
    if (chosen.empty()) return ERROR_NOT_FOUND;
    return SetDisplayConfig((UINT32)chosen.size(), chosen.data(), 0, nullptr,
                            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
}

// Gives a display the requested resolution with the highest refresh rate it offers up to maxHz.
void setBestMode(const std::wstring& gdi, int w, int h, int maxHz) {
    DEVMODEW dm{}, best{};
    dm.dmSize = best.dmSize = sizeof dm;
    for (DWORD i = 0; EnumDisplaySettingsExW(gdi.c_str(), i, &dm, 0); i++) {
        if ((int)dm.dmPelsWidth != w || (int)dm.dmPelsHeight != h || dm.dmBitsPerPel != 32 || (int)dm.dmDisplayFrequency > maxHz) continue;
        if (dm.dmDisplayFrequency > best.dmDisplayFrequency) best = dm;
    }
    if (!best.dmDisplayFrequency) return;
    best.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    LONG rc = ChangeDisplaySettingsExW(gdi.c_str(), &best, nullptr, 0, nullptr);
    OLOGI("virtual display -> %dx%d@%lu (%ld)", w, h, best.dmDisplayFrequency, rc);
}

// Brightness changes run on their own thread (WMI via PowerShell takes ~1 s) and always apply the
// latest wish, so a quick on/off/on can never leave the panel dark after privacy is off.
std::atomic<bool> g_wantDark{false};
std::mutex g_brightnessMu;
void applyBrightnessAsync(bool dark) {
    g_wantDark = dark;
    std::thread([] {
        std::lock_guard<std::mutex> lk(g_brightnessMu);
        if (g_wantDark) panelBrightnessDown();
        else panelBrightnessRestore();
    }).detach();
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
                {"canRestore", original_.valid},
                {"externalCount", externals}, {"pendingConfirm", rollbackAt_ != 0},
                {"rollbackInMs", rollbackAt_ ? (int64_t)(rollbackAt_ - std::min(rollbackAt_, monotonicMs())) : 0}};
}

void DisplayManager::armRollback() { rollbackAt_ = monotonicMs() + kRollbackMs; }

void DisplayManager::rememberOriginal() {
    if (!original_.valid) original_ = capture();  // the layout before Orion's first change
}

// "Stream this display": Sunshine streams the primary display, so make this one primary (others
// keep their places relative to it). Needs confirmation like any change.
json DisplayManager::setPrimary(const std::string& displayId) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (privacyActive_) throw ApiError("busy", "turn off privacy mode first");
    auto targets = enumerateTargets();
    const Target* want = nullptr;
    for (auto& t : targets)
        if (t.id == displayId) want = &t;
    if (!want) throw ApiError("not_found", "display not found");
    if (!want->active || want->gdiName.empty()) throw ApiError("invalid", "turn this display on first (Extend or Second screen only)");
    if (want->primary) return state();
    rememberOriginal();
    if (!rollbackAt_) beforeChange_ = capture();
    int dx = want->x, dy = want->y;
    for (auto& t : targets) {
        if (!t.active || t.gdiName.empty()) continue;
        DEVMODEW dm{};
        dm.dmSize = sizeof dm;
        if (!EnumDisplaySettingsExW(t.gdiName.c_str(), ENUM_CURRENT_SETTINGS, &dm, 0)) continue;
        dm.dmPosition.x = t.x - dx;
        dm.dmPosition.y = t.y - dy;
        dm.dmFields = DM_POSITION;
        DWORD flags = CDS_UPDATEREGISTRY | CDS_NORESET | (t.id == displayId ? CDS_SET_PRIMARY : 0);
        LONG rc = ChangeDisplaySettingsExW(t.gdiName.c_str(), &dm, nullptr, flags, nullptr);
        if (rc != DISP_CHANGE_SUCCESSFUL) OLOGW("primary: %s rejected (%ld)", t.name.c_str(), rc);
    }
    ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr);  // apply all at once
    armRollback();
    OLOGI("primary display -> %s (awaiting confirmation)", want->name.c_str());
    json s = state();
    s["pending"] = true;
    return s;
}

json DisplayManager::restoreOriginal() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (privacyActive_) privacyRestore();
    rollbackAt_ = 0;
    pendingModeDevice_.clear();
    beforeChange_ = SavedConfig{};
    if (original_.valid) {
        if (!apply(original_)) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL);
        OLOGI("display layout restored to how it was before Orion changed it");
    }
    original_ = SavedConfig{};
    dropStrayVirtual();
    return state();
}

json DisplayManager::setTopology(const std::string& mode) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    UINT32 flag = topoFlag(mode);
    if (!flag) throw ApiError("invalid", "mode must be internal, clone, extend or external");
    if (privacyActive_) throw ApiError("busy", "turn off privacy mode first");
    int externals = 0;
    for (auto& t : enumerateTargets())
        if (!t.internal && !t.virt) externals++;  // the virtual display (privacy mode) is not a projector
    if (mode != "internal" && externals == 0) throw ApiError("unsupported", "no second screen or projector is connected");
    rememberOriginal();
    if (!rollbackAt_) beforeChange_ = capture();
    LONG rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | flag);
    if (rc != ERROR_SUCCESS) {
        // Preset unknown for this set of screens (first time with this projector): build it.
        if (mode == "internal") rc = activateOnly([](const PathKind& k) { return k.internal; });
        else if (mode == "external") rc = activateOnly([](const PathKind& k) { return !k.internal && !k.virt; });
        else if (mode == "extend") rc = activateOnly([](const PathKind& k) { return !k.virt; });
    }
    if (rc != ERROR_SUCCESS) throw ApiError("unsupported", "Windows rejected this mode: " + lastErrorText(rc));
    dropStrayVirtual();  // Win+P presets may also switch on the invisible virtual display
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
        rememberOriginal();  // before the change: "restore original" goes back to this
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
    bool virt = hasVirtualDisplay(&vname);
    bool black = PrivacyOverlay::supported();
    bool supported = virt || black;
    json j{{"t", "privacy.state"}, {"supported", supported || privacyActive_}, {"active", privacyActive_},
           {"method", privacyActive_ ? privacyMethod_ : (virt ? "off" : "black")},
           {"methods", {{"off", virt}, {"black", black}}}};
    if (!privacyNote_.empty()) j["note"] = privacyNote_;
    if (!supported && !privacyActive_)
        j["reason"] = "The virtual display isn't installed. Run the latest OrionSetup.exe on the PC (it installs it; approve "
                      "Windows' driver prompt). Windows needs it to keep a screen to stream while the laptop panel is off.";
    else
        j["virtualDisplay"] = vname;
    return j;
}

// method: "off" = laptop panel switched off (virtual display carries the desktop);
//         "black" = panel shows a black screen that the stream doesn't see (no display switching);
//         "auto" = "off" when the virtual display is installed, else "black". If "off" fails, "black"
//         is used instead so privacy still works.
json DisplayManager::privacySet(bool active, const std::string& method) {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!active) {
        privacyRestore();
        return privacyState();
    }
    std::string m = method == "off" || method == "black" ? method : (hasVirtualDisplay() ? "off" : "black");
    if (privacyActive_) {
        if (m == privacyMethod_ || method == "auto" || method.empty()) return privacyState();
        privacyRestore();  // switching method: undo the current one first
    }
    privacyNote_.clear();
    if (m == "off") {
        try {
            privacyPanelOff();
            privacyMethod_ = "off";
        } catch (const ApiError& e) {
            if (!PrivacyOverlay::supported()) throw;
            OLOGW("privacy: panel off failed (%s); using the black screen instead", e.what());
            privacyNote_ = std::string("Laptop panel couldn't be switched off (") + e.what() + "), so it shows a black screen instead.";
            m = "black";
        }
    }
    if (m == "black") {
        std::wstring panel;
        for (auto& t : enumerateTargets())
            if (t.internal && t.active && !t.gdiName.empty()) panel = t.gdiName;
        std::string err = overlay_.show(panel);
        if (!err.empty()) throw ApiError("unsupported", "black screen: " + err);
        applyBrightnessAsync(true);
        privacyMethod_ = "black";
        privacyActive_ = true;
        keepAwake(true);
        OLOGI("privacy mode ON (black screen on the laptop panel, hidden from the stream)");
        if (notify_) notify_(json{{"t", "event.privacy"}, {"active", true}, {"method", "black"}});
    }
    return privacyState();
}

void DisplayManager::privacyPanelOff() {
    if (rollbackAt_) confirm();
    if (!hasVirtualDisplay()) throw ApiError("unsupported", "virtual display not installed");
    beforePrivacy_ = capture();
    if (!beforePrivacy_.valid || !persist(beforePrivacy_, L"privacy-restore.bin"))
        throw ApiError("io", "cannot save current display layout; privacy not enabled");

    auto targets = enumerateTargets();
    int realExternals = 0, panelW = 1920, panelH = 1080, panelHz = 60;
    for (auto& t : targets) {
        if (!t.internal && !t.virt) realExternals++;
        if (t.internal && t.active && t.w > 0) {
            panelW = t.w;
            panelH = t.h;
            panelHz = t.hz;
        }
    }
    LONG rc;
    if (realExternals == 0) {
        // Virtual display only. Built explicitly: the "Second screen only" preset can be missing or
        // remember an old layout the first time.
        rc = activateOnly([](const PathKind& k) { return k.virt; });
        if (rc != ERROR_SUCCESS) rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTERNAL);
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
    // Same picture size as the laptop panel (so the stream and window layout don't change), at the
    // panel's refresh rate where the virtual display offers it.
    for (auto& t : enumerateTargets())
        if (t.virt && t.active && !t.gdiName.empty() && (t.w != panelW || t.h != panelH))
            setBestMode(t.gdiName, panelW, panelH, std::max(60, panelHz));
    privacyActive_ = true;
    keepAwake(true);
    OLOGI("privacy mode ON (laptop panel off, PC kept awake)");
    if (notify_) notify_(json{{"t", "event.privacy"}, {"active", true}, {"method", "off"}});
}

void DisplayManager::privacyRestore() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (!privacyActive_) return;
    if (privacyMethod_ == "black") {
        overlay_.hide();
        applyBrightnessAsync(false);
        privacyActive_ = false;
        keepAwake(false);
        OLOGI("privacy mode OFF (black screen removed)");
        if (notify_) notify_(json{{"t", "event.privacy"}, {"active", false}});
        return;
    }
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
    if (std::filesystem::exists(dataDir() / L"privacy-brightness.txt", ec)) applyBrightnessAsync(false);  // crashed while dark
    if (!std::filesystem::exists(dataDir() / L"privacy-restore.bin", ec)) {
        dropStrayVirtual();  // e.g. right after the virtual display driver was installed
        return;
    }
    OLOGW("previous session ended with privacy mode on; restoring laptop display");
    SavedConfig c = loadPersisted(L"privacy-restore.bin");
    bool internalOn = false;
    if (!apply(c)) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTEND);
    for (auto& t : enumerateTargets())
        if (t.internal && t.active) internalOn = true;
    if (!internalOn) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL);
    std::filesystem::remove(dataDir() / L"privacy-restore.bin", ec);
}

// Outside privacy mode the virtual display must stay off: Windows switches a newly installed
// monitor on (extending the desktop), and an invisible screen swallows windows and the mouse.
void DisplayManager::dropStrayVirtual() {
    std::lock_guard<std::recursive_mutex> lk(mu_);
    if (privacyActive_) return;
    bool virtOn = false, otherOn = false, internalAvail = false;
    for (auto& t : enumerateTargets()) {
        if (t.virt && t.active) virtOn = true;
        if (!t.virt && t.active) otherOn = true;
        if (t.internal) internalAvail = true;
    }
    if (!virtOn) return;
    LONG rc = otherOn ? activateOnly([](const PathKind& k) { return !k.virt; })
                      : (internalAvail ? SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_INTERNAL) : ERROR_SUCCESS);
    OLOGI("virtual display switched off outside privacy mode (%ld)", rc);
}

void DisplayManager::onDisplayChange() {
    {
        std::lock_guard<std::recursive_mutex> lk(mu_);
        if (!privacyActive_ && !rollbackAt_) dropStrayVirtual();
    }
    if (notify_) notify_(state());
}

}  // namespace orion::win
