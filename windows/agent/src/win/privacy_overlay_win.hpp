// Privacy "black screen": a black, click-through, always-on-top window over the laptop panel that
// Windows leaves OUT of every screen capture (SetWindowDisplayAffinity WDA_EXCLUDEFROMCAPTURE,
// Windows 10 2004+). The person at the laptop sees black; Sunshine still captures the desktop
// underneath, so the iPhone stream, mouse, keyboard, apps and audio carry on unchanged. Used when
// the virtual display isn't installed, or by choice (no display switching at all).
#pragma once
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <string>
#include <thread>

#include "win_common.hpp"

namespace orion::win {

class PrivacyOverlay {
public:
    ~PrivacyOverlay() { hide(); }
    static bool supported();  // Windows 10 2004 (build 19041) or later
    // Covers the monitor whose GDI name is `gdiName` (e.g. \\.\DISPLAY1); empty = primary.
    // Returns an empty string on success, otherwise why it couldn't.
    std::string show(const std::wstring& gdiName);
    void hide();
    bool active() const { return hwnd_.load() != nullptr; }

private:
    void run(std::wstring gdiName);
    std::thread thread_;
    std::atomic<HWND> hwnd_{nullptr};
    std::atomic<DWORD> threadId_{0};
    std::mutex mu_;
    std::condition_variable cv_;
    bool ready_ = false;
    std::string error_;
};

// Laptop panel brightness through WMI (what the brightness keys use). Original value kept on disk
// so a crash never leaves the panel at 0.
void panelBrightnessDown();
void panelBrightnessRestore();

}  // namespace orion::win
