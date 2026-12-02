#include "win_common.hpp"  // must precede other Windows headers
#include "netopt_win.hpp"

#include <iphlpapi.h>
#include <netlistmgr.h>
#include <newdev.h>
#include <powrprof.h>
#include <setupapi.h>
#include <shellapi.h>
#include <wlanapi.h>

#include <fstream>

#include "../core/util.hpp"

namespace orion::win {

namespace {

// Power plan: "Wireless Adapter Settings" > "Power Saving Mode" (0 = Maximum Performance).
const GUID kWirelessSubgroup = {0x19cbb8fa, 0x5279, 0x450e, {0x9f, 0xac, 0x8a, 0x3d, 0x5f, 0xed, 0xd0, 0xc1}};
const GUID kWirelessPowerSaving = {0x12bbebe6, 0x58d6, 0x4636, {0x95, 0xbb, 0x32, 0x17, 0xef, 0x86, 0x7c, 0x1a}};
// Declared here so no uuid import library is needed (identical on MSVC and MinGW).
const GUID kClsidNetworkListManager = {0xDCB00C01, 0x570F, 0x4A9B, {0x8D, 0x69, 0x19, 0x9F, 0xDB, 0xA5, 0x72, 0x3B}};
const GUID kIidNetworkListManager = {0xDCB00000, 0x570F, 0x4A9B, {0x8D, 0x69, 0x19, 0x9F, 0xDB, 0xA5, 0x72, 0x3B}};

std::filesystem::path restoreFile() { return dataDir() / L"wifi-power-restore.json"; }

std::string guidStr(const GUID& g) {
    wchar_t buf[64];
    StringFromGUID2(g, buf, 64);
    return narrow(buf);
}

bool guidParse(const std::string& s, GUID* g) { return SUCCEEDED(CLSIDFromString(widen(s).c_str(), g)); }

bool writePower(const GUID& scheme, DWORD ac, DWORD dc) {
    DWORD e1 = PowerWriteACValueIndex(nullptr, &scheme, &kWirelessSubgroup, &kWirelessPowerSaving, ac);
    DWORD e2 = PowerWriteDCValueIndex(nullptr, &scheme, &kWirelessSubgroup, &kWirelessPowerSaving, dc);
    GUID* active = nullptr;
    if (PowerGetActiveScheme(nullptr, &active) == ERROR_SUCCESS) {
        if (IsEqualGUID(*active, scheme)) PowerSetActiveScheme(nullptr, &scheme);  // re-apply so the driver sees it now
        LocalFree(active);
    }
    return e1 == ERROR_SUCCESS && e2 == ERROR_SUCCESS;
}

// A previous run that crashed (or lost power) may have left power saving off: put it back.
void recoverFromCrash() {
    std::ifstream f(restoreFile());
    if (!f) return;
    json j = json::parse(f, nullptr, false);
    f.close();
    GUID scheme;
    if (j.is_object() && guidParse(j.value("scheme", ""), &scheme)) {
        writePower(scheme, j.value("ac", 0u), j.value("dc", 0u));
        OLOGI("wifi: restored power saving left over from the last run");
    }
    std::error_code ec;
    std::filesystem::remove(restoreFile(), ec);
}

bool containsI(const std::wstring& hay, const wchar_t* needle) {
    std::wstring a = hay, b = needle;
    for (auto& c : a) c = towlower(c);
    for (auto& c : b) c = towlower(c);
    return a.find(b) != std::wstring::npos;
}

// Adapters that are not "the network the iPhone is on".
std::vector<GUID> ignoredAdapters(bool loopbackOnly = false) {
    std::vector<GUID> out;
    ULONG len = 32 * 1024;
    std::vector<char> buf(len);
    auto* aa = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
    ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_ALL_INTERFACES;
    if (GetAdaptersAddresses(AF_UNSPEC, flags, nullptr, aa, &len) == ERROR_BUFFER_OVERFLOW) {
        buf.resize(len);
        aa = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
    }
    if (GetAdaptersAddresses(AF_UNSPEC, flags, nullptr, aa, &len) != NO_ERROR) return out;
    for (auto* a = aa; a; a = a->Next) {
        std::wstring d = a->Description ? a->Description : L"";
        bool loop = containsI(d, L"KM-TEST");
        bool other = containsI(d, L"Tailscale") || containsI(d, L"Wintun") || containsI(d, L"Wi-Fi Direct Virtual");
        if (!(loop || (!loopbackOnly && other))) continue;
        GUID g;
        if (guidParse(a->AdapterName ? a->AdapterName : "", &g)) out.push_back(g);
    }
    return out;
}

std::wstring psEncoded(const std::string& script) {
    std::wstring w = widen(script);
    const auto* p = reinterpret_cast<const unsigned char*>(w.data());
    size_t n = w.size() * sizeof(wchar_t);
    static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string o;
    for (size_t i = 0; i < n; i += 3) {
        uint32_t v = p[i] << 16 | (i + 1 < n ? p[i + 1] << 8 : 0) | (i + 2 < n ? p[i + 2] : 0);
        o += t[v >> 18 & 63];
        o += t[v >> 12 & 63];
        o += i + 1 < n ? t[v >> 6 & 63] : '=';
        o += i + 2 < n ? t[v & 63] : '=';
    }
    return widen(o);
}

// Runs a program elevated (UAC prompt) and waits. Returns the exit code, or -1 if refused/failed.
int runElevated(const std::wstring& file, const std::wstring& params, DWORD timeoutMs, std::string* message) {
    SHELLEXECUTEINFOW sei{sizeof sei};
    sei.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC;
    sei.lpVerb = L"runas";
    sei.lpFile = file.c_str();
    sei.lpParameters = params.c_str();
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei) || !sei.hProcess) {
        DWORD e = GetLastError();
        if (message) *message = e == ERROR_CANCELLED ? "The administrator prompt was declined." : lastErrorText(e);
        return -1;
    }
    DWORD rc = 1;
    if (WaitForSingleObject(sei.hProcess, timeoutMs) == WAIT_OBJECT_0) GetExitCodeProcess(sei.hProcess, &rc);
    else if (message) *message = "Timed out.";
    CloseHandle(sei.hProcess);
    return (int)rc;
}

}  // namespace

// ---------------------------------------------------------------- Wi-Fi tuning
json WifiTuning::apply() {
    std::lock_guard<std::mutex> lk(mu_);
    json errors = json::array();
    json r = json::object();
    recoverFromCrash();

    // 1) Adapter power saving is switched off only while an iPhone is connected (setStreaming), so
    //    the laptop's battery life is unaffected the rest of the time.
    r["powerSaving"] = powerChanged_ ? "off" : "while streaming";

    // 2) Media streaming mode on every Wi-Fi interface (held for as long as the handle is open).
    int streaming = 0;
    if (!wlan_) {
        DWORD ver = 0;
        HANDLE h = nullptr;
        if (WlanOpenHandle(2, nullptr, &ver, &h) == ERROR_SUCCESS) wlan_ = h;
        else errors.push_back("WLAN service not available");
    }
    if (wlan_) {
        PWLAN_INTERFACE_INFO_LIST list = nullptr;
        if (WlanEnumInterfaces((HANDLE)wlan_, nullptr, &list) == ERROR_SUCCESS) {
            for (DWORD i = 0; i < list->dwNumberOfItems; i++) {
                BOOL on = TRUE;
                DWORD e = WlanSetInterface((HANDLE)wlan_, &list->InterfaceInfo[i].InterfaceGuid, wlan_intf_opcode_media_streaming_mode,
                                           sizeof on, &on, nullptr);
                if (e == ERROR_SUCCESS) streaming++;
                else errors.push_back("media streaming mode: " + lastErrorText(e));
            }
            WlanFreeMemory(list);
        }
    }
    r["mediaStreaming"] = streaming > 0;
    r["errors"] = errors;
    if (streaming) OLOGI("wifi: media streaming mode on (%d interface%s)", streaming, streaming == 1 ? "" : "s");
    for (auto& e : errors) OLOGW("wifi tuning: %s", e.get<std::string>().c_str());
    last_ = r;
    return r;
}

// Background scans make the radio leave its channel every ~60 s for 50-100 ms: the classic periodic
// lag spike. They're turned off only while an iPhone is actually connected, so Windows can still
// roam and refresh its network list the rest of the time.
// Power plan: wireless adapter power saving -> Maximum Performance (AC and battery). Caller holds mu_.
void WifiTuning::powerSavingOff(json& errors) {
    if (powerChanged_) return;
    GUID* scheme = nullptr;
    if (PowerGetActiveScheme(nullptr, &scheme) != ERROR_SUCCESS) return;
    DWORD ac = 0, dc = 0;
    bool okAc = PowerReadACValueIndex(nullptr, scheme, &kWirelessSubgroup, &kWirelessPowerSaving, &ac) == ERROR_SUCCESS;
    bool okDc = PowerReadDCValueIndex(nullptr, scheme, &kWirelessSubgroup, &kWirelessPowerSaving, &dc) == ERROR_SUCCESS;
    if (okAc && okDc && (ac != 0 || dc != 0)) {
        // Remember the original values on disk before touching anything (crash safety).
        std::ofstream(restoreFile()) << json{{"scheme", guidStr(*scheme)}, {"ac", ac}, {"dc", dc}}.dump();
        if (writePower(*scheme, 0, 0)) {
            powerChanged_ = true;
            OLOGI("wifi: adapter power saving -> Maximum Performance while streaming (was AC %lu / DC %lu)", ac, dc);
        } else {
            std::error_code ec;
            std::filesystem::remove(restoreFile(), ec);
            errors.push_back("power plan could not be changed");
        }
    }
    LocalFree(scheme);
}

// Caller holds mu_.
void WifiTuning::powerSavingRestore() {
    if (!powerChanged_) return;
    recoverFromCrash();  // the file holds the original values
    powerChanged_ = false;
    OLOGI("wifi: adapter power saving restored");
}

// While an iPhone is connected: adapter power saving off and background scans paused (they make the
// radio leave its channel every ~60 s for 50-100 ms: the classic periodic lag spike). Both go back
// when no iPhone is connected, so Windows can roam and the battery lasts as usual.
void WifiTuning::setStreaming(bool active) {
    std::lock_guard<std::mutex> lk(mu_);
    if (active == streaming_) return;
    streaming_ = active;
    if (active) {
        json errors = json::array();
        powerSavingOff(errors);
        for (auto& e : errors) OLOGW("wifi tuning: %s", e.get<std::string>().c_str());
        PWLAN_INTERFACE_INFO_LIST list = nullptr;
        if (wlan_ && WlanEnumInterfaces((HANDLE)wlan_, nullptr, &list) == ERROR_SUCCESS) {
            for (DWORD i = 0; i < list->dwNumberOfItems; i++) {
                const GUID& g = list->InterfaceInfo[i].InterfaceGuid;
                BOOL off = FALSE;
                DWORD e = WlanSetInterface((HANDLE)wlan_, &g, wlan_intf_opcode_background_scan_enabled, sizeof off, &off, nullptr);
                if (e == ERROR_SUCCESS) scanOffIfaces_.push_back(guidStr(g));
                else OLOGD("wifi: background scan stays on (%s)", lastErrorText(e).c_str());
            }
            WlanFreeMemory(list);
            if (!scanOffIfaces_.empty()) OLOGI("wifi: background scanning paused while streaming");
        }
    } else {
        if (wlan_) {
            for (auto& s : scanOffIfaces_) {
                GUID g;
                BOOL on = TRUE;
                if (guidParse(s, &g)) WlanSetInterface((HANDLE)wlan_, &g, wlan_intf_opcode_background_scan_enabled, sizeof on, &on, nullptr);
            }
            if (!scanOffIfaces_.empty()) OLOGI("wifi: background scanning resumed");
        }
        scanOffIfaces_.clear();
        powerSavingRestore();
    }
    last_["backgroundScanOff"] = !scanOffIfaces_.empty();
    last_["powerSaving"] = powerChanged_ ? "off" : "while streaming";
}

void WifiTuning::restore() {
    std::lock_guard<std::mutex> lk(mu_);
    if (wlan_) {
        for (auto& s : scanOffIfaces_) {
            GUID g;
            BOOL on = TRUE;
            if (guidParse(s, &g)) WlanSetInterface((HANDLE)wlan_, &g, wlan_intf_opcode_background_scan_enabled, sizeof on, &on, nullptr);
        }
        scanOffIfaces_.clear();
        WlanCloseHandle((HANDLE)wlan_, nullptr);  // media streaming mode reverts with the handle
        wlan_ = nullptr;
    }
    powerSavingRestore();
    streaming_ = false;
}

json WifiTuning::state() const {
    std::lock_guard<std::mutex> lk(mu_);
    return last_;
}

// ---------------------------------------------------------------- Wi-Fi link facts
WifiLink wifiLink() {
    WifiLink w;
    DWORD ver = 0;
    HANDLE h = nullptr;
    if (WlanOpenHandle(2, nullptr, &ver, &h) != ERROR_SUCCESS) return w;
    PWLAN_INTERFACE_INFO_LIST list = nullptr;
    if (WlanEnumInterfaces(h, nullptr, &list) == ERROR_SUCCESS) {
        for (DWORD i = 0; i < list->dwNumberOfItems && !w.connected; i++) {
            const auto& ifc = list->InterfaceInfo[i];
            if (ifc.isState != wlan_interface_state_connected) continue;
            DWORD sz = 0;
            PWLAN_CONNECTION_ATTRIBUTES ca = nullptr;
            if (WlanQueryInterface(h, &ifc.InterfaceGuid, wlan_intf_opcode_current_connection, nullptr, &sz, (PVOID*)&ca, nullptr) !=
                ERROR_SUCCESS)
                continue;
            const auto& as = ca->wlanAssociationAttributes;
            w.connected = true;
            w.ssid.assign((const char*)as.dot11Ssid.ucSSID, as.dot11Ssid.uSSIDLength);
            w.signal = (int)as.wlanSignalQuality;
            w.rxMbps = (int)(as.ulRxRate / 1000);
            w.txMbps = (int)(as.ulTxRate / 1000);
            switch ((int)as.dot11PhyType) {
                case 7: w.phy = "Wi-Fi 4"; break;
                case 8: w.phy = "Wi-Fi 5"; break;
                case 10: w.phy = "Wi-Fi 6"; break;
                case 11: w.phy = "Wi-Fi 7"; break;
                default: break;
            }
            ULONG* ch = nullptr;
            if (WlanQueryInterface(h, &ifc.InterfaceGuid, wlan_intf_opcode_channel_number, nullptr, &sz, (PVOID*)&ch, nullptr) ==
                ERROR_SUCCESS) {
                w.channel = (int)*ch;
                WlanFreeMemory(ch);
            }
            // Exact band from the access point's centre frequency (channel numbers repeat on 6 GHz).
            PWLAN_BSS_LIST bss = nullptr;
            DOT11_SSID ssid = as.dot11Ssid;  // the API takes a non-const pointer
            if (WlanGetNetworkBssList(h, &ifc.InterfaceGuid, &ssid, dot11_BSS_type_infrastructure, TRUE, nullptr, &bss) ==
                ERROR_SUCCESS) {
                for (DWORD b = 0; b < bss->dwNumberOfItems; b++) {
                    if (memcmp(bss->wlanBssEntries[b].dot11Bssid, as.dot11Bssid, 6) != 0) continue;
                    ULONG khz = bss->wlanBssEntries[b].ulChCenterFrequency;
                    w.band = khz < 3000000 ? "2.4 GHz" : khz < 5925000 ? "5 GHz" : "6 GHz";
                }
                WlanFreeMemory(bss);
            }
            if (w.band.empty() && w.channel) w.band = w.channel <= 14 ? "2.4 GHz" : "5 GHz";
            WlanFreeMemory(ca);
        }
        WlanFreeMemory(list);
    }
    WlanCloseHandle(h, nullptr);
    return w;
}

// ---------------------------------------------------------------- network category
std::vector<NetCategory> networkCategories() {
    std::vector<NetCategory> out;
    ComInit com;
    ComPtr<INetworkListManager> nlm;
    if (FAILED(CoCreateInstance(kClsidNetworkListManager, nullptr, CLSCTX_ALL, kIidNetworkListManager, (void**)&nlm))) return out;
    ComPtr<IEnumNetworks> nets;
    if (FAILED(nlm->GetNetworks(NLM_ENUM_NETWORK_CONNECTED, &nets)) || !nets) return out;
    auto ignored = ignoredAdapters();
    for (;;) {
        ComPtr<INetwork> net;
        ULONG got = 0;
        if (nets->Next(1, &net, &got) != S_OK || got == 0) break;
        // Skip networks that only exist on the loopback / Tailscale / Wi-Fi Direct adapters.
        bool relevant = false;
        ComPtr<IEnumNetworkConnections> conns;
        if (SUCCEEDED(net->GetNetworkConnections(&conns)) && conns) {
            for (;;) {
                ComPtr<INetworkConnection> c;
                ULONG n = 0;
                if (conns->Next(1, &c, &n) != S_OK || n == 0) break;
                GUID id;
                if (FAILED(c->GetAdapterId(&id))) continue;
                bool skip = false;
                for (auto& g : ignored) skip = skip || IsEqualGUID(g, id);
                relevant = relevant || !skip;
            }
        }
        if (!relevant) continue;
        NLM_NETWORK_CATEGORY cat = NLM_NETWORK_CATEGORY_PUBLIC;
        net->GetCategory(&cat);
        BSTR name = nullptr;
        NetCategory nc;
        if (SUCCEEDED(net->GetName(&name)) && name) {
            nc.name = narrow(name);
            SysFreeString(name);
        }
        nc.category = cat == NLM_NETWORK_CATEGORY_PRIVATE ? "Private" : cat == NLM_NETWORK_CATEGORY_DOMAIN_AUTHENTICATED ? "Domain" : "Public";
        out.push_back(nc);
    }
    return out;
}

bool makeNetworksPrivate() {
    const char* script = R"PS(
Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq 'Public' } | ForEach-Object {
  $a = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue
  if ($a -and $a.InterfaceDescription -notmatch 'KM-TEST|Tailscale|Wintun') {
    Set-NetConnectionProfile -InterfaceIndex $_.InterfaceIndex -NetworkCategory Private
  }
}
)PS";
    std::string msg;
    int rc = runElevated(L"powershell.exe", L"-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + psEncoded(script),
                         60000, &msg);
    if (rc != 0) OLOGW("network -> Private failed (%d) %s", rc, msg.c_str());
    else OLOGI("networks switched from Public to Private");
    return rc == 0;
}

// ---------------------------------------------------------------- loopback adapter (offline hotspot)
bool loopbackAdapterPresent() { return !ignoredAdapters(true).empty(); }

// Creates a root-enumerated device and installs its driver from `inf` (what devcon.exe install
// does). Needs admin. Windows shows its own "install this device software?" prompt for drivers
// that aren't Microsoft-signed.
unsigned long installRootDevice(const std::wstring& inf, const std::wstring& hardwareId, std::string* message) {
    GUID cls;
    wchar_t className[64];  // MAX_CLASS_NAME_LEN is 32
    auto fail = [&](const char* step) {
        DWORD e = GetLastError();
        if (message) *message = std::string(step) + ": " + lastErrorText(e);
        OLOGE("device install (%s): %s: %s", narrow(hardwareId).c_str(), step, lastErrorText(e).c_str());
        return e ? e : (DWORD)ERROR_GEN_FAILURE;
    };
    if (!SetupDiGetINFClassW(inf.c_str(), &cls, className, 64, nullptr)) return fail("driver .inf not found");
    HDEVINFO set = SetupDiCreateDeviceInfoList(&cls, nullptr);
    if (set == INVALID_HANDLE_VALUE) return fail("device list");
    SP_DEVINFO_DATA dev{};
    dev.cbSize = sizeof dev;
    unsigned long rc = 0;
    std::vector<wchar_t> hwid(hardwareId.begin(), hardwareId.end());
    hwid.push_back(0);
    hwid.push_back(0);  // REG_MULTI_SZ
    if (!SetupDiCreateDeviceInfoW(set, className, &cls, nullptr, nullptr, DICD_GENERATE_ID, &dev)) rc = fail("create device");
    else if (!SetupDiSetDeviceRegistryPropertyW(set, &dev, SPDRP_HARDWAREID, (const BYTE*)hwid.data(), (DWORD)(hwid.size() * sizeof(wchar_t))))
        rc = fail("hardware id");
    else if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, &dev)) rc = fail("register device");
    else {
        BOOL reboot = FALSE;
        if (!UpdateDriverForPlugAndPlayDevicesW(nullptr, hardwareId.c_str(), inf.c_str(), INSTALLFLAG_FORCE, &reboot)) {
            rc = fail("install driver");
            SetupDiCallClassInstaller(DIF_REMOVE, set, &dev);
        } else {
            OLOGI("device %s installed%s", narrow(hardwareId).c_str(), reboot ? " (Windows asks for a restart)" : "");
            if (message) *message = reboot ? "Installed. Windows asks for a restart." : "Installed.";
        }
    }
    SetupDiDestroyDeviceInfoList(set);
    return rc;
}

unsigned long installLoopbackAdapter(std::string* message) {
    wchar_t win[MAX_PATH];
    GetWindowsDirectoryW(win, MAX_PATH);
    return installRootDevice(std::wstring(win) + L"\\INF\\netloop.inf", L"*MSLOOP", message);
}

bool installLoopbackElevated(std::string* message) {
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    int rc = runElevated(exe, L"--install-loopback", 120000, message);
    if (rc == 0) {
        for (int i = 0; i < 20 && !loopbackAdapterPresent(); i++) Sleep(250);  // let the adapter come up
        return true;
    }
    if (message && message->empty()) *message = "Installing the adapter failed (" + std::to_string(rc) + "). See agent.log.";
    return false;
}

}  // namespace orion::win
