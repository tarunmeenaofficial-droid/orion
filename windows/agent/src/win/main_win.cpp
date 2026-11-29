// Orion Agent for Windows: background process (no window) with a tray icon, the pairing QR
// window and the local consent prompt. Started at logon by the "OrionAgent" scheduled task.
#include "win_common.hpp"  // must precede other Windows headers
#include <shellapi.h>
#include <windns.h>

#include <qrcodegen/qrcodegen.hpp>

#include <atomic>
#include <future>

#include "../core/agent.hpp"
#include "platform_win.hpp"

using namespace orion;
using namespace orion::win;

namespace {

constexpr UINT WM_TRAY = WM_APP + 1;
constexpr UINT WM_SHOW_PAIRING = WM_APP + 2;
constexpr UINT WM_PAIR_RESULT = WM_APP + 3;
constexpr int HOTKEY_RESTORE = 1;
enum : UINT { ID_PAIR = 100, ID_RESTORE, ID_LOG, ID_QUIT, ID_REVOKE_BASE = 1000 };

HINSTANCE g_inst;
HWND g_main = nullptr, g_pairWnd = nullptr;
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
            return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

void showPairing() {
    if (g_pairWnd) {
        SetForegroundWindow(g_pairWnd);
        return;
    }
    g_pairInfo = g_agent->openPairingWindow(120);
    g_pairStatus.clear();
    int w = 440, h = 640;
    g_pairWnd = CreateWindowExW(WS_EX_TOPMOST, L"OrionPair", L"Orion - Pair iPhone", WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU,
                                (GetSystemMetrics(SM_CXSCREEN) - w) / 2, (GetSystemMetrics(SM_CYSCREEN) - h) / 2, w, h, nullptr, nullptr,
                                g_inst, nullptr);
    ShowWindow(g_pairWnd, SW_SHOWNORMAL);
    SetForegroundWindow(g_pairWnd);
}

// ---------------------------------------------------------------- tray
void showMenu() {
    HMENU m = CreatePopupMenu();
    std::wstring status = L"Orion running  -  port " + std::to_wstring(g_agent->port()) + L"  -  " +
                          std::to_wstring(g_agent->liveSessions()) + L" connection(s)";
    AppendMenuW(m, MF_STRING | MF_GRAYED, 0, status.c_str());
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, ID_PAIR, L"Pair iPhone...");
    HMENU devs = CreatePopupMenu();
    g_menuDevices = g_agent->trustedDevices();
    if (g_menuDevices.empty()) AppendMenuW(devs, MF_STRING | MF_GRAYED, 0, L"No paired devices");
    for (size_t i = 0; i < g_menuDevices.size(); i++)
        AppendMenuW(devs, MF_STRING, ID_REVOKE_BASE + (UINT)i, (L"Revoke \"" + widen(g_menuDevices[i].name) + L"\"").c_str());
    AppendMenuW(m, MF_POPUP, (UINT_PTR)devs, L"Trusted devices");
    AppendMenuW(m, MF_STRING, ID_RESTORE, L"Restore laptop display\tCtrl+Alt+Shift+F12");
    AppendMenuW(m, MF_STRING, ID_LOG, L"Open log folder");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, ID_QUIT, L"Quit Orion Agent");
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
            else if (LOWORD(lp) == WM_LBUTTONDBLCLK) showPairing();
            return 0;
        case WM_SHOW_PAIRING:
            showPairing();
            return 0;
        case WM_PAIR_RESULT: {
            auto* name = (std::string*)lp;
            if (wp) {
                g_pairStatus = L"Paired with " + widen(*name) + L". You can close this window.";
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
    bool showPairOnStart = argc >= 2 && std::wstring(argv[1]) == L"--pair";

    HANDLE single = CreateMutexW(nullptr, TRUE, L"Local\\OrionAgentSingleInstance");
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        if (showPairOnStart)
            if (HWND other = FindWindowW(L"OrionAgentMain", nullptr)) PostMessageW(other, WM_SHOW_PAIRING, 0, 0);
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
    HICON icon = makeIcon();
    pc.hIcon = icon;
    RegisterClassW(&pc);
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
    wcsncpy_s(g_nid.szTip, L"Orion Agent", _TRUNCATE);
    Shell_NotifyIconW(NIM_ADD, &g_nid);
    if (!RegisterHotKey(g_main, HOTKEY_RESTORE, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_F12))
        OLOGW("could not register Ctrl+Alt+Shift+F12 (in use by another app)");
    if (showPairOnStart) PostMessageW(g_main, WM_SHOW_PAIRING, 0, 0);

    MSG m;
    while (GetMessageW(&m, nullptr, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    unregisterMdns();
    g_agent->stop();  // also restores the laptop display if privacy mode was on
    g_agent.reset();
    g_platform.reset();
    OLOGI("Orion Agent stopped");
    ReleaseMutex(single);
    LocalFree(argv);
    return 0;
}
