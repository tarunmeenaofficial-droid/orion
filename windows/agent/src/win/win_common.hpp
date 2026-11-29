// Shared Windows helpers for the Orion Agent.
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <windows.h>
#include <objbase.h>

#include <filesystem>
#include <string>

namespace orion::win {

std::wstring widen(const std::string& s);
std::string narrow(const std::wstring& s);
std::string lastErrorText(DWORD err = GetLastError());
std::filesystem::path dataDir();  // %LOCALAPPDATA%\Orion (created)

// Runs a console program hidden and returns its exit code (or -1).
int runHidden(const std::wstring& cmdLine, DWORD timeoutMs = 15000);

struct ComInit {
    HRESULT hr;
    ComInit() { hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED); }
    ~ComInit() {
        if (SUCCEEDED(hr)) CoUninitialize();
    }
};

template <class T>
struct ComPtr {
    T* p = nullptr;
    ComPtr() = default;
    ComPtr(const ComPtr&) = delete;
    ComPtr& operator=(const ComPtr&) = delete;
    ~ComPtr() {
        if (p) p->Release();
    }
    T** operator&() { return &p; }
    T* operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};

}  // namespace orion::win
