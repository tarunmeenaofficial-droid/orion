#include "win_common.hpp"  // must precede other Windows headers
#include "hotspot_win.hpp"

#include <fstream>
#include <sstream>

#include "../core/util.hpp"

namespace orion::win {

namespace {

// WinRT's NetworkOperatorTetheringManager is driven from Windows PowerShell 5.1 (built into every
// Windows 10/11), which keeps the agent free of C++/WinRT build dependencies.
const char* kPrelude = R"PS(
$ErrorActionPreference = 'Stop'
try {
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$m = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 }
$opT = $m | Where-Object { $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
$actT = $m | Where-Object { $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction' } | Select-Object -First 1
function AwaitOp($op, [Type]$t) { $k = $opT.MakeGenericMethod($t).Invoke($null, @($op)); $k.Wait(-1) | Out-Null; $k.Result }
function AwaitAct($a) { $k = $actT.Invoke($null, @($a)); $k.Wait(-1) | Out-Null }
$NI = [Windows.Networking.Connectivity.NetworkInformation,Windows.Networking.Connectivity,ContentType=WindowsRuntime]
$TM = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]
$BAND = [Windows.Networking.NetworkOperators.TetheringWiFiBand,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]
$RES = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]
# Windows only starts Mobile Hotspot when it can "share" some connection. Order of preference:
#   1. the internet connection, if there is one;
#   2. the Microsoft KM-TEST Loopback Adapter (always "connected", no internet): the offline setup;
#   3. any other connection that has at least local connectivity.
$src = 'internet'
$p = $NI::GetInternetConnectionProfile()
if (-not $p) {
  $loop = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription -like '*KM-TEST*' } |
            ForEach-Object { $_.InterfaceGuid.Trim('{}').ToLower() })
  if ($loop.Count) {
    $src = 'loopback'
    $p = $NI::GetConnectionProfiles() | Where-Object { $_.NetworkAdapter -and ($loop -contains $_.NetworkAdapter.NetworkAdapterId.ToString().ToLower()) } | Select-Object -First 1
  }
  if (-not $p) {
    $src = 'local'
    $p = $NI::GetConnectionProfiles() | Where-Object { $_.NetworkAdapter -and $_.GetNetworkConnectivityLevel() -ne 'None' } | Select-Object -First 1
  }
}
if (-not $p) { 'state=noconnection'; 'needloopback=1'; exit 0 }
"source=$src"
$tm = $TM::CreateFromConnectionProfile($p)
$cfg = $tm.GetCurrentAccessPointConfiguration()
)PS";

const char* kStart = R"PS(
$set5 = $false
if ($tm.TetheringOperationalState -ne 'On') {
  try {
    if ($cfg.IsBandSupported($BAND::FiveGigahertz)) { $cfg.Band = $BAND::FiveGigahertz; AwaitAct ($tm.ConfigureAccessPointAsync($cfg)); $set5 = $true }
    else { 'note=This Wi-Fi card cannot host on 5 GHz; using 2.4 GHz.' }
  } catch { 'note=5 GHz setting unavailable on this Windows version.' }
  try { AwaitAct ($TM::DisableNoConnectionsTimeoutAsync()) } catch {}
  $r = AwaitOp ($tm.StartTetheringAsync()) $RES
  if ($r.Status -ne 'Success' -and $set5) {
    # 5 GHz can be refused (e.g. the laptop's own Wi-Fi is on 2.4 GHz): retry on automatic band.
    $cfg.Band = $BAND::Auto; AwaitAct ($tm.ConfigureAccessPointAsync($cfg))
    $r = AwaitOp ($tm.StartTetheringAsync()) $RES
    'note=5 GHz was refused by the Wi-Fi card; the hotspot runs on its automatic band.'
  }
  "result=$($r.Status) $($r.AdditionalErrorMessage)"
  # Refused while sharing a non-internet connection: the loopback adapter is the reliable fix.
  if ($r.Status -ne 'Success' -and $src -eq 'local') { 'needloopback=1' }
  Start-Sleep -Milliseconds 700
  $cfg = $tm.GetCurrentAccessPointConfiguration()
}
)PS";

const char* kStop = R"PS(
if ($tm.TetheringOperationalState -eq 'On') { $r = AwaitOp ($tm.StopTetheringAsync()) $RES; "result=$($r.Status)" }
)PS";

const char* kReport = R"PS(
"state=$($tm.TetheringOperationalState)"
"ssid=$($cfg.Ssid)"
"pass=$($cfg.Passphrase)"
try { "band=$($cfg.Band)" } catch {}
"clients=$($tm.ClientCount)"
} catch { "state=error"; "error=$($_.Exception.Message -replace '[\r\n]+',' ')" }
)PS";

std::string base64(const std::string& in) {
    static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string o;
    size_t i = 0;
    for (; i + 2 < in.size(); i += 3) {
        uint32_t v = ((uint8_t)in[i] << 16) | ((uint8_t)in[i + 1] << 8) | (uint8_t)in[i + 2];
        o += t[v >> 18 & 63]; o += t[v >> 12 & 63]; o += t[v >> 6 & 63]; o += t[v & 63];
    }
    if (in.size() - i == 1) {
        uint32_t v = (uint8_t)in[i] << 16;
        o += t[v >> 18 & 63]; o += t[v >> 12 & 63]; o += "==";
    } else if (in.size() - i == 2) {
        uint32_t v = ((uint8_t)in[i] << 16) | ((uint8_t)in[i + 1] << 8);
        o += t[v >> 18 & 63]; o += t[v >> 12 & 63]; o += t[v >> 6 & 63]; o += '=';
    }
    return o;
}

// Runs a hidden process and returns its standard output (empty on failure or timeout).
std::string runCapture(const std::wstring& cmdLine, DWORD timeoutMs) {
    SECURITY_ATTRIBUTES sa{sizeof sa, nullptr, TRUE};
    HANDLE rd = nullptr, wr = nullptr;
    if (!CreatePipe(&rd, &wr, &sa, 0)) return {};
    SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0);
    STARTUPINFOW si{};
    si.cb = sizeof si;
    si.dwFlags = STARTF_USESHOWWINDOW | STARTF_USESTDHANDLES;
    si.wShowWindow = SW_HIDE;
    si.hStdOutput = wr;
    si.hStdError = wr;
    si.hStdInput = nullptr;
    PROCESS_INFORMATION pi{};
    std::wstring cmd = cmdLine;
    BOOL ok = CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi);
    CloseHandle(wr);
    if (!ok) {
        CloseHandle(rd);
        return {};
    }
    std::string out;
    char buf[4096];
    uint64_t deadline = monotonicMs() + timeoutMs;
    for (;;) {
        DWORD avail = 0;
        if (PeekNamedPipe(rd, nullptr, 0, nullptr, &avail, nullptr) && avail > 0) {
            DWORD n = 0;
            if (!ReadFile(rd, buf, (DWORD)std::min<size_t>(sizeof buf, avail), &n, nullptr) || n == 0) break;
            out.append(buf, n);
            continue;
        }
        if (WaitForSingleObject(pi.hProcess, 50) == WAIT_OBJECT_0) {
            DWORD n = 0;
            while (PeekNamedPipe(rd, nullptr, 0, nullptr, &avail, nullptr) && avail > 0 &&
                   ReadFile(rd, buf, (DWORD)std::min<size_t>(sizeof buf, avail), &n, nullptr) && n > 0)
                out.append(buf, n);
            break;
        }
        if (monotonicMs() > deadline) {
            TerminateProcess(pi.hProcess, 1);
            break;
        }
    }
    CloseHandle(rd);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return out;
}

HotspotState run(const char* action) {
    std::string script = std::string(kPrelude) + action + kReport;
    std::wstring w = widen(script);
    std::string utf16(reinterpret_cast<const char*>(w.data()), w.size() * sizeof(wchar_t));
    std::wstring cmd = L"powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + widen(base64(utf16));
    std::string out = runCapture(cmd, 45000);
    HotspotState s;
    s.state = "Unknown";
    std::istringstream in(out);
    std::string line;
    while (std::getline(in, line)) {
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) line.pop_back();
        auto eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = line.substr(0, eq), v = line.substr(eq + 1);
        if (k == "state") s.state = v;
        else if (k == "ssid") s.ssid = v;
        else if (k == "pass") s.pass = v;
        else if (k == "band") s.band = v;
        else if (k == "clients") s.clients = std::atoi(v.c_str());
        else if (k == "error") s.error = v;
        else if (k == "note") s.note = v;
        else if (k == "result") s.result = v;
        else if (k == "source") s.source = v;
        else if (k == "needloopback") s.needLoopback = v == "1";
    }
    if (out.empty()) {
        s.state = "error";
        s.error = "PowerShell did not answer";
    }
    static std::string lastState;
    if (*action || !s.error.empty() || s.state != lastState)
        OLOGI("hotspot: state=%s band=%s clients=%d result=%s note=%s error=%s", s.state.c_str(), s.band.c_str(), s.clients,
          s.result.c_str(), s.note.c_str(), s.error.c_str());
    lastState = s.state;
    return s;
}

}  // namespace

HotspotState hotspotQuery() { return run(""); }
HotspotState hotspotSet(bool on) { return run(on ? kStart : kStop); }

bool hotspotAutoStart() {
    std::ifstream f(dataDir() / L"hotspot-autostart");
    return f.good();
}

void setHotspotAutoStart(bool on) {
    auto p = dataDir() / L"hotspot-autostart";
    std::error_code ec;
    if (on) std::ofstream(p) << "1";
    else std::filesystem::remove(p, ec);
}

std::string runPowerShellScript(const std::string& script, unsigned long timeoutMs) {
    std::wstring w = widen(script);
    std::string utf16(reinterpret_cast<const char*>(w.data()), w.size() * sizeof(wchar_t));
    return runCapture(L"powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + widen(base64(utf16)),
                      timeoutMs);
}

}  // namespace orion::win
