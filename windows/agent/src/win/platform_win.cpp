#include "win_common.hpp"  // must precede other Windows headers
#include "platform_win.hpp"
#include "netopt_win.hpp"

#include <endpointvolume.h>
#include <mmdeviceapi.h>
#include <propkeydef.h>  // DEFINE_PROPERTYKEY, needed before the PKEY_* header under WIN32_LEAN_AND_MEAN
#include <functiondiscoverykeys_devpkey.h>
#include <iphlpapi.h>
#include <powrprof.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wincrypt.h>
#include <ws2tcpip.h>

#include <fstream>
#include <sstream>
#include <thread>

#include "../core/util.hpp"

namespace orion::win {

// ---------------------------------------------------------------- DPAPI
bool dpapiSave(const std::filesystem::path& file, const std::string& plain) {
    DATA_BLOB in{(DWORD)plain.size(), (BYTE*)plain.data()}, out{};
    const wchar_t* desc = L"Orion Agent secret";
    if (!CryptProtectData(&in, desc, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out)) return false;
    auto tmp = file;
    tmp += L".tmp";
    bool ok;
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        f.write((const char*)out.pbData, out.cbData);
        ok = (bool)f;
    }
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return ok && MoveFileExW(tmp.c_str(), file.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
}

std::optional<std::string> dpapiLoad(const std::filesystem::path& file) {
    std::ifstream f(file, std::ios::binary);
    if (!f) return std::nullopt;
    std::stringstream ss;
    ss << f.rdbuf();
    std::string enc = ss.str();
    DATA_BLOB in{(DWORD)enc.size(), (BYTE*)enc.data()}, out{};
    if (!CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out)) return std::nullopt;
    std::string plain((const char*)out.pbData, out.cbData);
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return plain;
}

// ---------------------------------------------------------------- platform
WinPlatform::WinPlatform(ConsentUi consent, PairingDone done) : consent_(std::move(consent)), done_(std::move(done)) {
    display_ = std::make_unique<DisplayManager>([this](const json& ev) { emit(ev); });
    sunshine_ = std::make_unique<SunshineClient>([this](std::string& u, std::string& p) {
        auto s = loadSecret("sunshine");
        if (!s) return false;
        json j = json::parse(*s, nullptr, false);
        if (!j.is_object()) return false;
        u = j.value("user", "");
        p = j.value("pass", "");
        return !u.empty();
    });
    display_->restoreAfterCrashIfNeeded();
}

WinPlatform::~WinPlatform() { display_->privacyRestore(); }

std::string WinPlatform::hostName() {
    wchar_t buf[256];
    DWORD n = 256;
    if (GetComputerNameExW(ComputerNamePhysicalDnsHostname, buf, &n)) return narrow(buf);
    return "Windows PC";
}

bool WinPlatform::saveSecret(const std::string& name, const std::string& data) {
    return dpapiSave(dataDir() / widen(name + ".dpapi"), data);
}

std::optional<std::string> WinPlatform::loadSecret(const std::string& name) { return dpapiLoad(dataDir() / widen(name + ".dpapi")); }

std::optional<std::filesystem::path> WinPlatform::folder(const std::string& key) {
    const KNOWNFOLDERID* id = nullptr;
    if (key == "downloads") id = &FOLDERID_Downloads;
    else if (key == "documents") id = &FOLDERID_Documents;
    else if (key == "pictures") id = &FOLDERID_Pictures;
    else if (key == "videos") id = &FOLDERID_Videos;
    else if (key == "desktop") id = &FOLDERID_Desktop;
    if (!id) return std::nullopt;
    PWSTR p = nullptr;
    std::optional<std::filesystem::path> r;
    if (SUCCEEDED(SHGetKnownFolderPath(*id, KF_FLAG_CREATE, nullptr, &p))) r = std::filesystem::path(p);
    if (p) CoTaskMemFree(p);
    return r;
}

// Photo taken / file modified on the iPhone -> Windows "Date created" and "Date modified", so
// Explorer and Photos sort received originals by when they were shot, not when they arrived.
void WinPlatform::setFileTimes(const std::filesystem::path& file, int64_t createdMs, int64_t modifiedMs) {
    auto toFt = [](int64_t ms) {
        ULARGE_INTEGER u;
        u.QuadPart = (ULONGLONG)(ms + 11644473600000LL) * 10000ULL;  // 100 ns ticks since 1601
        FILETIME ft;
        ft.dwLowDateTime = u.LowPart;
        ft.dwHighDateTime = u.HighPart;
        return ft;
    };
    HANDLE h = CreateFileW(file.c_str(), FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return;
    FILETIME c = toFt(createdMs ? createdMs : modifiedMs), m = toFt(modifiedMs ? modifiedMs : createdMs);
    SetFileTime(h, &c, nullptr, &m);
    CloseHandle(h);
}

bool WinPlatform::reveal(const std::filesystem::path& target, bool select) {
    std::wstring args = select ? L"/select,\"" + target.wstring() + L"\"" : L"\"" + target.wstring() + L"\"";
    AllowSetForegroundWindow(ASFW_ANY);  // let Explorer come to the front
    HINSTANCE r = ShellExecuteW(nullptr, L"open", L"explorer.exe", args.c_str(), nullptr, SW_SHOWNORMAL);
    return (INT_PTR)r > 32;
}

std::vector<std::string> WinPlatform::localAddresses() {
    std::vector<std::string> lan, tailscale;
    ULONG size = 32 * 1024;
    std::vector<uint8_t> buf(size);
    ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    if (GetAdaptersAddresses(AF_INET, flags, nullptr, (IP_ADAPTER_ADDRESSES*)buf.data(), &size) == ERROR_BUFFER_OVERFLOW) {
        buf.resize(size);
        if (GetAdaptersAddresses(AF_INET, flags, nullptr, (IP_ADAPTER_ADDRESSES*)buf.data(), &size) != NO_ERROR) return {};
    }
    for (auto* a = (IP_ADAPTER_ADDRESSES*)buf.data(); a; a = a->Next) {
        if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
        for (auto* u = a->FirstUnicastAddress; u; u = u->Next) {
            auto* sin = (sockaddr_in*)u->Address.lpSockaddr;
            uint32_t ip = ntohl(sin->sin_addr.s_addr);
            if ((ip >> 16) == 0xA9FE) continue;  // 169.254/16 link-local
            char s[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &sin->sin_addr, s, sizeof s);
            bool cgnat = (ip & 0xFFC00000u) == 0x64400000u;  // 100.64/10 = Tailscale
            (cgnat ? tailscale : lan).push_back(s);
        }
    }
    lan.insert(lan.end(), tailscale.begin(), tailscale.end());
    return lan;
}

static bool enableShutdownPrivilege() {
    HANDLE tok;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &tok)) return false;
    TOKEN_PRIVILEGES tp{};
    tp.PrivilegeCount = 1;
    tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
    bool ok = LookupPrivilegeValueW(nullptr, SE_SHUTDOWN_NAME, &tp.Privileges[0].Luid) &&
              AdjustTokenPrivileges(tok, FALSE, &tp, 0, nullptr, nullptr) && GetLastError() == ERROR_SUCCESS;
    CloseHandle(tok);
    return ok;
}

json WinPlatform::power(const std::string& action) {
    // Run after a short delay so the acknowledgement reaches the phone before the network drops.
    std::thread([action] {
        std::this_thread::sleep_for(std::chrono::milliseconds(action == "lock" ? 100 : 1200));
        if (action == "lock") {
            if (!LockWorkStation()) OLOGE("LockWorkStation: %s", lastErrorText().c_str());
        } else if (action == "sleep") {
            if (!SetSuspendState(FALSE, FALSE, FALSE)) OLOGE("SetSuspendState: %s", lastErrorText().c_str());
        } else {
            enableShutdownPrivilege();
            // No SHUTDOWN_FORCE_*: apps with unsaved work may block, exactly as when using the Start menu.
            DWORD flags = (action == "restart" ? SHUTDOWN_RESTART : SHUTDOWN_POWEROFF);
            DWORD rc = InitiateShutdownW(nullptr, (LPWSTR)L"Requested from Orion on iPhone", 0, flags,
                                         SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER | SHTDN_REASON_FLAG_PLANNED);
            if (rc != ERROR_SUCCESS) OLOGE("InitiateShutdown(%s): %s", action.c_str(), lastErrorText(rc).c_str());
        }
    }).detach();
    OLOGI("power action '%s' accepted", action.c_str());
    return json{{"acknowledged", true}};
}

json WinPlatform::displaySet(const json& req) {
    if (req.value("restore", false)) return display_->restoreOriginal();
    if (req.contains("primaryId")) return display_->setPrimary(req.value("primaryId", ""));
    if (req.contains("mode")) return display_->setTopology(req.value("mode", ""));
    return display_->setMode(req.value("displayId", ""), req.value("width", 0), req.value("height", 0), req.value("refreshHz", 0));
}

// ---------------------------------------------------------------- audio (Core Audio)
static bool withEndpoint(const std::function<void(IMMDevice*, IAudioEndpointVolume*)>& fn) {
    ComInit com;
    ComPtr<IMMDeviceEnumerator> en;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator), (void**)&en)))
        return false;
    ComPtr<IMMDevice> dev;
    if (FAILED(en->GetDefaultAudioEndpoint(eRender, eConsole, &dev))) return false;
    ComPtr<IAudioEndpointVolume> vol;
    if (FAILED(dev->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr, (void**)&vol))) return false;
    fn(dev.p, vol.p);
    return true;
}

json WinPlatform::audioGet() {
    json j{{"t", "audio.state"}, {"supported", false}};
    withEndpoint([&](IMMDevice* dev, IAudioEndpointVolume* vol) {
        float level = 0;
        BOOL mute = FALSE;
        vol->GetMasterVolumeLevelScalar(&level);
        vol->GetMute(&mute);
        std::string name = "Speakers";
        ComPtr<IPropertyStore> ps;
        if (SUCCEEDED(dev->OpenPropertyStore(STGM_READ, &ps))) {
            PROPVARIANT pv;
            PropVariantInit(&pv);
            if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR) name = narrow(pv.pwszVal);
            PropVariantClear(&pv);
        }
        j = json{{"t", "audio.state"}, {"supported", true}, {"device", name}, {"volume", level}, {"muted", (bool)mute}};
    });
    return j;
}

json WinPlatform::audioSet(const json& req) {
    bool ok = withEndpoint([&](IMMDevice*, IAudioEndpointVolume* vol) {
        if (req.contains("volume") && req["volume"].is_number()) {
            float v = std::clamp(req["volume"].get<float>(), 0.0f, 1.0f);
            vol->SetMasterVolumeLevelScalar(v, nullptr);
        }
        if (req.contains("muted") && req["muted"].is_boolean()) vol->SetMute(req["muted"].get<bool>(), nullptr);
    });
    if (!ok) throw ApiError("unsupported", "no Windows audio output device");
    return audioGet();
}

json WinPlatform::sunshineConfigure(const json& req) {
    if (req.contains("encoder")) return sunshine_->setEncoder(req.value("encoder", "auto"));
    throw ApiError("invalid", "nothing to configure");
}

json WinPlatform::netStatus() {
    // Cached for 3 s: the overlay polls, and WLAN/COM queries take a few milliseconds each.
    static std::mutex mu;
    static uint64_t at = 0;
    static json cached;
    std::lock_guard<std::mutex> lk(mu);
    if (at && monotonicMs() - at < 3000) return cached;
    WifiLink w = wifiLink();
    json wifi = {{"connected", w.connected}, {"ssid", w.ssid}, {"band", w.band}, {"channel", w.channel},
                 {"signal", w.signal}, {"rxMbps", w.rxMbps}, {"txMbps", w.txMbps}, {"phy", w.phy}};
    json nets = json::array();
    bool pub = false;
    for (auto& n : networkCategories()) {
        nets.push_back({{"name", n.name}, {"category", n.category}});
        pub = pub || n.category == "Public";
    }
    cached = {{"wifi", wifi}, {"networks", nets}, {"publicNetwork", pub},
              {"hotspot", hotspotInfo_ ? hotspotInfo_() : json::object()}};
    at = monotonicMs();
    return cached;
}

json WinPlatform::startupInfo() {
    // schtasks.exe can take seconds on a busy PC and this runs on every connect: cache the answer.
    static std::mutex mu;
    static uint64_t checkedAt = 0;
    static bool taskRegistered = false;
    {
        std::lock_guard<std::mutex> lk(mu);
        if (checkedAt == 0 || monotonicMs() - checkedAt > 5 * 60 * 1000) {
            taskRegistered = runHidden(L"schtasks.exe /Query /TN \"OrionAgent\"", 5000) == 0;
            checkedAt = monotonicMs();
        }
    }
    bool installed = false;
    bool sunshine = sunshineServiceRunning(&installed);
    return json{{"agentTaskRegistered", taskRegistered}, {"sunshineServiceInstalled", installed}, {"sunshineServiceRunning", sunshine}};
}

void WinPlatform::wakeDisplay() {
    SetThreadExecutionState(ES_DISPLAY_REQUIRED);  // one-shot: turns the screen on / resets the idle timer
    INPUT in[2]{};
    in[0].type = in[1].type = INPUT_MOUSE;
    in[0].mi.dwFlags = in[1].mi.dwFlags = MOUSEEVENTF_MOVE;
    in[0].mi.dx = 1;
    in[1].mi.dx = -1;
    SendInput(2, in, sizeof(INPUT));
}

}  // namespace orion::win

// ---------------------------------------------------------------- clipboard (text)
namespace orion::win {
namespace {
// Another app may hold the clipboard for a moment: retry briefly.
bool openClipboardRetry() {
    for (int i = 0; i < 20; i++) {
        if (OpenClipboard(nullptr)) return true;
        Sleep(25);
    }
    return false;
}
}  // namespace

std::string WinPlatform::clipboardGet() {
    if (!openClipboardRetry()) throw ApiError("busy", "The PC's clipboard is in use by another app. Try again.");
    std::string out;
    if (HANDLE h = GetClipboardData(CF_UNICODETEXT)) {
        if (auto* w = static_cast<const wchar_t*>(GlobalLock(h))) {
            size_t n = wcsnlen(w, GlobalSize(h) / sizeof(wchar_t));
            out = narrow(std::wstring(w, n));
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    return out;
}

void WinPlatform::clipboardSet(const std::string& text) {
    std::wstring w = widen(text);
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, (w.size() + 1) * sizeof(wchar_t));
    if (!mem) throw ApiError("internal", "out of memory");
    if (auto* p = static_cast<wchar_t*>(GlobalLock(mem))) {
        memcpy(p, w.c_str(), (w.size() + 1) * sizeof(wchar_t));
        GlobalUnlock(mem);
    }
    if (!openClipboardRetry()) {
        GlobalFree(mem);
        throw ApiError("busy", "The PC's clipboard is in use by another app. Try again.");
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, mem)) {
        GlobalFree(mem);  // ownership passes to the system only on success
        CloseClipboard();
        throw ApiError("internal", "Couldn't set the PC's clipboard.");
    }
    CloseClipboard();
}

}  // namespace orion::win
