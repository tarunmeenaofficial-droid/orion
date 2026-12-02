#include "win_common.hpp"  // must precede other Windows headers
#include "privacy_overlay_win.hpp"

#include <filesystem>
#include <cstdlib>
#include <fstream>

#include "../core/util.hpp"
#include "hotspot_win.hpp"

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

namespace orion::win {

namespace {

constexpr UINT_PTR kTopmostTimer = 1;

LRESULT CALLBACK overlayProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_TIMER:
            // Notifications and other topmost windows can pop up above us: stay on top.
            SetWindowPos(h, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
            return 0;
        case WM_ERASEBKGND: {
            RECT rc;
            GetClientRect(h, &rc);
            FillRect((HDC)wp, &rc, (HBRUSH)GetStockObject(BLACK_BRUSH));
            return 1;
        }
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_CLOSE:
            return 0;  // only hide() closes it
        default:
            return DefWindowProcW(h, msg, wp, lp);
    }
}

struct MonitorFind {
    std::wstring name;
    RECT rect{};
    bool found = false;
};

BOOL CALLBACK findMonitor(HMONITOR m, HDC, LPRECT, LPARAM lp) {
    auto* f = reinterpret_cast<MonitorFind*>(lp);
    MONITORINFOEXW mi{};
    mi.cbSize = sizeof mi;
    if (!GetMonitorInfoW(m, &mi)) return TRUE;
    bool primary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0;
    if ((f->name.empty() && primary) || (!f->name.empty() && f->name == mi.szDevice)) {
        f->rect = mi.rcMonitor;
        f->found = true;
        return FALSE;
    }
    return TRUE;
}

std::filesystem::path brightnessFile() { return dataDir() / L"privacy-brightness.txt"; }

}  // namespace

bool PrivacyOverlay::supported() {
    using RtlGetVersionFn = LONG(WINAPI*)(PRTL_OSVERSIONINFOW);
    auto fn = (RtlGetVersionFn)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetVersion");
    RTL_OSVERSIONINFOW v{};
    v.dwOSVersionInfoSize = sizeof v;
    return fn && fn(&v) == 0 && (v.dwMajorVersion > 10 || (v.dwMajorVersion == 10 && v.dwBuildNumber >= 19041));
}

std::string PrivacyOverlay::show(const std::wstring& gdiName) {
    if (active()) return {};
    if (!supported()) return "needs Windows 10 version 2004 or newer";
    if (thread_.joinable()) thread_.join();
    {
        std::lock_guard<std::mutex> lk(mu_);
        ready_ = false;
        error_.clear();
    }
    thread_ = std::thread([this, gdiName] { run(gdiName); });
    std::unique_lock<std::mutex> lk(mu_);
    if (!cv_.wait_for(lk, std::chrono::seconds(5), [this] { return ready_; })) return "the black screen did not appear in time";
    return error_;
}

void PrivacyOverlay::run(std::wstring gdiName) {
    threadId_ = GetCurrentThreadId();
    auto done = [this](const std::string& err) {
        std::lock_guard<std::mutex> lk(mu_);
        error_ = err;
        ready_ = true;
        cv_.notify_all();
    };
    static const wchar_t* kClass = L"OrionPrivacyOverlay";
    WNDCLASSEXW wc{sizeof wc};
    wc.lpfnWndProc = overlayProc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = kClass;
    wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    wc.hCursor = nullptr;
    RegisterClassExW(&wc);  // fails harmlessly if already registered

    MonitorFind f;
    f.name = gdiName;
    EnumDisplayMonitors(nullptr, nullptr, findMonitor, (LPARAM)&f);
    if (!f.found) {
        f.name.clear();
        EnumDisplayMonitors(nullptr, nullptr, findMonitor, (LPARAM)&f);
    }
    if (!f.found) return done("no monitor to cover");
    // Click-through (WS_EX_TRANSPARENT + layered), never takes focus, not in Alt+Tab or the taskbar.
    HWND h = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE, kClass,
                             L"Orion privacy", WS_POPUP, f.rect.left, f.rect.top, f.rect.right - f.rect.left,
                             f.rect.bottom - f.rect.top, nullptr, nullptr, wc.hInstance, nullptr);
    if (!h) return done("could not create the black screen: " + lastErrorText(GetLastError()));
    SetLayeredWindowAttributes(h, 0, 255, LWA_ALPHA);
    // The essential part: leave this window out of every capture (Desktop Duplication included), so
    // the stream keeps showing the desktop. Without it the iPhone would see black too: refuse.
    if (!SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE)) {
        std::string why = lastErrorText(GetLastError());
        DestroyWindow(h);
        return done("Windows refused to keep the black screen out of the stream (" + why + ")");
    }
    ShowWindow(h, SW_SHOWNOACTIVATE);
    SetWindowPos(h, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    SetTimer(h, kTopmostTimer, 500, nullptr);
    hwnd_ = h;
    done("");
    MSG m;
    while (GetMessageW(&m, nullptr, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    KillTimer(h, kTopmostTimer);
    DestroyWindow(h);
    hwnd_ = nullptr;
}

void PrivacyOverlay::hide() {
    DWORD tid = threadId_.exchange(0);
    if (tid) PostThreadMessageW(tid, WM_QUIT, 0, 0);
    if (thread_.joinable()) thread_.join();
    hwnd_ = nullptr;
}

void panelBrightnessDown() {
    std::error_code ec;
    if (!std::filesystem::exists(brightnessFile(), ec)) {
        std::string cur = runPowerShellScript(
            "try { (Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightness -ErrorAction Stop | "
            "Select-Object -First 1).CurrentBrightness } catch { '' }",
            15000);
        int v = std::atoi(cur.c_str());
        if (cur.find_first_of("0123456789") == std::string::npos) return;  // panel has no WMI brightness control
        std::ofstream(brightnessFile()) << v;
    }
    runPowerShellScript("Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction SilentlyContinue | "
                        "ForEach-Object { Invoke-CimMethod -InputObject $_ -MethodName WmiSetBrightness -Arguments @{Timeout=0; Brightness=0} } | Out-Null",
                        15000);
    OLOGI("privacy: laptop panel brightness -> 0");
}

void panelBrightnessRestore() {
    std::error_code ec;
    std::ifstream in(brightnessFile());
    if (!in) return;
    int v = -1;
    in >> v;
    in.close();
    if (v >= 0 && v <= 100) {
        runPowerShellScript("Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction SilentlyContinue | "
                            "ForEach-Object { Invoke-CimMethod -InputObject $_ -MethodName WmiSetBrightness -Arguments @{Timeout=0; Brightness=" +
                                std::to_string(v) + "} } | Out-Null",
                            15000);
        OLOGI("privacy: laptop panel brightness restored to %d", v);
    }
    std::filesystem::remove(brightnessFile(), ec);
}

}  // namespace orion::win
