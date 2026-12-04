// Orion Agent for Windows: background process (no window) with a tray icon, the pairing QR
// window and the local consent prompt. Started at logon by the "OrionAgent" scheduled task.
#include "win_common.hpp"  // must precede other Windows headers
#include <shellapi.h>
#include <windns.h>

#include <qrcodegen/qrcodegen.hpp>

#include <atomic>
#include <future>
#include <mutex>
#include <thread>

#include "../core/agent.hpp"
#include "hotspot_win.hpp"
#include "netopt_win.hpp"
#include "platform_win.hpp"

using namespace orion;
using namespace orion::win;

namespace {

constexpr UINT WM_TRAY = WM_APP + 1;
constexpr UINT WM_SHOW_PAIRING = WM_APP + 2;
constexpr UINT WM_PAIR_RESULT = WM_APP + 3;
constexpr UINT WM_SHOW_HOME = WM_APP + 4;
constexpr UINT WM_HOTSPOT = WM_APP + 5;
constexpr UINT WM_NETCHECK = WM_APP + 6;
constexpr UINT_PTR TIMER_KEEPAWAKE = 2, TIMER_HOME = 3;
constexpr int HOTKEY_RESTORE = 1;
enum : UINT { ID_PAIR = 100, ID_RESTORE, ID_LOG, ID_QUIT, ID_OPEN, ID_HOTSPOT, ID_HOTSPOT_AUTO, ID_MAKE_PRIVATE, ID_REVOKE_BASE = 1000 };

HINSTANCE g_inst;
HWND g_main = nullptr, g_pairWnd = nullptr, g_homeWnd = nullptr;
HICON g_icon = nullptr;
bool g_toldAboutTray = false;
HotspotState g_hotspot;                 // last known state (written on the UI thread)
std::mutex g_hotspotMu;                  // guards g_hotspot writes / reads from agent threads
std::atomic<bool> g_hotspotBusy{false};  // a PowerShell call is running
std::wstring g_hotspotBusyText;
bool g_hotspotUserAction = false;
bool g_hotspotUserStopped = false;  // "Stop hotspot" was clicked: auto-start doesn't fight the user
HWND g_hotspotBtn = nullptr, g_hotspotAutoChk = nullptr;
HBRUSH g_darkBrush = nullptr;
WifiTuning g_wifi;                       // Wi-Fi low-latency tweaks, restored on exit
std::atomic<bool> g_loopback{false};     // KM-TEST loopback adapter installed (offline hotspot source)
std::vector<std::string> g_publicNets;   // connected networks Windows treats as Public (UI thread)
std::atomic<bool> g_netCheckBusy{false};
std::atomic<bool> g_quitting{false};
RECT g_publicRect{};                     // clickable warning line in the home window
NOTIFYICONDATAW g_nid{};
std::unique_ptr<WinPlatform> g_platform;
std::unique_ptr<Agent> g_agent;
PairingInfo g_pairInfo;
std::wstring g_pairStatus;
std::vector<TrustedDevice> g_menuDevices;
PDNS_SERVICE_INSTANCE g_dnsInstance = nullptr;
DNS_SERVICE_REGISTER_REQUEST g_dnsReq{};

HICON makeIcon() {
    // Small vector-drawn tray icon (blue rounded square with a white ring) - no bitmap assets.
    const int s = 32;
    HDC screen = GetDC(nullptr);
    HDC dc = CreateCompatibleDC(screen);
    HBITMAP color = CreateCompatibleBitmap(screen, s, s);
    HBITMAP mask = CreateBitmap(s, s, 1, 1, nullptr);
    HGDIOBJ old = SelectObject(dc, color);
    RECT r{0, 0, s, s};
    HBRUSH bg = CreateSolidBrush(RGB(0, 0, 0));
    FillRect(dc, &r, bg);
    HBRUSH blue = CreateSolidBrush(RGB(10, 132, 255));
    HGDIOBJ ob = SelectObject(dc, blue);
    HGDIOBJ op = SelectObject(dc, GetStockObject(NULL_PEN));
    RoundRect(dc, 1, 1, s - 1, s - 1, 10, 10);
    HPEN white = CreatePen(PS_SOLID, 4, RGB(242, 244, 248));
    SelectObject(dc, white);
    SelectObject(dc, GetStockObject(NULL_BRUSH));
    Ellipse(dc, 8, 8, s - 8, s - 8);
    SelectObject(dc, ob);
    SelectObject(dc, op);
    SelectObject(dc, mask);
    FillRect(dc, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
    HBRUSH blk = (HBRUSH)GetStockObject(BLACK_BRUSH);
    SelectObject(dc, blk);
    SelectObject(dc, GetStockObject(NULL_PEN));
    RoundRect(dc, 1, 1, s - 1, s - 1, 10, 10);
    SelectObject(dc, old);
    ICONINFO ii{TRUE, 0, 0, mask, color};
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(bg);
    DeleteObject(blue);
    DeleteObject(white);
    DeleteObject(color);
    DeleteObject(mask);
    DeleteDC(dc);
    ReleaseDC(nullptr, screen);
    return icon;
}

void balloon(const std::wstring& title, const std::wstring& text) {
    g_nid.uFlags = NIF_INFO;
    wcsncpy_s(g_nid.szInfoTitle, title.c_str(), _TRUNCATE);
    wcsncpy_s(g_nid.szInfo, text.c_str(), _TRUNCATE);
    g_nid.dwInfoFlags = NIIF_INFO;
    Shell_NotifyIconW(NIM_MODIFY, &g_nid);
}

// Shown once per run, the first time a window is closed: closing never stops Orion.
void tellRunningInBackground() {
    if (g_toldAboutTray) return;
    g_toldAboutTray = true;
    balloon(L"Orion is still running", L"Your iPhone can keep connecting. Orion lives in the tray (^ next to the clock).");
}

// ---------------------------------------------------------------- mDNS (_orion._tcp)
void registerMdns(uint16_t port) {
    std::wstring host = widen(g_platform->hostName());
    std::wstring instance = host + L"._orion._tcp.local";
    std::wstring target = host + L".local";
    std::wstring idVal = widen(g_agent->hostId());
    std::wstring fpVal = widen(g_agent->fingerprint().substr(0, 16));
    PCWSTR keys[] = {L"id", L"fp", L"v"};
    PCWSTR vals[] = {idVal.c_str(), fpVal.c_str(), L"1"};
    g_dnsInstance = DnsServiceConstructInstance(instance.c_str(), target.c_str(), nullptr, nullptr, port, 0, 0, 3, keys, vals);
    if (!g_dnsInstance) return;
    g_dnsReq.Version = DNS_QUERY_REQUEST_VERSION1;
    g_dnsReq.InterfaceIndex = 0;
    g_dnsReq.pServiceInstance = g_dnsInstance;
    g_dnsReq.pRegisterCompletionCallback = [](DWORD status, PVOID, PDNS_SERVICE_INSTANCE inst) {
        if (status != ERROR_SUCCESS) OLOGW("mDNS registration failed: %lu", status);
        if (inst) DnsServiceFreeInstance(inst);
    };
    DWORD rc = DnsServiceRegister(&g_dnsReq, nullptr);
    if (rc != DNS_REQUEST_PENDING) OLOGW("DnsServiceRegister: %lu (manual IP / QR still work)", rc);
}

void unregisterMdns() {
    if (!g_dnsInstance) return;
    DnsServiceDeRegister(&g_dnsReq, nullptr);
    DnsServiceFreeInstance(g_dnsInstance);
    g_dnsInstance = nullptr;
}

// ---------------------------------------------------------------- consent prompt
bool askConsent(const PairingPrompt& p) {
    std::wstring title = L"Orion - allow this iPhone?";
    std::wstring text = L"\"" + widen(p.deviceName) + L"\" (" + widen(p.address) + L") wants to pair with this PC.\n\n" +
                        L"Check that your iPhone shows the same code:\n\n        " + widen(p.sas) +
                        L"\n\nAllow it to view and control this PC, transfer files and use power/display controls?";
    auto prom = std::make_shared<std::promise<int>>();
    auto fut = prom->get_future();
    std::thread([title, text, prom] {
        int r = MessageBoxW(nullptr, text.c_str(), title.c_str(), MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2 | MB_SYSTEMMODAL | MB_SETFOREGROUND | MB_TOPMOST);
        prom->set_value(r);
    }).detach();
    if (fut.wait_for(std::chrono::seconds(60)) != std::future_status::ready) {
        if (HWND box = FindWindowW(L"#32770", title.c_str())) PostMessageW(box, WM_COMMAND, IDNO, 0);
        return false;
    }
    return fut.get() == IDYES;
}

// ---------------------------------------------------------------- pairing window
LRESULT CALLBACK PairProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE:
            SetTimer(h, 1, 1000, nullptr);
            return 0;
        case WM_TIMER: {
            if (!g_agent->pairingWindowOpen() && g_pairStatus.empty()) g_pairStatus = L"Code expired. Close and choose Pair iPhone again.";
            InvalidateRect(h, nullptr, TRUE);
            return 0;
        }
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(h, &ps);
            RECT rc;
            GetClientRect(h, &rc);
            HBRUSH bg = CreateSolidBrush(RGB(11, 15, 22));
            FillRect(dc, &rc, bg);
            DeleteObject(bg);
            SetBkMode(dc, TRANSPARENT);
            HFONT big = CreateFontW(-26, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            HFONT smallFont = CreateFontW(-16, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            HFONT mono = CreateFontW(-28, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Consolas");
            SelectObject(dc, big);
            SetTextColor(dc, RGB(242, 244, 248));
            RECT t{24, 20, rc.right - 24, 60};
            DrawTextW(dc, L"Pair your iPhone", -1, &t, DT_LEFT);
            SelectObject(dc, smallFont);
            SetTextColor(dc, RGB(165, 175, 190));
            RECT t2{24, 58, rc.right - 24, 100};
            DrawTextW(dc, L"Open Orion on your iPhone and scan this code.", -1, &t2, DT_LEFT | DT_WORDBREAK);
            // QR code: white quiet zone + black modules, crisp integer scaling.
            auto qr = qrcodegen::QrCode::encodeText(g_pairInfo.qrUrl.c_str(), qrcodegen::QrCode::Ecc::MEDIUM);
            int n = qr.getSize(), quiet = 4, box = 300;
            int scale = std::max(1, box / (n + 2 * quiet));
            int qsize = scale * (n + 2 * quiet);
            int ox = (rc.right - qsize) / 2, oy = 104;
            RECT qrect{ox, oy, ox + qsize, oy + qsize};
            FillRect(dc, &qrect, (HBRUSH)GetStockObject(WHITE_BRUSH));
            HBRUSH black = (HBRUSH)GetStockObject(BLACK_BRUSH);
            for (int y = 0; y < n; y++)
                for (int x = 0; x < n; x++)
                    if (qr.getModule(x, y)) {
                        RECT m{ox + (x + quiet) * scale, oy + (y + quiet) * scale, ox + (x + quiet + 1) * scale, oy + (y + quiet + 1) * scale};
                        FillRect(dc, &m, black);
                    }
            int y = oy + qsize + 16;
            SetTextColor(dc, RGB(165, 175, 190));
            RECT t3{24, y, rc.right - 24, y + 22};
            DrawTextW(dc, L"No camera? Enter this code and an address manually:", -1, &t3, DT_LEFT);
            SelectObject(dc, mono);
            SetTextColor(dc, RGB(242, 244, 248));
            RECT t4{24, y + 26, rc.right - 24, y + 62};
            DrawTextW(dc, widen(g_pairInfo.manualCode).c_str(), -1, &t4, DT_LEFT);
            SelectObject(dc, smallFont);
            std::wstring addrs;
            for (auto& a : g_pairInfo.addresses) addrs += (addrs.empty() ? L"" : L"   ") + widen(a);
            SetTextColor(dc, RGB(165, 175, 190));
            RECT t5{24, y + 66, rc.right - 24, y + 110};
            DrawTextW(dc, addrs.c_str(), -1, &t5, DT_LEFT | DT_WORDBREAK);
            uint64_t now = monotonicMs();
            int left = g_pairInfo.expiresAtMs > now ? (int)((g_pairInfo.expiresAtMs - now) / 1000) : 0;
            std::wstring status = g_pairStatus.empty() ? L"Code expires in " + std::to_wstring(left) + L" s" : g_pairStatus;
            SetTextColor(dc, g_pairStatus.empty() ? RGB(10, 132, 255) : RGB(48, 209, 88));
            RECT t6{24, y + 112, rc.right - 24, y + 150};
            DrawTextW(dc, status.c_str(), -1, &t6, DT_LEFT | DT_WORDBREAK);
            DeleteObject(big);
            DeleteObject(smallFont);
            DeleteObject(mono);
            EndPaint(h, &ps);
            return 0;
        }
        case WM_DESTROY:
            KillTimer(h, 1);
            if (g_pairStatus.empty()) g_agent->closePairingWindow();
            g_pairWnd = nullptr;
            tellRunningInBackground();
            return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

void showPairing() {
    if (g_pairWnd) {
        ShowWindow(g_pairWnd, SW_RESTORE);
        SetForegroundWindow(g_pairWnd);
        return;
    }
    g_pairInfo = g_agent->openPairingWindow(120);
    g_pairStatus.clear();
    int w = 440, h = 640;
    g_pairWnd = CreateWindowExW(0, L"OrionPair", L"Orion - Pair iPhone", WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                                (GetSystemMetrics(SM_CXSCREEN) - w) / 2, (GetSystemMetrics(SM_CYSCREEN) - h) / 2, w, h, nullptr, nullptr,
                                g_inst, nullptr);
    ShowWindow(g_pairWnd, SW_SHOWNORMAL);
    SetForegroundWindow(g_pairWnd);
}

// ---------------------------------------------------------------- phone hotspot
// The laptop's own Wi-Fi hotspot gives the iPhone a direct, one-hop link (lowest lag, no router,
// no internet needed). PowerShell/WinRT calls take seconds, so they run on a worker thread.
void hotspotRequest(int op /* 0 query, 1 start, 2 stop, 3 offline setup + start */, bool userAction) {
    if (g_hotspotBusy.exchange(true)) return;
    g_hotspotUserAction = userAction;
    g_hotspotBusyText = op == 1 ? L"Starting hotspot..." : op == 2 ? L"Stopping hotspot..." : op == 3 ? L"Setting up offline hotspot (approve the admin prompt)..." : L"";
    if (g_homeWnd) InvalidateRect(g_homeWnd, nullptr, TRUE);
    std::thread([op] {
        HotspotState st;
        if (op == 3) {
            std::string msg;
            if (!loopbackAdapterPresent() && !installLoopbackElevated(&msg)) {
                st.state = "error";
                st.error = "Offline setup didn't finish: " + msg;
                st.needLoopback = true;
                g_loopback = loopbackAdapterPresent();
                PostMessageW(g_main, WM_HOTSPOT, 0, (LPARAM) new HotspotState(st));
                return;
            }
            Sleep(1500);  // Windows needs a moment to create the adapter's network profile
        }
        st = op == 0 ? hotspotQuery() : hotspotSet(op != 2);
        if (op == 3 && !st.on()) {  // the profile can take a few more seconds to appear
            Sleep(4000);
            st = hotspotSet(true);
        }
        g_loopback = loopbackAdapterPresent();
        PostMessageW(g_main, WM_HOTSPOT, 0, (LPARAM) new HotspotState(st));
    }).detach();
}

bool hotspotNeedsOfflineSetup() {
    return !g_hotspot.on() && !g_loopback && (g_hotspot.needLoopback || g_hotspot.state == "noconnection");
}

const wchar_t* hotspotButtonLabel() {
    return g_hotspot.on() ? L"Stop hotspot" : hotspotNeedsOfflineSetup() ? L"Set up offline hotspot" : L"Start hotspot";
}

void onHotspotButton(HWND owner) {
    if (g_hotspot.on()) {
        g_hotspotUserStopped = true;
        return hotspotRequest(2, true);
    }
    g_hotspotUserStopped = false;
    if (!hotspotNeedsOfflineSetup()) return hotspotRequest(1, true);
    int a = MessageBoxW(owner,
                        L"Windows only starts Mobile Hotspot when it has a connection to share, even though the iPhone doesn't need "
                        L"internet.\n\nOrion can add Microsoft's built-in \"KM-TEST Loopback Adapter\" (a virtual network card that "
                        L"is always connected) and share that instead. It's a one-time setup and needs an administrator prompt.\n\n"
                        L"Keep the laptop's Wi-Fi switched on (it doesn't need to be connected to anything).\n\nSet it up now?",
                        L"Offline phone hotspot", MB_YESNO | MB_ICONQUESTION);
    if (a == IDYES) hotspotRequest(3, true);
}

// Checks (off the UI thread) whether Windows treats the current network as Public: then the
// firewall rules for the Private profile don't apply and the iPhone can't reach the PC.
void netCheck() {
    if (g_netCheckBusy.exchange(true)) return;
    std::thread([] {
        auto* pub = new std::vector<std::string>;
        for (auto& n : networkCategories())
            if (n.category == "Public") pub->push_back(n.name);
        g_loopback = loopbackAdapterPresent();
        PostMessageW(g_main, WM_NETCHECK, 0, (LPARAM)pub);
    }).detach();
}

void askMakePrivate(HWND owner) {
    if (g_publicNets.empty()) return;
    std::wstring names;
    for (auto& n : g_publicNets) names += (names.empty() ? L"\"" : L", \"") + widen(n) + L"\"";
    std::wstring q = L"Windows treats " + names + L" as a Public network, so its firewall blocks the iPhone from reaching Orion "
                     L"and the streaming service.\n\nSwitch it to Private? Only do this on a network you trust (home, your own "
                     L"hotspot). You'll see an administrator prompt.";
    if (MessageBoxW(owner, q.c_str(), L"Orion - network is Public", MB_YESNO | MB_ICONWARNING) != IDYES) return;
    std::thread([] {
        makeNetworksPrivate();
        netCheck();
    }).detach();
}

std::wstring hotspotText() {
    if (g_hotspotBusy && !g_hotspotBusyText.empty()) return g_hotspotBusyText;
    const auto& h = g_hotspot;
    if (hotspotNeedsOfflineSetup())
        return L"No connection to share, so Windows won't start the hotspot. Click \"Set up offline hotspot\" once (adds Microsoft's "
               L"KM-TEST Loopback Adapter; needs admin). Keep the laptop's Wi-Fi switched on." +
               (h.error.empty() ? L"" : L"\n" + widen(h.error));
    if (h.state == "noconnection") return L"Unavailable: turn on the laptop's Wi-Fi (it doesn't need internet).";
    if (h.state == "error") return L"Couldn't control the hotspot: " + widen(h.error);
    if (h.state.empty() || h.state == "Unknown") return L"Checking...";
    std::wstring t;
    if (h.on()) {
        std::wstring band = h.band == "FiveGigahertz" ? L"5 GHz" : h.band == "TwoPointFourGigahertz" ? L"2.4 GHz" : h.band == "SixGigahertz" ? L"6 GHz" : L"auto band";
        t = L"On - " + band + L" - " + std::to_wstring(h.clients) + (h.clients == 1 ? L" device" : L" devices") + L"\n";
        t += L"Network: " + widen(h.ssid) + L"\nPassword: " + widen(h.pass) + L"\n";
        t += L"On the iPhone: scan the code with the Camera, or join this network in Settings > Wi-Fi.";
        if (h.source == "loopback") t += L"\nOffline mode (sharing the loopback adapter, no internet).";
    } else if (h.state == "InTransition") {
        t = L"Changing...";
    } else {
        t = L"Off. Turn it on to connect the iPhone straight to this laptop.";
    }
    if (!h.note.empty()) t += L"\n" + widen(h.note);
    return t;
}

std::string wifiQrPayload(const HotspotState& h) {
    auto esc = [](const std::string& v) {
        std::string o;
        for (char c : v) {
            if (c == '\\' || c == ';' || c == ',' || c == ':' || c == '"') o += '\\';
            o += c;
        }
        return o;
    };
    return "WIFI:T:WPA;S:" + esc(h.ssid) + ";P:" + esc(h.pass) + ";;";
}

void drawQr(HDC dc, const std::string& text, int ox, int oy, int box) {
    auto qr = qrcodegen::QrCode::encodeText(text.c_str(), qrcodegen::QrCode::Ecc::MEDIUM);
    int n = qr.getSize(), quiet = 3;
    int scale = std::max(1, box / (n + 2 * quiet));
    int qsize = scale * (n + 2 * quiet);
    RECT qrect{ox, oy, ox + qsize, oy + qsize};
    FillRect(dc, &qrect, (HBRUSH)GetStockObject(WHITE_BRUSH));
    HBRUSH black = (HBRUSH)GetStockObject(BLACK_BRUSH);
    for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++)
            if (qr.getModule(x, y)) {
                RECT m{ox + (x + quiet) * scale, oy + (y + quiet) * scale, ox + (x + quiet + 1) * scale, oy + (y + quiet + 1) * scale};
                FillRect(dc, &m, black);
            }
}

// ---------------------------------------------------------------- home window
// What opens when you start Orion from the Start menu or click the tray icon. Closing or minimizing
// it only hides the window: the agent keeps serving the iPhone in the background.
std::wstring homeText() {
    size_t live = g_agent->liveSessions();
    auto devs = g_agent->trustedDevices();
    bool sunInstalled = false;
    bool sunRunning = sunshineServiceRunning(&sunInstalled);
    std::wstring t;
    t += live > 0 ? L"\x25CF  iPhone connected\n" : L"\x25CB  Waiting for your iPhone\n";
    t += sunRunning ? L"\x25CF  Streaming service running\n"
                    : (sunInstalled ? L"\x25CB  Streaming service (Sunshine) is stopped\n" : L"\x25CB  Streaming service (Sunshine) not installed\n");
    // The cable link, so a "cable not connected" on the iPhone can be explained from the PC side.
    json usb = g_agent->usbStatus();
    if (!usb.value("service", false))
        t += L"\x25CB  iPhone cable: Apple USB service missing (install Apple Devices)\n";
    else if (!usb.value("attached", false))
        t += L"\x25CB  iPhone cable: no iPhone on USB (unlock it and tap Trust)\n";
    else if (!usb.value("ready", false))
        t += L"\x25CB  iPhone cable: iPhone found, waiting for the Orion app to open\n";
    else {
        int mbps = usb.value("speedMbps", 0);
        t += L"\x25CF  iPhone cable: connected" + std::wstring(mbps > 0 && mbps < 1000 ? L" (USB 2)" : mbps >= 1000 ? L" (USB 3)" : L"") + L"\n";
    }
    t += L"\nPaired iPhones:\n";
    if (devs.empty()) t += L"   none yet - click Pair new iPhone\n";
    for (auto& d : devs) t += L"   " + widen(d.name) + L"\n";
    std::wstring addrs;
    for (auto& a : g_platform->localAddresses()) addrs += (addrs.empty() ? L"" : L"   ") + widen(a);
    t += L"\nThis PC: " + widen(g_platform->hostName()) + L"   " + addrs + L"\n";
    return t;
}

std::wstring g_homeText;

LRESULT CALLBACK HomeProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            HFONT ui = CreateFontW(-15, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            g_hotspotBtn = CreateWindowW(L"BUTTON", hotspotButtonLabel(), WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                         24, 452, 180, 36, h, (HMENU)(UINT_PTR)ID_HOTSPOT, g_inst, nullptr);
            g_hotspotAutoChk = CreateWindowW(L"BUTTON", L"Turn on whenever Orion starts", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX, 216, 452,
                                             240, 36, h, (HMENU)(UINT_PTR)ID_HOTSPOT_AUTO, g_inst, nullptr);
            SendMessageW(g_hotspotAutoChk, BM_SETCHECK, hotspotAutoStart() ? BST_CHECKED : BST_UNCHECKED, 0);
            HWND b1 = CreateWindowW(L"BUTTON", L"Pair new iPhone", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON, 24, 504, 180, 36, h,
                                    (HMENU)(UINT_PTR)ID_PAIR, g_inst, nullptr);
            HWND b2 = CreateWindowW(L"BUTTON", L"Open log folder", WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON, 216, 504, 150, 36, h,
                                    (HMENU)(UINT_PTR)ID_LOG, g_inst, nullptr);
            for (HWND c : {g_hotspotBtn, g_hotspotAutoChk, b1, b2}) SendMessageW(c, WM_SETFONT, (WPARAM)ui, TRUE);
            SetPropW(h, L"font", ui);
            g_homeText = homeText();
            SetTimer(h, TIMER_HOME, 2000, nullptr);
            return 0;
        }
        case WM_TIMER: {
            if (!IsWindowVisible(h) || IsIconic(h)) return 0;
            static int ticks = 0;
            if (++ticks % 5 == 0) hotspotRequest(0, false);  // refresh hotspot status every ~10 s
            if (ticks % 15 == 0) netCheck();                  // and the network category every ~30 s
            std::wstring t = homeText();
            if (t != g_homeText) {  // repaint only on change (no flicker)
                g_homeText = t;
                InvalidateRect(h, nullptr, TRUE);
            }
            return 0;
        }
        case WM_COMMAND:
            if (LOWORD(wp) == ID_PAIR) PostMessageW(g_main, WM_SHOW_PAIRING, 0, 0);
            if (LOWORD(wp) == ID_LOG) ShellExecuteW(nullptr, L"open", dataDir().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
            if (LOWORD(wp) == ID_HOTSPOT) onHotspotButton(h);
            if (LOWORD(wp) == ID_HOTSPOT_AUTO) {
                bool on = SendMessageW(g_hotspotAutoChk, BM_GETCHECK, 0, 0) == BST_CHECKED;
                setHotspotAutoStart(on);
                if (on) {
                    g_hotspotUserStopped = false;
                    if (!g_hotspot.on()) hotspotRequest(1, true);
                }
            }
            return 0;
        case WM_LBUTTONUP: {
            POINT pt{(short)LOWORD(lp), (short)HIWORD(lp)};
            if (!g_publicNets.empty() && PtInRect(&g_publicRect, pt)) askMakePrivate(h);
            return 0;
        }
        case WM_SETCURSOR: {
            POINT pt;
            GetCursorPos(&pt);
            ScreenToClient(h, &pt);
            if (!g_publicNets.empty() && PtInRect(&g_publicRect, pt)) {
                SetCursor(LoadCursor(nullptr, IDC_HAND));
                return TRUE;
            }
            break;
        }
        case WM_CTLCOLORBTN:
            return (LRESULT)GetStockObject(NULL_BRUSH);
        case WM_CTLCOLORSTATIC: {  // the checkbox: light text on the dark background
            if (!g_darkBrush) g_darkBrush = CreateSolidBrush(RGB(11, 15, 22));
            SetTextColor((HDC)wp, RGB(220, 224, 232));
            SetBkColor((HDC)wp, RGB(11, 15, 22));
            return (LRESULT)g_darkBrush;
        }
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(h, &ps);
            RECT rc;
            GetClientRect(h, &rc);
            HBRUSH bg = CreateSolidBrush(RGB(11, 15, 22));
            FillRect(dc, &rc, bg);
            DeleteObject(bg);
            SetBkMode(dc, TRANSPARENT);
            HFONT big = CreateFontW(-28, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            HFONT body = CreateFontW(-16, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            HFONT note = CreateFontW(-13, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            DrawIconEx(dc, 24, 22, g_icon, 36, 36, 0, nullptr, DI_NORMAL);
            SelectObject(dc, big);
            SetTextColor(dc, RGB(242, 244, 248));
            RECT t{72, 22, rc.right - 24, 60};
            DrawTextW(dc, L"Orion", -1, &t, DT_LEFT);
            SelectObject(dc, body);
            RECT t1{24, 74, rc.right - 24, 98};
            if (!g_publicNets.empty()) {
                SetTextColor(dc, RGB(255, 159, 10));
                std::wstring w = L"\x26A0  \"" + widen(g_publicNets[0]) + L"\" is a Public network - iPhone may be blocked. Click to fix.";
                DrawTextW(dc, w.c_str(), -1, &t1, DT_LEFT | DT_END_ELLIPSIS | DT_SINGLELINE);
                g_publicRect = t1;
            } else {
                SetTextColor(dc, RGB(48, 209, 88));
                DrawTextW(dc, L"Running in the background", -1, &t1, DT_LEFT);
                g_publicRect = RECT{};
            }
            SetTextColor(dc, RGB(220, 224, 232));
            RECT t2{24, 106, rc.right - 24, 290};
            DrawTextW(dc, g_homeText.c_str(), -1, &t2, DT_LEFT | DT_WORDBREAK);
            // Phone hotspot section
            SetTextColor(dc, RGB(242, 244, 248));
            RECT th{24, 290, rc.right - 24, 314};
            DrawTextW(dc, L"Phone hotspot  (lowest lag, no router or internet)", -1, &th, DT_LEFT);
            SelectObject(dc, note);
            SetTextColor(dc, g_hotspot.on() ? RGB(48, 209, 88) : RGB(165, 175, 190));
            bool qr = g_hotspot.on() && !g_hotspot.ssid.empty() && !g_hotspotBusy;
            RECT ts{24, 318, qr ? rc.right - 170 : rc.right - 24, 446};
            std::wstring hs = hotspotText();
            DrawTextW(dc, hs.c_str(), -1, &ts, DT_LEFT | DT_WORDBREAK);
            if (qr) drawQr(dc, wifiQrPayload(g_hotspot), rc.right - 160, 312, 136);
            SetTextColor(dc, RGB(140, 150, 165));
            RECT t3{24, 552, rc.right - 24, rc.bottom - 8};
            DrawTextW(dc, L"Closing this window keeps Orion running, so your iPhone can connect any time. To stop Orion, right-click "
                          L"the tray icon and choose Quit.",
                      -1, &t3, DT_LEFT | DT_WORDBREAK);
            DeleteObject(big);
            DeleteObject(body);
            DeleteObject(note);
            EndPaint(h, &ps);
            return 0;
        }
        case WM_CLOSE:
            ShowWindow(h, SW_HIDE);  // hide, never quit
            tellRunningInBackground();
            return 0;
        case WM_DESTROY:
            KillTimer(h, TIMER_HOME);
            if (HFONT f = (HFONT)RemovePropW(h, L"font")) DeleteObject(f);
            g_homeWnd = nullptr;
            g_hotspotBtn = g_hotspotAutoChk = nullptr;
            return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

void showHome() {
    if (!g_homeWnd) {
        int w = 500, hgt = 660;
        g_homeWnd = CreateWindowExW(0, L"OrionHome", L"Orion", WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                                    (GetSystemMetrics(SM_CXSCREEN) - w) / 2, (GetSystemMetrics(SM_CYSCREEN) - hgt) / 2, w, hgt, nullptr,
                                    nullptr, g_inst, nullptr);
    }
    g_homeText = homeText();
    hotspotRequest(0, false);
    netCheck();
    InvalidateRect(g_homeWnd, nullptr, TRUE);
    ShowWindow(g_homeWnd, IsIconic(g_homeWnd) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(g_homeWnd);
}

// ---------------------------------------------------------------- tray
void showMenu() {
    HMENU m = CreatePopupMenu();
    std::wstring status = L"Orion running  -  port " + std::to_wstring(g_agent->port()) + L"  -  " +
                          std::to_wstring(g_agent->liveSessions()) + L" connection(s)";
    AppendMenuW(m, MF_STRING | MF_GRAYED, 0, status.c_str());
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING | MF_DEFAULT, ID_OPEN, L"Open Orion");
    AppendMenuW(m, MF_STRING, ID_PAIR, L"Pair iPhone...");
    AppendMenuW(m, MF_STRING | (g_hotspotBusy ? MF_GRAYED : 0), ID_HOTSPOT,
                g_hotspot.on() ? L"Stop phone hotspot" : hotspotNeedsOfflineSetup() ? L"Set up offline phone hotspot..." : L"Start phone hotspot");
    if (!g_publicNets.empty()) AppendMenuW(m, MF_STRING, ID_MAKE_PRIVATE, L"Network is Public - make it Private...");
    HMENU devs = CreatePopupMenu();
    g_menuDevices = g_agent->trustedDevices();
    if (g_menuDevices.empty()) AppendMenuW(devs, MF_STRING | MF_GRAYED, 0, L"No paired devices");
    for (size_t i = 0; i < g_menuDevices.size(); i++)
        AppendMenuW(devs, MF_STRING, ID_REVOKE_BASE + (UINT)i, (L"Revoke \"" + widen(g_menuDevices[i].name) + L"\"").c_str());
    AppendMenuW(m, MF_POPUP, (UINT_PTR)devs, L"Trusted devices");
    AppendMenuW(m, MF_STRING, ID_RESTORE, L"Restore laptop display\tCtrl+Alt+Shift+F12");
    AppendMenuW(m, MF_STRING, ID_LOG, L"Open log folder");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, ID_QUIT, L"Quit Orion");
    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(g_main);
    TrackPopupMenu(m, TPM_RIGHTBUTTON, pt.x, pt.y, 0, g_main, nullptr);
    DestroyMenu(m);
}

LRESULT CALLBACK MainProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    static UINT taskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");
    if (msg == taskbarCreated) {  // Explorer restarted: re-add the icon
        Shell_NotifyIconW(NIM_ADD, &g_nid);
        return 0;
    }
    switch (msg) {
        case WM_TRAY:
            if (LOWORD(lp) == WM_RBUTTONUP || LOWORD(lp) == WM_CONTEXTMENU) showMenu();
            else if (LOWORD(lp) == NIN_BALLOONUSERCLICK && !g_publicNets.empty()) askMakePrivate(nullptr);
            else if (LOWORD(lp) == WM_LBUTTONUP || LOWORD(lp) == WM_LBUTTONDBLCLK) showHome();
            return 0;
        case WM_SHOW_PAIRING:
            showPairing();
            return 0;
        case WM_SHOW_HOME:
            showHome();
            return 0;
        case WM_HOTSPOT: {
            std::unique_ptr<HotspotState> st((HotspotState*)lp);
            bool wasOn = g_hotspot.on();
            {
                std::lock_guard<std::mutex> lk(g_hotspotMu);
                g_hotspot = *st;
            }
            g_hotspotBusy = false;
            g_hotspotBusyText.clear();
            if (g_hotspotBtn) SetWindowTextW(g_hotspotBtn, hotspotButtonLabel());
            if (g_homeWnd) InvalidateRect(g_homeWnd, nullptr, TRUE);
            if (g_hotspotUserAction || g_hotspot.on() != wasOn) {
                if (g_hotspot.on() && !wasOn)
                    balloon(L"Phone hotspot is on", L"On the iPhone, join \"" + widen(g_hotspot.ssid) + L"\" in Settings > Wi-Fi.");
                else if (g_hotspotUserAction && g_hotspot.state == "error")
                    balloon(L"Hotspot problem", widen(g_hotspot.error));
                else if (g_hotspotUserAction && hotspotNeedsOfflineSetup())
                    balloon(L"Hotspot needs a one-time setup", L"No connection to share. Open Orion and click \"Set up offline hotspot\".");
                else if (g_hotspotUserAction && g_hotspot.state == "noconnection")
                    balloon(L"Hotspot unavailable", L"Turn on the laptop's Wi-Fi first (internet isn't needed).");
            }
            g_hotspotUserAction = false;
            return 0;
        }
        case WM_NETCHECK: {
            std::unique_ptr<std::vector<std::string>> pub((std::vector<std::string>*)lp);
            g_netCheckBusy = false;
            bool fresh = !pub->empty() && *pub != g_publicNets;
            g_publicNets = *pub;
            if (fresh) {
                OLOGW("network \"%s\" is Public: firewall rules for Private networks don't apply", g_publicNets[0].c_str());
                balloon(L"Network is set to Public", L"\"" + widen(g_publicNets[0]) + L"\" is Public, so Windows Firewall may block "
                        L"the iPhone. Click here to switch it to Private.");
            }
            if (g_homeWnd) InvalidateRect(g_homeWnd, nullptr, TRUE);
            return 0;
        }
        case WM_TIMER:
            if (wp == TIMER_KEEPAWAKE) {
                // While an iPhone is connected the PC must not fall asleep under it.
                bool live = g_agent && g_agent->liveSessions() > 0;
                if (live) SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
                else SetThreadExecutionState(ES_CONTINUOUS);
                // Wi-Fi low-latency settings only while an iPhone is connected; kept ~1 min after it
                // leaves so a quick reconnect (app switch, Wi-Fi blip) doesn't flip them back and forth.
                static int idleTicks = 0;
                idleTicks = live ? 0 : idleTicks + 1;
                if (live) g_wifi.setStreaming(true);
                else if (idleTicks >= 4) g_wifi.setStreaming(false);
                static int n = 0;
                if (++n % 8 == 0) netCheck();  // ~2 min
                // "Turn on whenever Orion starts": Windows can't start the hotspot before Wi-Fi is up (at
                // sign-in, right after installing) and turns it off by itself at times (sleep, adapter
                // reset). Check every minute and start it again, unless the user stopped it.
                if (n % 4 == 0 && hotspotAutoStart() && !g_hotspotUserStopped && !g_hotspotBusy && !hotspotNeedsOfflineSetup()) {
                    if (!g_hotspot.on()) hotspotRequest(1, false);
                    else if (n % 8 == 0) hotspotRequest(0, false);  // still on? (Windows may have stopped it)
                }
            }
            return 0;
        case WM_PAIR_RESULT: {
            auto* name = (std::string*)lp;
            if (wp) {
                g_pairStatus = L"Paired with " + widen(*name) + L". You can close this window - Orion keeps running.";
                if (g_homeWnd) InvalidateRect(g_homeWnd, nullptr, TRUE);
                balloon(L"iPhone paired", widen(*name) + L" can now connect to this PC.");
            } else {
                g_pairStatus = L"Pairing was declined.";
            }
            delete name;
            if (g_pairWnd) InvalidateRect(g_pairWnd, nullptr, TRUE);
            return 0;
        }
        case WM_HOTKEY:
            if (wp == HOTKEY_RESTORE) {
                g_platform->privacyRestore();
                g_platform->display().rollbackNow();
                balloon(L"Laptop display restored", L"Privacy mode turned off locally.");
            }
            return 0;
        case WM_DISPLAYCHANGE:
            if (g_platform) g_platform->display().onDisplayChange();
            return 0;
        case WM_COMMAND: {
            UINT id = LOWORD(wp);
            if (id == ID_PAIR) showPairing();
            else if (id == ID_OPEN) showHome();
            else if (id == ID_HOTSPOT) onHotspotButton(nullptr);
            else if (id == ID_MAKE_PRIVATE) askMakePrivate(nullptr);
            else if (id == ID_RESTORE) g_platform->privacyRestore();
            else if (id == ID_LOG) ShellExecuteW(nullptr, L"open", dataDir().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
            else if (id == ID_QUIT) DestroyWindow(h);
            else if (id >= ID_REVOKE_BASE && id < ID_REVOKE_BASE + g_menuDevices.size()) {
                auto& d = g_menuDevices[id - ID_REVOKE_BASE];
                std::wstring q = L"Revoke \"" + widen(d.name) + L"\"? It will need to pair again.";
                if (MessageBoxW(h, q.c_str(), L"Orion", MB_YESNO | MB_ICONWARNING) == IDYES) g_agent->revoke(d.fingerprint);
            }
            return 0;
        }
        case WM_ENDSESSION:
        case WM_DESTROY:
            if (msg == WM_DESTROY || wp) g_wifi.restore();  // sign-out/shutdown may never reach the end of wWinMain
            KillTimer(h, TIMER_KEEPAWAKE);
            SetThreadExecutionState(ES_CONTINUOUS);
            if (g_homeWnd) DestroyWindow(g_homeWnd);
            UnregisterHotKey(h, HOTKEY_RESTORE);
            Shell_NotifyIconW(NIM_DELETE, &g_nid);
            if (msg == WM_DESTROY) PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

int handleCli(int argc, wchar_t** argv) {
    std::wstring cmd = argv[1];
    if (cmd == L"--set-sunshine-creds" && argc >= 4) {
        json j{{"user", narrow(argv[2])}, {"pass", narrow(argv[3])}};
        return dpapiSave(dataDir() / L"sunshine.dpapi", j.dump()) ? 0 : 1;
    }
    if (cmd == L"--version") return 0;
    if (cmd == L"--self-test") {  // CI on real Windows: the CPU-accelerated SHA-256 (CNG) gives the right answers
        using namespace orion;
        auto hex = [](const Bytes& b) {
            static const char* d = "0123456789abcdef";
            std::string s;
            for (auto c : b) { s += d[c >> 4]; s += d[c & 15]; }
            return s;
        };
        Bytes abc{'a', 'b', 'c'};
        bool ok = hex(crypto::sha256(abc)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" &&
                  hex(crypto::sha256(Bytes{})) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        Bytes big(5'000'003);
        for (size_t i = 0; i < big.size(); i++) big[i] = (unsigned char)(i * 131 + 7);
        crypto::Sha256 h;
        for (size_t o = 0; o < big.size(); o += 999'983) h.update(big.data() + o, std::min<size_t>(999'983, big.size() - o));
        ok = ok && h.finish() == crypto::sha256(big);
        return ok ? 0 : 7;
    }
    if (cmd == L"--install-vdd" && argc >= 3) {  // run by the installer (elevated): virtual display for privacy mode
        logSetFile(narrow((dataDir() / L"agent.log").wstring()));
        std::string msg;
        std::wstring dir = argv[2];
        unsigned long rc = installRootDevice(dir + L"\\MttVDD.inf", L"Root\\MttVDD", &msg);
        OLOGI("--install-vdd: %lu %s", rc, msg.c_str());
        return rc == 0 ? 0 : 4;
    }
    if (cmd == L"--install-loopback") {  // run elevated by the "Set up offline hotspot" button
        logSetFile(narrow((dataDir() / L"agent.log").wstring()));
        std::string msg;
        unsigned long rc = loopbackAdapterPresent() ? 0 : installLoopbackAdapter(&msg);
        OLOGI("--install-loopback: %lu %s", rc, msg.c_str());
        return rc == 0 ? 0 : 3;
    }
    if (cmd == L"--quit") {
        // Used by the installer/uninstaller: stop the running agent gracefully (restores the display).
        HWND w = FindWindowW(L"OrionAgentMain", nullptr);
        if (!w) return 0;
        DWORD pid = 0;
        GetWindowThreadProcessId(w, &pid);
        HANDLE proc = OpenProcess(SYNCHRONIZE, FALSE, pid);
        PostMessageW(w, WM_COMMAND, ID_QUIT, 0);
        DWORD rc = proc ? WaitForSingleObject(proc, 8000) : WAIT_FAILED;
        if (proc) CloseHandle(proc);
        return rc == WAIT_OBJECT_0 ? 0 : 2;
    }
    return -1;  // not a CLI command
}

}  // namespace

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE, PWSTR, int) {
    g_inst = inst;
    int argc = 0;
    wchar_t** argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argc >= 2) {
        int rc = handleCli(argc, argv);
        if (rc >= 0) return rc;
    }
    // --pair: show the QR code. --background: no window (used at sign-in). No argument (Start menu,
    // desktop shortcut, double-click): show the Orion window.
    std::wstring arg1 = argc >= 2 ? std::wstring(argv[1]) : L"";
    bool showPairOnStart = arg1 == L"--pair";
    bool background = arg1 == L"--background";

    HANDLE single = CreateMutexW(nullptr, TRUE, L"Local\\OrionAgentSingleInstance");
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        // Already running: bring the running Orion forward instead of starting a second copy.
        if (!background) {
            HWND other = nullptr;
            for (int i = 0; i < 50 && !(other = FindWindowW(L"OrionAgentMain", nullptr)); i++) Sleep(100);  // it may still be starting
            if (other) {
                DWORD pid = 0;
                GetWindowThreadProcessId(other, &pid);
                AllowSetForegroundWindow(pid);
                PostMessageW(other, showPairOnStart ? WM_SHOW_PAIRING : WM_SHOW_HOME, 0, 0);
            }
        }
        return 0;
    }
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);

    auto logPath = dataDir() / L"agent.log";
    std::error_code ec;
    if (std::filesystem::exists(logPath, ec) && std::filesystem::file_size(logPath, ec) > 5 * 1024 * 1024)
        std::filesystem::rename(logPath, dataDir() / L"agent.old.log", ec);
    logSetFile(narrow(logPath.wstring()));
    OLOGI("Orion Agent %s starting", ORION_VERSION);

    WNDCLASSW wc{};
    wc.lpfnWndProc = MainProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"OrionAgentMain";
    RegisterClassW(&wc);
    WNDCLASSW pc{};
    pc.lpfnWndProc = PairProc;
    pc.hInstance = inst;
    pc.lpszClassName = L"OrionPair";
    pc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    HICON icon = (HICON)LoadImageW(inst, MAKEINTRESOURCEW(1), IMAGE_ICON, 0, 0, LR_DEFAULTSIZE | LR_SHARED);
    if (!icon) icon = makeIcon();
    g_icon = icon;
    pc.hIcon = icon;
    RegisterClassW(&pc);
    WNDCLASSW hc{};
    hc.lpfnWndProc = HomeProc;
    hc.hInstance = inst;
    hc.lpszClassName = L"OrionHome";
    hc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    hc.hIcon = icon;
    RegisterClassW(&hc);
    // Hidden top-level window (not message-only) so it receives WM_DISPLAYCHANGE broadcasts.
    g_main = CreateWindowExW(WS_EX_TOOLWINDOW, L"OrionAgentMain", L"Orion Agent", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, inst, nullptr);

    g_platform = std::make_unique<WinPlatform>(askConsent, [](bool ok, const std::string& name) {
        PostMessageW(g_main, WM_PAIR_RESULT, ok ? 1 : 0, (LPARAM) new std::string(name));
    });
    g_agent = std::make_unique<Agent>(*g_platform);
    if (!g_agent->start(47900)) {
        MessageBoxW(nullptr, L"Orion Agent could not start (port 47900 in use?). See the log in %LOCALAPPDATA%\\Orion.", L"Orion",
                    MB_ICONERROR);
        return 1;
    }
    registerMdns(g_agent->port());

    g_nid.cbSize = sizeof g_nid;
    g_nid.hWnd = g_main;
    g_nid.uID = 1;
    g_nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    g_nid.uCallbackMessage = WM_TRAY;
    g_nid.hIcon = icon;
    wcsncpy_s(g_nid.szTip, L"Orion - running in the background", _TRUNCATE);
    Shell_NotifyIconW(NIM_ADD, &g_nid);
    if (!RegisterHotKey(g_main, HOTKEY_RESTORE, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_F12))
        OLOGW("could not register Ctrl+Alt+Shift+F12 (in use by another app)");
    SetTimer(g_main, TIMER_KEEPAWAKE, 15000, nullptr);
    g_platform->setHotspotInfo([] {  // read from agent threads: copy under no lock is fine for these PODs
        HotspotState h;
        {
            std::lock_guard<std::mutex> lk(g_hotspotMu);
            h = g_hotspot;
        }
        std::string band = h.band == "FiveGigahertz" ? "5 GHz" : h.band == "TwoPointFourGigahertz" ? "2.4 GHz" : h.band == "SixGigahertz" ? "6 GHz" : "";
        return json{{"on", h.on()}, {"band", band}, {"clients", h.clients}, {"source", h.source}, {"offlineReady", g_loopback.load()}};
    });
    // Low-latency setup, off the UI thread: Wi-Fi power saving off + media streaming mode, and the
    // Sunshine NVENC profile (Sunshine may still be starting at sign-in, so retry for ~2 minutes).
    std::thread([] {
        g_wifi.apply();
        for (int i = 0; i < 12 && !g_quitting; i++) {
            try {
                json r = g_platform->sunshine().applyLowLatencyProfile(g_agent->liveSessions() == 0);
                if (!r.contains("error")) break;
                OLOGD("sunshine profile: %s", r.value("error", "").c_str());
            } catch (const std::exception& e) {
                OLOGD("sunshine profile: %s", e.what());
            }
            for (int k = 0; k < 20 && !g_quitting; k++) Sleep(500);
        }
    }).detach();
    netCheck();
    if (hotspotAutoStart()) hotspotRequest(1, false);
    if (showPairOnStart || (!background && g_agent->trustedDevices().empty())) PostMessageW(g_main, WM_SHOW_PAIRING, 0, 0);
    else if (!background) PostMessageW(g_main, WM_SHOW_HOME, 0, 0);

    MSG m;
    while (GetMessageW(&m, nullptr, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    g_quitting = true;
    unregisterMdns();
    g_wifi.restore();  // power saving back to what it was
    g_agent->stop();  // also restores the laptop display if privacy mode was on
    g_agent.reset();
    g_platform.reset();
    OLOGI("Orion Agent stopped");
    ReleaseMutex(single);
    LocalFree(argv);
    return 0;
}
