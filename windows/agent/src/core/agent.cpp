#include "agent.hpp"

#include <algorithm>
#include <cstdlib>
#include <cctype>

#include "paths.hpp"

namespace orion {

static constexpr size_t kMaxClipboard = 1u << 20;

// Strict UTF-8 check (no overlongs, surrogates or code points past U+10FFFF).
static bool validUtf8(const std::string& s) {
    const unsigned char* p = reinterpret_cast<const unsigned char*>(s.data());
    size_t i = 0, n = s.size();
    while (i < n) {
        unsigned c = p[i];
        size_t len = c < 0x80 ? 1 : (c >> 5) == 0x6 ? 2 : (c >> 4) == 0xE ? 3 : (c >> 3) == 0x1E ? 4 : 0;
        if (!len || i + len > n) return false;
        uint32_t cp = len == 1 ? c : len == 2 ? (c & 0x1F) : len == 3 ? (c & 0x0F) : (c & 0x07);
        for (size_t k = 1; k < len; k++) {
            if ((p[i + k] & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (p[i + k] & 0x3F);
        }
        if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000) || cp > 0x10FFFF ||
            (cp >= 0xD800 && cp <= 0xDFFF))
            return false;
        i += len;
    }
    return true;
}

static const char* kCrockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
static const std::set<std::string> kAllPerms = {"input", "files", "power", "display"};

static std::string urlEncode(const std::string& s) {
    std::string o;
    for (unsigned char c : s) {
        if (std::isalnum(c) || c == '-' || c == '_' || c == '.' || c == '~') o.push_back((char)c);
        else {
            char b[4];
            snprintf(b, sizeof b, "%%%02X", c);
            o += b;
        }
    }
    return o;
}

static std::string normalizeManual(const std::string& in) {
    std::string o;
    for (char c : in) {
        if (c == '-' || c == ' ') continue;
        c = (char)std::toupper((unsigned char)c);
        if (c == 'O') c = '0';
        if (c == 'I' || c == 'L') c = '1';
        o.push_back(c);
    }
    return o;
}

Agent::Agent(Platform& p)
    : p_(p),
      segs_([this](const std::string& k) { return p_.folder(k); },
            [this](const fs::path& f, int64_t c, int64_t m) { p_.setFileTimes(f, c, m); }) {}
Agent::~Agent() { stop(); }

bool Agent::loadState() {
    if (auto id = p_.loadSecret("identity")) {
        json j = json::parse(*id, nullptr, false);
        if (j.is_object()) {
            identity_.certPem = j.value("cert", "");
            identity_.keyPem = j.value("key", "");
            hostId_ = j.value("hostId", "");
            crypto::fingerprintOfPem(identity_.certPem, identity_.fingerprintHex);
        }
    }
    if (identity_.fingerprintHex.empty() || hostId_.empty()) {
        hostId_ = crypto::randomHex(16);
        if (!crypto::generateIdentity("Orion Agent " + hostId_.substr(0, 8), identity_)) {
            OLOGE("identity generation failed");
            return false;
        }
        json j{{"cert", identity_.certPem}, {"key", identity_.keyPem}, {"hostId", hostId_}};
        if (!p_.saveSecret("identity", j.dump())) {
            OLOGE("cannot persist identity");
            return false;
        }
        OLOGI("generated new host identity");
    }
    if (auto t = p_.loadSecret("trust")) {
        json j = json::parse(*t, nullptr, false);
        if (j.is_array()) {
            for (auto& e : j) {
                TrustedDevice d;
                d.fingerprint = e.value("fp", "");
                d.id = e.value("id", "");
                d.name = e.value("name", "");
                d.addedMs = e.value("added", (int64_t)0);
                d.lastSeenMs = e.value("seen", (int64_t)0);
                for (auto& pm : e.value("perms", json::array()))
                    if (pm.is_string() && kAllPerms.count(pm.get<std::string>())) d.perms.insert(pm.get<std::string>());
                if (d.fingerprint.size() == 64) trust_[d.fingerprint] = d;
            }
        }
    }
    return true;
}

bool Agent::saveTrust() {
    json arr = json::array();
    for (auto& [fp, d] : trust_)
        arr.push_back({{"fp", fp}, {"id", d.id}, {"name", d.name}, {"perms", d.perms}, {"added", d.addedMs}, {"seen", d.lastSeenMs}});
    return p_.saveSecret("trust", arr.dump());
}

bool Agent::start(uint16_t port, const std::string& bindIp) {
    if (!crypto::init() || !loadState()) return false;
    p_.setEventSink([this](const json& ev) { broadcast(ev); });
    for (const auto& k : destinationKeys())
        if (auto r = resolveDestination([this](const std::string& key) { return p_.folder(key); }, k, false))
            cleanupStalePartials(*r);
    stopping_ = false;
    graceThread_ = std::thread([this] {
        std::unique_lock<std::mutex> lk(mu_);
        while (!stopping_) {
            if (privacyGraceDeadline_ && monotonicMs() >= privacyGraceDeadline_) {
                privacyGraceDeadline_ = 0;
                privacyOwner_.clear();
                lk.unlock();
                OLOGI("privacy owner did not return; restoring laptop display");
                p_.privacyRestore();
                lk.lock();
                continue;
            }
            if (privacyGraceDeadline_) graceCv_.wait_for(lk, std::chrono::milliseconds(250));
            else graceCv_.wait(lk);
        }
    });
    if (!server_.start(identity_.certPem, identity_.keyPem, bindIp, port,
                       [this](std::shared_ptr<TlsConnection> c) { handleConnection(std::move(c)); }))
        return false;
    if (!std::getenv("ORION_NO_USB")) {
        usb_ = std::make_unique<UsbLink>(server_);
        usb_->start();
    }
    return true;
}

void Agent::stop() {
    {
        std::lock_guard<std::mutex> lk(mu_);
        if (stopping_) return;
        stopping_ = true;
        for (auto& s : sessions_) s->conn->close();
    }
    graceCv_.notify_all();
    if (graceThread_.joinable()) graceThread_.join();
    if (usb_) usb_->stop();
    server_.stop();
    p_.privacyRestore();
}

PairingInfo Agent::openPairingWindow(int ttlSeconds) {
    PairingInfo info;
    std::lock_guard<std::mutex> lk(mu_);
    window_ = Window{};
    window_.open = true;
    window_.nonce = base64url(crypto::randomBytes(16));
    Bytes r = crypto::randomBytes(5);  // 40 bits -> 8 Crockford characters
    uint64_t v = 0;
    for (auto b : r) v = (v << 8) | b;
    for (int i = 0; i < 8; i++) window_.manualCode.push_back(kCrockford[(v >> (35 - 5 * i)) & 31]);
    window_.expiresAt = monotonicMs() + (uint64_t)ttlSeconds * 1000;
    info.addresses = p_.localAddresses();
    std::string addrs;
    for (auto& a : info.addresses) addrs += (addrs.empty() ? "" : ",") + a;
    info.qrUrl = "orion://pair?v=1&n=" + urlEncode(p_.hostName()) + "&id=" + hostId_ + "&a=" + urlEncode(addrs) +
                 "&p=" + std::to_string(server_.port()) + "&fp=" + identity_.fingerprintHex + "&k=" + window_.nonce;
    info.manualCode = window_.manualCode.substr(0, 4) + "-" + window_.manualCode.substr(4);
    info.expiresAtMs = window_.expiresAt;
    OLOGI("pairing window opened for %d s", ttlSeconds);
    return info;
}

void Agent::closePairingWindow() {
    std::lock_guard<std::mutex> lk(mu_);
    window_ = Window{};
}

bool Agent::pairingWindowOpen() {
    std::lock_guard<std::mutex> lk(mu_);
    return window_.open && monotonicMs() < window_.expiresAt;
}

std::vector<TrustedDevice> Agent::trustedDevices() {
    std::lock_guard<std::mutex> lk(mu_);
    std::vector<TrustedDevice> v;
    for (auto& [fp, d] : trust_) v.push_back(d);
    return v;
}

bool Agent::revoke(const std::string& fp) {
    std::string name;
    {
        std::lock_guard<std::mutex> lk(mu_);
        auto it = trust_.find(fp);
        if (it == trust_.end()) return false;
        name = it->second.name;
        trust_.erase(it);
        devices_.erase(fp);
        saveTrust();
        for (auto& s : sessions_)
            if (s->fp == fp) s->conn->close();
    }
    p_.sunshineUnpair(name);
    OLOGI("revoked device %s", name.c_str());
    return true;
}

json Agent::usbStatus() const {
    return usb_ ? usb_->status() : json{{"attached", false}, {"ready", false}, {"service", false}, {"off", true}};
}

size_t Agent::liveSessions() {
    std::lock_guard<std::mutex> lk(mu_);
    return sessions_.size();
}

std::optional<TrustedDevice> Agent::findTrusted(const std::string& fp) {
    std::lock_guard<std::mutex> lk(mu_);
    auto it = trust_.find(fp);
    if (it == trust_.end()) return std::nullopt;
    return it->second;
}

void Agent::broadcast(const json& ev) {
    std::vector<std::shared_ptr<Session>> targets;
    {
        std::lock_guard<std::mutex> lk(mu_);
        for (auto& s : sessions_)
            if (s->control) targets.push_back(s);
    }
    for (auto& s : targets) writeMessage(*s->conn, ev);
}

void Agent::handleConnection(std::shared_ptr<TlsConnection> conn) {
    if (conn->peerFingerprint().empty()) {
        writeMessage(*conn, errorFor(0, "auth", "client certificate required"));
        return;
    }
    if (auto dev = findTrusted(conn->peerFingerprint())) {
        runSession(conn, *dev);
        return;
    }
    if (pairingWindowOpen()) {
        handlePairing(*conn);
        return;
    }
    OLOGW("rejected unknown device from %s", conn->peerAddress().c_str());
    writeMessage(*conn, errorFor(0, "auth", "device not paired"));
}

void Agent::handlePairing(TlsConnection& c, const Message* first) {
    c.setIdleTimeoutMs(10000);
    Message m;
    if (first) m = *first;
    if ((!first && readMessage(c, m) != ReadResult::Ok) || m.type() != "pair.request") {
        writeMessage(c, errorFor(m.id(), "auth", "pair.request expected"));
        return;
    }
    std::string nonce = m.h.value("nonce", std::string());
    std::string deviceName = m.h.value("deviceName", std::string("iPhone"));
    std::string deviceId = m.h.value("deviceId", std::string());
    if (deviceName.size() > 64) deviceName.resize(64);
    std::string usedNonce;
    {
        std::lock_guard<std::mutex> lk(mu_);
        bool live = window_.open && monotonicMs() < window_.expiresAt && !window_.busy;
        bool match = live && (constantTimeEquals(nonce, window_.nonce) ||
                              constantTimeEquals(normalizeManual(nonce), window_.manualCode));
        if (!match) {
            if (window_.open && ++window_.failures >= 5) window_ = Window{};  // brute-force guard
            OLOGW("pairing attempt with invalid/expired code from %s", c.peerAddress().c_str());
            writeMessage(c, errorFor(m.id(), "auth", "pairing code invalid or expired"));
            return;
        }
        usedNonce = constantTimeEquals(nonce, window_.nonce) ? window_.nonce : window_.manualCode;
        window_.busy = true;  // single use: no parallel attempts
    }
    std::string sas = crypto::pairingSas(identity_.fingerprintHex, c.peerFingerprint(), usedNonce);
    writeMessage(c, json{{"t", "pair.pending"}, {"re", m.id()}, {"sas", sas}});
    bool allowed = p_.confirmPairing(PairingPrompt{deviceName, sas, c.peerAddress()});
    std::string pin;
    {
        std::lock_guard<std::mutex> lk(mu_);
        bool stillValid = window_.open && window_.busy;
        window_ = Window{};  // nonce consumed either way (no replay)
        if (!allowed || !stillValid) {
            writeMessage(c, errorFor(m.id(), "auth", "pairing was declined on the PC"));
            p_.pairingFinished(false, deviceName);
            return;
        }
        TrustedDevice d;
        d.fingerprint = c.peerFingerprint();
        d.id = deviceId;
        d.name = deviceName;
        d.perms = kAllPerms;
        d.addedMs = d.lastSeenMs = unixMs();
        trust_[d.fingerprint] = d;
        saveTrust();
        pin = crypto::randomDigits(4);
    }
    p_.sunshineApprovePairing(deviceName, pin);
    writeMessage(c, json{{"t", "pair.ok"}, {"re", m.id()}, {"hostId", hostId_}, {"hostName", p_.hostName()}, {"sunshinePin", pin},
                         {"fingerprint", identity_.fingerprintHex}});
    p_.pairingFinished(true, deviceName);
    OLOGI("paired device '%s'", deviceName.c_str());
}

void Agent::onControlSessionEnded(const std::string& fp) {
    std::lock_guard<std::mutex> lk(mu_);
    if (privacyOwner_ == fp) {
        bool otherControl = std::any_of(sessions_.begin(), sessions_.end(), [&](auto& s) { return s->fp == fp && s->control; });
        if (!otherControl) {
            privacyGraceDeadline_ = monotonicMs() + 20000;
            graceCv_.notify_all();
        }
    }
}

void Agent::runSession(std::shared_ptr<TlsConnection> conn, TrustedDevice dev) {
    auto s = std::make_shared<Session>();
    s->conn = conn;
    s->fp = dev.fingerprint;
    conn->setIdleTimeoutMs(10000);
    Message m;
    if (readMessage(*conn, m) != ReadResult::Ok) return;
    if (m.type() == "pair.request" && pairingWindowOpen()) {
        handlePairing(*conn, &m);  // re-pairing an already trusted phone (e.g. app reinstalled)
        return;
    }
    if (m.type() != "hello") {
        writeMessage(*conn, errorFor(m.id(), "invalid", "hello expected"));
        return;
    }
    if (m.h.value("v", 0) != kProtocolVersion) {
        writeMessage(*conn, errorFor(m.id(), "version", "unsupported protocol version"));
        return;
    }
    s->control = m.h.value("role", std::string("control")) == "control";
    s->sid = crypto::randomHex(8);
    std::string sid = s->sid;
    {
        std::lock_guard<std::mutex> lk(mu_);
        devices_[dev.fingerprint];  // ensure replay cache exists
        trust_[dev.fingerprint].lastSeenMs = unixMs();
        sessions_.push_back(s);
        if (s->control && privacyOwner_ == dev.fingerprint) privacyGraceDeadline_ = 0;  // owner came back in time
    }
    json privacy, sunshine;
    try { privacy = p_.privacyGet(); } catch (...) { privacy = json::object(); }
    try { sunshine = p_.sunshineInfo(); } catch (...) { sunshine = json::object(); }
    writeMessage(*conn, json{{"t", "hello.ok"}, {"re", m.id()}, {"hostId", hostId_}, {"hostName", p_.hostName()}, {"sid", sid},
                             {"agentVersion", ORION_VERSION}, {"perms", dev.perms}, {"sunshine", sunshine}, {"privacy", privacy},
                             {"caps", {"power", "display", "privacy", "audio", "files", "devices", "clipboard", "segments", "verify", "space", "have"}}});
    OLOGI("%s session started for '%s' from %s", s->control ? "control" : "files", dev.name.c_str(), conn->peerAddress().c_str());

    conn->setIdleTimeoutMs(s->control ? 20000 : 60000);  // control: 5 s pings, 20 s watchdog
    UploadReceiver uploads([this](const std::string& k) { return p_.folder(k); },
                           [this](const fs::path& f, int64_t c, int64_t m) { p_.setFileTimes(f, c, m); });
    double tokens = 200;
    uint64_t lastRefill = monotonicMs();
    for (;;) {
        Message req;
        ReadResult rr = readMessage(*conn, req);
        if (rr != ReadResult::Ok) {
            if (rr == ReadResult::Malformed || rr == ReadResult::TooLarge) writeMessage(*conn, errorFor(0, "invalid", "malformed frame"));
            break;
        }
        if (req.type() != "file.chunk" && req.type() != "file.seg.chunk") {  // rate limit control messages
            uint64_t now = monotonicMs();
            tokens = std::min(200.0, tokens + (now - lastRefill) * 0.2);
            lastRefill = now;
            if (tokens < 1) {
                writeMessage(*conn, errorFor(req.id(), "rate_limited", "slow down"));
                continue;
            }
            tokens -= 1;
        }
        std::optional<TrustedDevice> cur = findTrusted(dev.fingerprint);
        if (!cur) break;  // revoked mid-session
        json resp;
        try {
            resp = dispatch(*conn, *s, *cur, req, uploads);
        } catch (const ApiError& e) {
            resp = errorFor(req.id(), e.code, e.message);
        } catch (const std::exception& e) {
            OLOGE("dispatch %s: %s", req.type().c_str(), e.what());
            resp = errorFor(req.id(), "internal", "internal error");
        }
        if (!resp.is_null() && !writeMessage(*conn, resp)) break;
    }
    {
        std::lock_guard<std::mutex> lk(mu_);
        sessions_.erase(std::remove(sessions_.begin(), sessions_.end(), s), sessions_.end());
    }
    if (s->control) onControlSessionEnded(dev.fingerprint);
    OLOGI("session ended for '%s'", dev.name.c_str());
}

json Agent::dispatch(TlsConnection& c, Session& s, const TrustedDevice& dev, const Message& m, UploadReceiver& up) {
    const std::string t = m.type();
    auto need = [&](const char* perm) {
        if (!dev.perms.count(perm)) throw ApiError("permission", std::string("permission '") + perm + "' not granted");
    };
    // Stale-epoch and idempotency handling for state-changing commands.
    bool mutating = t == "power.action" || t == "display.set" || t == "display.mode" || t == "privacy.set";
    std::string replayKey;
    if (mutating) {
        std::lock_guard<std::mutex> lk(mu_);
        auto& ds = devices_[dev.fingerprint];
        std::string sid = m.h.value("sid", std::string());
        if (sid != s.sid) throw ApiError("stale", "session epoch changed; refresh state");
        replayKey = sid + ":" + std::to_string(m.id());
        for (auto& [k, v] : ds.replay)
            if (k == replayKey) return v;  // duplicate delivery: answer, do not execute again
    }
    auto remember = [&](json r) {
        if (!replayKey.empty()) {
            std::lock_guard<std::mutex> lk(mu_);
            auto& ds = devices_[dev.fingerprint];
            ds.replay.emplace_back(replayKey, r);
            if (ds.replay.size() > 256) ds.replay.pop_front();
        }
        return r;
    };

    if (t == "ping") return json{{"t", "pong"}, {"re", m.id()}};
    if (t == "client.log") {
        // Diagnostics from the iPhone app, written into agent.log so both sides are in one place.
        const json& lines = m.h.contains("lines") ? m.h["lines"] : json::array();
        int n = 0;
        for (auto& l : lines) {
            if (!l.is_string() || ++n > 300) break;
            std::string s = l.get<std::string>();
            if (s.size() > 500) s.resize(500);
            for (auto& ch : s) if (ch == '\n' || ch == '\r') ch = ' ';
            OLOGI("[iPhone] %s", s.c_str());
        }
        return nullptr;
    }
    if (t == "host.info") {
        return okFor(m, {{"t", "host.info"}, {"hostName", p_.hostName()}, {"agentVersion", ORION_VERSION}, {"startup", p_.startupInfo()},
                         {"sunshine", p_.sunshineInfo()}, {"addresses", p_.localAddresses()}});
    }
    if (t == "power.action") {
        need("power");
        std::string a = m.h.value("action", std::string());
        if (a != "lock" && a != "sleep" && a != "restart" && a != "shutdown") throw ApiError("invalid", "unknown power action");
        // Acknowledge before executing so the reply is not lost when the PC goes down.
        json r = remember(okFor(m, {{"acknowledged", true}, {"action", a}}));
        writeMessage(c, r);
        p_.power(a);
        return nullptr;
    }
    if (t == "display.wake") { p_.wakeDisplay(); return okFor(m); }
    if (t == "net.status") {
        json ns = p_.netStatus();
        ns["usb"] = usb_ ? usb_->status() : json{{"attached", false}, {"ready", false}};
        return okFor(m, ns);
    }
    if (t == "display.get") { need("display"); return okFor(m, p_.displayGet()); }
    if (t == "display.set" || t == "display.mode") { need("display"); return remember(okFor(m, p_.displaySet(m.h))); }
    if (t == "display.confirm") { need("display"); return okFor(m, p_.displayConfirm()); }
    if (t == "privacy.get") { need("display"); return okFor(m, p_.privacyGet()); }
    if (t == "privacy.set") {
        need("display");
        bool active = m.h.value("active", false);
        // Virtual display removed from Orion (1.7.0): privacy always uses the black screen.
        json r = p_.privacySet(active, "black");
        {
            std::lock_guard<std::mutex> lk(mu_);
            privacyOwner_ = active ? dev.fingerprint : "";
            privacyGraceDeadline_ = 0;
        }
        return remember(okFor(m, r));
    }
    if (t == "audio.get") return okFor(m, p_.audioGet());
    if (t == "audio.set") { need("input"); return okFor(m, p_.audioSet(m.h)); }
    // Clipboard sync (text, UTF-8 in the message body: headers are limited to 64 KB).
    if (t == "clipboard.get") {
        need("input");
        std::string text = p_.clipboardGet();
        if (text.size() > kMaxClipboard) throw ApiError("too_large", "The PC's clipboard holds more than 1 MB of text.");
        writeMessage(c, okFor(m, {{"bytes", text.size()}}), reinterpret_cast<const uint8_t*>(text.data()), text.size());
        return nullptr;
    }
    if (t == "clipboard.set") {
        need("input");
        if (m.body.size() > kMaxClipboard) throw ApiError("too_large", "Clipboard text is limited to 1 MB.");
        std::string text(m.body.begin(), m.body.end());
        if (!validUtf8(text)) throw ApiError("invalid", "clipboard text must be UTF-8");
        p_.clipboardSet(text);
        return okFor(m);
    }
    if (t == "sunshine.configure") { need("display"); return okFor(m, p_.sunshineConfigure(m.h)); }
    if (t == "sunshine.pair") {
        // Self-healing: an already-trusted device can re-pair its stream if Sunshine lost the
        // pairing (e.g. Sunshine reinstalled). The PIN comes from the phone over this mTLS channel.
        std::string pin = m.h.value("pin", std::string());
        if (pin.size() != 4 || !std::all_of(pin.begin(), pin.end(), ::isdigit)) throw ApiError("invalid", "PIN must be 4 digits");
        p_.sunshineApprovePairing(dev.name, pin);
        return okFor(m);
    }
    if (t == "devices.list") {
        json arr = json::array();
        for (auto& d : trustedDevices())
            arr.push_back({{"fingerprint", d.fingerprint}, {"name", d.name}, {"self", d.fingerprint == dev.fingerprint},
                           {"added", d.addedMs}, {"lastSeen", d.lastSeenMs}, {"perms", d.perms}});
        return okFor(m, {{"devices", arr}});
    }
    if (t == "devices.revoke" || t == "pair.revoke") {
        std::string fp = t == "pair.revoke" ? dev.fingerprint : m.h.value("fingerprint", std::string());
        if (!findTrusted(fp)) throw ApiError("not_found", "device not found");
        if (fp == dev.fingerprint) {  // answer before our own connection is closed by the revoke
            writeMessage(c, okFor(m));
            revoke(fp);
            return nullptr;
        }
        revoke(fp);
        return okFor(m);
    }
    // ---- files ----
    if (t.rfind("file.", 0) == 0) need("files");
    if (t == "file.offer") { json r = up.offer(m.h); r["re"] = m.id(); return r; }
    if (t == "file.chunk") { up.chunk(m.h, m.body); return nullptr; }
    // Segmented uploads: one big file over several connections at once (cable + Wi-Fi).
    if (t == "file.seg.open") { json r = segs_.open(m.h); r["re"] = m.id(); return r; }
    if (t == "file.seg.chunk") { segs_.chunk(m.h, m.body); return nullptr; }
    if (t == "file.seg.end") { json r = segs_.end(m.h); r["re"] = m.id(); return r; }
    if (t == "file.seg.cancel") { segs_.cancel(m.h); return okFor(m); }
    if (t == "file.space") {
        json r = destinationSpace([this](const std::string& k) { return p_.folder(k); }, m.h);
        r["re"] = m.id();
        return r;
    }
    if (t == "file.have") {
        json r = filesPresent([this](const std::string& k) { return p_.folder(k); }, m.h);
        r["re"] = m.id();
        return r;
    }
    if (t == "file.verify") {
        json r = verifySavedFile([this](const std::string& k) { return p_.folder(k); }, m.h);
        r["re"] = m.id();
        return r;
    }
    if (t == "file.end") { json r = up.end(m.h); r["re"] = m.id(); broadcast({{"t", "event.transfer"}, {"done", r}}); return r; }
    if (t == "file.cancel") { up.cancel(m.h); return okFor(m); }
    if (t == "file.reveal") {  // "Show on PC": opens Explorer at the folder, with the file selected
        auto root = resolveDestination([this](const std::string& key) { return p_.folder(key); },
                                       m.h.value("dir", std::string("downloads")), true);
        if (!root) throw ApiError("not_found", "folder unavailable");
        auto target = paths::resolveUnder(*root, m.h.value("path", std::string()));
        if (!target || !fs::exists(*target)) throw ApiError("not_found", "file not found on the PC");
        if (!p_.reveal(*target, fs::is_regular_file(*target))) throw ApiError("unsupported", "could not open Explorer");
        return okFor(m);
    }
    if (t == "file.list" || t == "file.get") {
        auto root = resolveDestination([this](const std::string& key) { return p_.folder(key); },
                                       m.h.value("dir", std::string("downloads")), t == "file.list");
        if (!root) throw ApiError("not_found", "folder unavailable");
        auto target = paths::resolveUnder(*root, m.h.value("path", std::string()));
        if (!target) throw ApiError("invalid", "path rejected");
        if (t == "file.list") {
            if (!fs::is_directory(*target)) throw ApiError("not_found", "not a directory");
            return okFor(m, {{"t", "file.listing"}, {"entries", listDirectory(*target)}});
        }
        if (!fs::is_regular_file(*target)) throw ApiError("not_found", "not a file");
        std::string tid = m.h.value("tid", std::string());
        if (!validTransferId(tid)) throw ApiError("invalid", "bad transfer id");
        uint64_t offset = m.h.value("offset", (uint64_t)0);
        uint64_t maxBps = m.h.value("maxBps", (uint64_t)0);
        std::error_code ec;
        writeMessage(c, okFor(m, {{"t", "file.start"}, {"tid", tid}, {"size", (uint64_t)fs::file_size(*target, ec)},
                                  {"name", paths::toUtf8(target->filename())}}));
        std::atomic<bool> cancel{false};
        std::string err;
        if (!sendFile(c, *target, tid, offset, maxBps, cancel, err)) throw ApiError("io", err);
        return nullptr;
    }
    throw ApiError("invalid", "unknown message type '" + t + "'");
}

}  // namespace orion
