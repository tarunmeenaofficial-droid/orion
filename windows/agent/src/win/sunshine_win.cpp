#include "win_common.hpp"  // must precede other Windows headers
#include "sunshine_win.hpp"

#include <winhttp.h>

#include <thread>

#include "../core/util.hpp"

namespace orion::win {

static std::string b64(const std::string& in) {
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

bool sunshineServiceRunning(bool* installed) {
    if (installed) *installed = false;
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) return false;
    SC_HANDLE svc = OpenServiceW(scm, L"SunshineService", SERVICE_QUERY_STATUS);
    bool running = false;
    if (svc) {
        if (installed) *installed = true;
        SERVICE_STATUS st{};
        if (QueryServiceStatus(svc, &st)) running = st.dwCurrentState == SERVICE_RUNNING;
        CloseServiceHandle(svc);
    }
    CloseServiceHandle(scm);
    return running;
}

SunshineClient::Resp SunshineClient::request(const wchar_t* method, const std::wstring& path, const std::string& body,
                                             const std::string& csrf) {
    Resp r;
    std::string user, pass;
    if (!creds_ || !creds_(user, pass)) {
        r.status = -2;
        return r;
    }
    HINTERNET s = WinHttpOpen(L"OrionAgent/1.0", WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!s) return r;
    WinHttpSetTimeouts(s, 3000, 3000, 5000, 10000);
    HINTERNET c = WinHttpConnect(s, L"127.0.0.1", 47990, 0);
    HINTERNET q = c ? WinHttpOpenRequest(c, method, path.c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES,
                                         WINHTTP_FLAG_SECURE)
                    : nullptr;
    if (q) {
        // Sunshine uses a self-signed certificate. We only ever talk to 127.0.0.1, so the
        // channel cannot leave the machine; skip CA/name validation for this host only.
        DWORD flags = SECURITY_FLAG_IGNORE_UNKNOWN_CA | SECURITY_FLAG_IGNORE_CERT_CN_INVALID | SECURITY_FLAG_IGNORE_CERT_DATE_INVALID;
        WinHttpSetOption(q, WINHTTP_OPTION_SECURITY_FLAGS, &flags, sizeof flags);
        std::wstring headers = L"Authorization: Basic " + widen(b64(user + ":" + pass)) + L"\r\nContent-Type: application/json\r\n";
        if (!csrf.empty()) headers += L"X-CSRF-Token: " + widen(csrf) + L"\r\n";
        if (WinHttpSendRequest(q, headers.c_str(), (DWORD)-1L, (LPVOID)(body.empty() ? nullptr : body.data()), (DWORD)body.size(),
                               (DWORD)body.size(), 0) &&
            WinHttpReceiveResponse(q, nullptr)) {
            DWORD code = 0, sz = sizeof code;
            WinHttpQueryHeaders(q, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &code, &sz,
                                WINHTTP_NO_HEADER_INDEX);
            r.status = (int)code;
            DWORD avail = 0;
            while (WinHttpQueryDataAvailable(q, &avail) && avail > 0 && r.body.size() < (1 << 20)) {
                std::string chunk(avail, '\0');
                DWORD read = 0;
                if (!WinHttpReadData(q, chunk.data(), avail, &read) || read == 0) break;
                r.body.append(chunk.data(), read);
            }
        }
        WinHttpCloseHandle(q);
    }
    if (c) WinHttpCloseHandle(c);
    WinHttpCloseHandle(s);
    return r;
}

std::string SunshineClient::csrfToken() {
    Resp r = request(L"GET", L"/api/csrf-token");
    if (r.status != 200) return {};  // older Sunshine without CSRF protection
    json j = json::parse(r.body, nullptr, false);
    return j.is_object() ? j.value("csrf_token", "") : "";
}

json SunshineClient::info() {
    bool installed = false;
    bool running = sunshineServiceRunning(&installed);
    json j{{"installed", installed}, {"running", running}, {"httpsPort", 47984}};
    if (running) {
        Resp r = request(L"GET", L"/api/config");
        json cfg = json::parse(r.body, nullptr, false);
        if (r.status == 200 && cfg.is_object()) {
            j["version"] = cfg.value("version", "");
            j["encoder"] = cfg.value("encoder", "auto");
            j["apiReachable"] = true;
        } else {
            j["apiReachable"] = false;
            j["apiStatus"] = r.status;
        }
    }
    return j;
}

// Sunshine only accepts a PIN while the phone's /pair?phrase=getservercert request is waiting, and the
// phone sends that request a moment *after* it receives pair.ok. So keep offering the PIN until Sunshine
// confirms it (status true) instead of firing once and hoping the timing works out.
static bool pinAccepted(int status, const std::string& body) {
    if (status != 200) return false;
    json j = json::parse(body, nullptr, false);
    if (!j.is_object() || !j.contains("status")) return false;
    const json& st = j["status"];
    return st.is_boolean() ? st.get<bool>() : st.is_string() && st.get<std::string>() == "true";
}

void SunshineClient::approvePairingAsync(const std::string& deviceName, const std::string& pin) {
    std::thread([this, deviceName, pin] {
        uint64_t deadline = monotonicMs() + 90000;
        int lastStatus = 0;
        while (monotonicMs() < deadline) {
            json body{{"pin", pin}, {"name", deviceName}};
            // Newer Sunshine lists pending pairings; target ours explicitly when it does.
            Resp list = request(L"GET", L"/api/pin");
            json lj = json::parse(list.body, nullptr, false);
            if (list.status == 200 && lj.is_object())
                for (auto& pp : lj.value("pairings", json::array()))
                    if (pp.is_object() && pp.value("name", "") == deviceName) body["pairing_id"] = pp.value("id", "");
            Resp p = request(L"POST", L"/api/pin", body.dump(), csrfToken());
            lastStatus = p.status;
            if (pinAccepted(p.status, p.body)) {
                OLOGI("sunshine accepted pairing PIN for '%s'", deviceName.c_str());
                return;
            }
            if (p.status == 401 || p.status == -2) {
                OLOGE("sunshine PIN submit not authorized (HTTP %d) - re-run install.ps1 to repair Sunshine credentials", p.status);
                return;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(600));
        }
        OLOGW("sunshine did not accept the pairing PIN for '%s' within 90 s (last HTTP %d)", deviceName.c_str(), lastStatus);
    }).detach();
}

bool SunshineClient::unpair(const std::string& deviceName) {
    Resp r = request(L"GET", L"/api/clients/list");
    json j = json::parse(r.body, nullptr, false);
    if (r.status != 200 || !j.is_object()) return false;
    bool ok = false;
    for (auto& c : j.value("named_certs", j.value("clients", json::array()))) {
        if (c.value("name", "") != deviceName) continue;
        Resp u = request(L"POST", L"/api/clients/unpair", json{{"uuid", c.value("uuid", "")}}.dump(), csrfToken());
        ok = ok || u.status == 200;
    }
    return ok;
}

json SunshineClient::setEncoder(const std::string& encoder) {
    std::string val = encoder == "auto" ? "" : encoder;
    if (!val.empty() && val != "quicksync" && val != "nvenc") throw ApiError("invalid", "encoder must be auto, quicksync or nvenc");
    Resp r = request(L"GET", L"/api/config");
    json cfg = json::parse(r.body, nullptr, false);
    if (r.status != 200 || !cfg.is_object()) throw ApiError("unsupported", "Sunshine API not reachable");
    // POST /api/config replaces the whole file, so send back every existing key.
    json out = json::object();
    for (auto& [k, v] : cfg.items())
        if (k != "status" && k != "platform" && k != "version" && v.is_string()) out[k] = v;
    out["encoder"] = val;
    Resp w = request(L"POST", L"/api/config", out.dump(), csrfToken());
    if (w.status != 200) throw ApiError("io", "Sunshine refused the change (HTTP " + std::to_string(w.status) + ")");
    return json{{"encoder", encoder}, {"appliesTo", "next stream"}};
}

// Sunshine's NVENC path already uses ultra-low-latency tuning, CBR, no B-frames
// (frameIntervalP = 1), no lookahead and zero reorder delay. These keys set the rest:
//   nvenc_preset 1        -> P1, fastest preset (lowest encode latency)
//   nvenc_twopass off     -> no extra analysis pass
//   nvenc_vbv_increase 0  -> VBV = exactly one frame of bits (no burst buffering)
//   nvenc_spatial_aq off  -> skips AQ analysis (a little faster)
//   latency_over_power    -> keep GPU clocks up while streaming
//   realtime_hags         -> realtime GPU scheduling priority with HAGS
// Intra-refresh is requested by the iPhone per stream (CAPABILITY_INTRA_REFRESH). The encoder stays
// on "auto" so Sunshine falls back to Quick Sync if NVENC can't see the laptop panel (hybrid GPUs).
const std::vector<std::pair<std::string, std::string>>& SunshineClient::lowLatencyProfile() {
    static const std::vector<std::pair<std::string, std::string>> p = {
        {"nvenc_preset", "1"},           {"nvenc_twopass", "disabled"},          {"nvenc_vbv_increase", "0"},
        {"nvenc_spatial_aq", "disabled"}, {"nvenc_latency_over_power", "enabled"}, {"nvenc_realtime_hags", "enabled"},
    };
    return p;
}

json SunshineClient::applyLowLatencyProfile(bool restartIfIdle) {
    Resp r = request(L"GET", L"/api/config");
    json cfg = json::parse(r.body, nullptr, false);
    if (r.status != 200 || !cfg.is_object()) return json{{"changed", false}, {"error", "Sunshine API not reachable"}};
    json out = json::object();
    for (auto& [k, v] : cfg.items())
        if (k != "status" && k != "platform" && k != "version" && v.is_string()) out[k] = v;
    bool changed = false;
    json applied = json::object();
    for (auto& [k, v] : lowLatencyProfile()) {
        applied[k] = v;
        if (!out.contains(k) || out[k] != v) {
            out[k] = v;
            changed = true;
        }
    }
    if (!changed) return json{{"changed", false}, {"applied", applied}};
    Resp w = request(L"POST", L"/api/config", out.dump(), csrfToken());
    if (w.status != 200) return json{{"changed", false}, {"error", "Sunshine refused the config (HTTP " + std::to_string(w.status) + ")"}};
    bool restarted = false;
    if (restartIfIdle) {
        Resp rr = request(L"POST", L"/api/restart", "", csrfToken());
        restarted = rr.status == 200 || rr.status == 0;  // Sunshine may drop the connection while restarting
    }
    OLOGI("sunshine: low-latency NVENC profile written%s", restarted ? " (Sunshine restarted)" : " (applies after Sunshine restarts)");
    return json{{"changed", true}, {"restarted", restarted}, {"applied", applied}};
}

}  // namespace orion::win
