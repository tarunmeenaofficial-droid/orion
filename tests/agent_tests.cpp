#include <sys/stat.h>
// Orion Agent unit + integration tests (runs on Linux/macOS against the portable core and a
// real TLS loopback server). Build: see tests/CMakeLists.txt. No external test framework.
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/error.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/pk.h>
#include <mbedtls/rsa.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>
#include <sys/resource.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <condition_variable>
#include <deque>
#include <unistd.h>

#include <cstring>
#include <fstream>
#include <iostream>
#include <random>
#include <thread>
#include <chrono>
#include <mutex>
#include <algorithm>

#include "../windows/agent/src/core/agent.hpp"
#include "../windows/agent/src/core/paths.hpp"
#include "../windows/agent/src/posix/platform_posix.hpp"

using namespace orion;
namespace fs = std::filesystem;

static int g_fail = 0, g_pass = 0;
#define CHECK(cond)                                                                    \
    do {                                                                               \
        if (cond) g_pass++;                                                            \
        else {                                                                         \
            g_fail++;                                                                  \
            std::cerr << "  FAIL " << __FILE__ << ":" << __LINE__ << "  " #cond "\n"; \
        }                                                                              \
    } while (0)

// ---------------------------------------------------------------- memory stream
struct MemStream : Stream {
    Bytes buf;
    size_t rd = 0;
    bool readExact(uint8_t* p, size_t n) override {
        if (buf.size() - rd < n) return false;
        memcpy(p, buf.data() + rd, n);
        rd += n;
        return true;
    }
    bool writeAll(const uint8_t* p, size_t n) override {
        buf.insert(buf.end(), p, p + n);
        return true;
    }
    void close() override {}
};

// ---------------------------------------------------------------- TLS test client
struct ClientIdentity {
    std::string certPem, keyPem, fp;
};

static ClientIdentity makeRsaClientIdentity(const char* cn) {
    // Mirrors the iPhone identity: RSA-2048 self-signed (same cert is used for Sunshine).
    ClientIdentity id;
    mbedtls_pk_context key;
    mbedtls_x509write_cert crt;
    mbedtls_pk_init(&key);
    mbedtls_x509write_crt_init(&crt);
    mbedtls_pk_setup(&key, mbedtls_pk_info_from_type(MBEDTLS_PK_RSA));
    mbedtls_rsa_gen_key(mbedtls_pk_rsa(key), crypto::rngCallback, nullptr, 2048, 65537);
    unsigned char serial[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    std::string subj = std::string("CN=") + cn;
    mbedtls_x509write_crt_set_version(&crt, MBEDTLS_X509_CRT_VERSION_3);
    mbedtls_x509write_crt_set_md_alg(&crt, MBEDTLS_MD_SHA256);
    mbedtls_x509write_crt_set_subject_key(&crt, &key);
    mbedtls_x509write_crt_set_issuer_key(&crt, &key);
    mbedtls_x509write_crt_set_serial_raw(&crt, serial, sizeof serial);
    mbedtls_x509write_crt_set_subject_name(&crt, subj.c_str());
    mbedtls_x509write_crt_set_issuer_name(&crt, subj.c_str());
    mbedtls_x509write_crt_set_validity(&crt, "20250101000000", "20450101000000");
    std::vector<unsigned char> b(16384);
    mbedtls_x509write_crt_pem(&crt, b.data(), b.size(), crypto::rngCallback, nullptr);
    id.certPem = (char*)b.data();
    mbedtls_pk_write_key_pem(&key, b.data(), b.size());
    id.keyPem = (char*)b.data();
    crypto::fingerprintOfPem(id.certPem, id.fp);
    mbedtls_x509write_crt_free(&crt);
    mbedtls_pk_free(&key);
    return id;
}

struct PinCtx {
    std::string expectedFp;
    bool matched = false;
};
static int pinVerify(void* ctx, mbedtls_x509_crt* crt, int depth, uint32_t* flags) {
    auto* pc = (PinCtx*)ctx;
    if (depth == 0) {
        pc->matched = toHex(crypto::sha256(crt->raw.p, crt->raw.len)) == pc->expectedFp;
        *flags = pc->matched ? 0 : MBEDTLS_X509_BADCERT_NOT_TRUSTED;
    } else {
        *flags = 0;
    }
    return 0;
}

class TestClient : public Stream {
public:
    mbedtls_net_context net;
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    mbedtls_x509_crt cert;
    mbedtls_pk_context key;
    PinCtx pin;
    bool ok = false;
    int64_t nextId = 1;
    std::string sid;

    TestClient(uint16_t port, const std::string& serverFp, const ClientIdentity* id, int tlsMax = 0, int existingFd = -1) {
        mbedtls_net_init(&net);
        mbedtls_ssl_init(&ssl);
        mbedtls_ssl_config_init(&conf);
        mbedtls_x509_crt_init(&cert);
        mbedtls_pk_init(&key);
        pin.expectedFp = serverFp;
        if (existingFd >= 0) net.fd = existingFd;  // e.g. the far end of a USB cable tunnel
        else if (mbedtls_net_connect(&net, "127.0.0.1", std::to_string(port).c_str(), MBEDTLS_NET_PROTO_TCP)) return;
        mbedtls_ssl_config_defaults(&conf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
        mbedtls_ssl_conf_rng(&conf, crypto::rngCallback, nullptr);
        mbedtls_ssl_conf_authmode(&conf, MBEDTLS_SSL_VERIFY_REQUIRED);
        mbedtls_ssl_conf_verify(&conf, pinVerify, &pin);
        mbedtls_ssl_conf_ca_chain(&conf, &cert, nullptr);  // any non-null chain; pinning decides
        if (!tlsMax && getenv("ORION_TLS12")) tlsMax = MBEDTLS_SSL_VERSION_TLS1_2;
        if (tlsMax) mbedtls_ssl_conf_max_tls_version(&conf, (mbedtls_ssl_protocol_version)tlsMax);
        if (id) {
            mbedtls_x509_crt_parse(&cert, (const unsigned char*)id->certPem.c_str(), id->certPem.size() + 1);
            mbedtls_pk_parse_key(&key, (const unsigned char*)id->keyPem.c_str(), id->keyPem.size() + 1, nullptr, 0,
                                 crypto::rngCallback, nullptr);
            mbedtls_ssl_conf_own_cert(&conf, &cert, &key);
        }
        mbedtls_ssl_setup(&ssl, &conf);
        mbedtls_ssl_set_hostname(&ssl, nullptr);  // identity is pinned by fingerprint, not by name
        mbedtls_ssl_set_bio(&ssl, &net, mbedtls_net_send, mbedtls_net_recv, nullptr);
        int rc;
        while ((rc = mbedtls_ssl_handshake(&ssl)) != 0) {
            if (rc != MBEDTLS_ERR_SSL_WANT_READ && rc != MBEDTLS_ERR_SSL_WANT_WRITE) { char eb[128]; mbedtls_strerror(rc, eb, sizeof eb); if (getenv("ORION_TEST_VERBOSE")) std::cerr << "    client handshake: " << eb << " verify=" << mbedtls_ssl_get_verify_result(&ssl) << "\n"; return; }
        }
        ok = pin.matched;
    }
    ~TestClient() override {
        mbedtls_ssl_close_notify(&ssl);
        mbedtls_ssl_free(&ssl);
        mbedtls_ssl_config_free(&conf);
        mbedtls_x509_crt_free(&cert);
        mbedtls_pk_free(&key);
        mbedtls_net_free(&net);
    }
    bool readExact(uint8_t* p, size_t n) override {
        while (n) {
            int rc = mbedtls_ssl_read(&ssl, p, n);
            if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
            if (rc <= 0) return false;
            p += rc;
            n -= rc;
        }
        return true;
    }
    bool writeAll(const uint8_t* p, size_t n) override {
        while (n) {
            int rc = mbedtls_ssl_write(&ssl, p, n);
            if (rc == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            if (rc <= 0) return false;
            p += rc;
            n -= rc;
        }
        return true;
    }
    void close() override { mbedtls_ssl_close_notify(&ssl); }

    json call(json h, const Bytes& body = {}) {
        if (!h.contains("id")) h["id"] = nextId++;
        if (!sid.empty() && !h.contains("sid")) h["sid"] = sid;
        writeMessage(*this, h, body.data(), body.size());
        Message m;
        if (readMessage(*this, m) != ReadResult::Ok) return json{{"t", "<closed>"}};
        return m.h;
    }
    Message callFull(json h, const Bytes& body = {}) {
        if (!h.contains("id")) h["id"] = nextId++;
        if (!sid.empty() && !h.contains("sid")) h["sid"] = sid;
        writeMessage(*this, h, body.data(), body.size());
        Message m;
        if (readMessage(*this, m) != ReadResult::Ok) m.h = json{{"t", "<closed>"}};
        return m;
    }
    void send(json h, const Bytes& body = {}) { writeMessage(*this, h, body.data(), body.size()); }
    json hello(const std::string& role = "control") {
        json r = call({{"t", "hello"}, {"v", 1}, {"role", role}, {"app", "test"}});
        sid = r.value("sid", "");
        return r;
    }
};

// ---------------------------------------------------------------- helpers
static Bytes randomData(size_t n, uint32_t seed) {
    Bytes b(n);
    std::mt19937 rng(seed);
    for (auto& x : b) x = (uint8_t)rng();
    return b;
}
static long rssKb() {
    std::ifstream f("/proc/self/status");
    std::string line;
    while (std::getline(f, line))
        if (line.rfind("VmRSS:", 0) == 0) return std::stol(line.substr(6));
    return -1;
}
static std::string fileSha(const fs::path& p) {
    std::ifstream f(p, std::ios::binary);
    crypto::Sha256 h;
    std::vector<char> b(1 << 20);
    while (f) {
        f.read(b.data(), b.size());
        if (f.gcount() > 0) h.update(b.data(), (size_t)f.gcount());
    }
    return h.finishHex();
}

// ---------------------------------------------------------------- unit tests
static void unitTests() {
    std::cout << "[unit] encoding\n";
    uint8_t raw[] = {0x00, 0xff, 0x10, 0xab};
    CHECK(toHex(raw, 4) == "00ff10ab");
    Bytes back;
    CHECK(fromHex("00ff10ab", back) && back == Bytes(raw, raw + 4));
    CHECK(!fromHex("0g", back));
    CHECK(base64url((const uint8_t*)"hi?", 3) == "aGk_");
    CHECK(constantTimeEquals("abc", "abc") && !constantTimeEquals("abc", "abd") && !constantTimeEquals("a", "ab"));

    std::cout << "[unit] framing\n";
    MemStream ms;
    Bytes body = randomData(1000, 1);
    CHECK(writeMessage(ms, json{{"t", "x"}, {"id", 7}}, body.data(), body.size()));
    Message m;
    CHECK(readMessage(ms, m) == ReadResult::Ok && m.type() == "x" && m.id() == 7 && m.body == body && m.h["v"] == 1);
    MemStream bad;
    bad.buf = {0xff, 0xff, 0xff, 0xff, 0, 1};
    CHECK(readMessage(bad, m) == ReadResult::TooLarge);
    MemStream notObj;
    Bytes f = encodeFrame(json::array({1, 2}));
    notObj.buf = f;
    CHECK(readMessage(notObj, m) == ReadResult::Malformed);
    std::string deep(40, '[');
    CHECK(!jsonDepthOk(deep, 16));
    CHECK(jsonDepthOk("{\"a\":\"[[[[[[[[[[[[[[[[[[[[[\"}", 16));  // brackets inside strings ignored
    MemStream trunc;
    trunc.buf = encodeFrame(json{{"t", "y"}});
    trunc.buf.pop_back();
    CHECK(readMessage(trunc, m) == ReadResult::Closed);

    std::cout << "[unit] file names & paths\n";
    CHECK(paths::sanitizeFileName("IMG_0001.HEIC") == "IMG_0001.HEIC");
    CHECK(paths::sanitizeFileName("../../etc/passwd") == ".._.._etc_passwd");
    CHECK(paths::sanitizeFileName("..") == "");
    CHECK(paths::sanitizeFileName("a:b*c?.txt") == "a_b_c_.txt");
    CHECK(paths::sanitizeFileName("CON") == "_CON");
    CHECK(paths::sanitizeFileName("com1.txt") == "_com1.txt");
    CHECK(paths::sanitizeFileName("name. . ") == "name");
    CHECK(paths::sanitizeFileName("ünïcødé 写真.jpg") == "ünïcødé 写真.jpg");
    std::string longName(300, 'a');
    longName += ".mov";
    std::string ln = paths::sanitizeFileName(longName);
    CHECK(ln.size() <= 200 && ln.size() > 150 && ln.substr(ln.size() - 4) == ".mov");

    fs::path tmp = fs::temp_directory_path() / ("orion-unit-" + std::to_string(getpid()));
    fs::remove_all(tmp);
    fs::create_directories(tmp / "root" / "sub");
    fs::create_directories(tmp / "outside");
    std::ofstream(tmp / "root" / "sub" / "f.txt") << "x";
    fs::create_directory_symlink(tmp / "outside", tmp / "root" / "link");
    CHECK(paths::resolveUnder(tmp / "root", "sub/f.txt").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "../outside").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "sub/../../outside").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "/etc/passwd").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "link").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "link/x").has_value());
    CHECK(!paths::resolveUnder(tmp / "root", "sub//f.txt").has_value());
    std::ofstream(tmp / "root" / "a.txt") << "1";
    std::ofstream(tmp / "root" / "a (1).txt") << "2";
    CHECK(paths::uniqueDestination(tmp / "root", "a.txt").filename() == "a (2).txt");
    CHECK(paths::uniqueDestination(tmp / "root", "b.txt").filename() == "b.txt");
    fs::remove_all(tmp);

    std::cout << "[unit] crypto\n";
    CHECK(toHex(crypto::sha256("abc", 3)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    std::string sas1 = crypto::pairingSas("aa", "bb", "n"), sas2 = crypto::pairingSas("aa", "bb", "n");
    CHECK(sas1 == sas2 && sas1.size() == 6 && sas1 != crypto::pairingSas("aa", "bc", "n"));
    CHECK(sas1 == "360526");  // shared test vector with OrionTests (Swift) and Python reference
    std::string d = crypto::randomDigits(4);
    CHECK(d.size() == 4 && std::all_of(d.begin(), d.end(), ::isdigit));
    crypto::Identity idn;
    CHECK(crypto::generateIdentity("test", idn) && idn.fingerprintHex.size() == 64 && idn.keyPem.find("PRIVATE KEY") != std::string::npos);
    CHECK(validTransferId("abcdef12-3456") && !validTransferId("../../x") && !validTransferId("short"));
    {
        std::string x = usbmux::plistDict({{"MessageType", "Connect"}}, {{"DeviceID", 3}, {"PortNumber", 7611}});
        int64_t n = 0;
        std::string t;
        CHECK(usbmux::plistInt(x, "PortNumber", n) && n == 7611 && usbmux::plistString(x, "MessageType", t) && t == "Connect");
        auto devs = usbmux::parseDeviceList(
            "<array><dict><key>DeviceID</key><integer>4</integer><key>Properties</key><dict><key>ConnectionSpeed</key>"
            "<integer>5000000000</integer><key>ConnectionType</key><string>USB</string><key>DeviceID</key><integer>4</integer>"
            "<key>SerialNumber</key><string>X1</string></dict></dict><dict><key>DeviceID</key><integer>9</integer>"
            "<key>Properties</key><dict><key>ConnectionType</key><string>Network</string><key>DeviceID</key><integer>9</integer>"
            "</dict></dict></array>");
        CHECK(devs.size() == 2 && devs[0].id == 4 && devs[0].connectionType == "USB" && devs[0].speedBps == 5000000000LL &&
              devs[0].serial == "X1" && devs[1].connectionType == "Network");
    }
}

// ---------------------------------------------------------------- fake usbmux daemon (USB cable)
// Plays Apple Mobile Device Service: lists one iPhone on USB once `attached`, answers Connect to the
// app's port and then hands the raw socket to the test, which plays the iPhone end of the tunnel.
struct FakeUsbmuxd {
    mbedtls_net_context listen;
    uint16_t port = 0;
    std::atomic<bool> attached{false}, running{true};
    std::atomic<int> connects{0}, badPorts{0};
    std::mutex mu;
    std::condition_variable cv;
    std::deque<int> tunnels;  // phone ends waiting to be used
    std::thread th;

    FakeUsbmuxd() {
        mbedtls_net_init(&listen);
        mbedtls_net_bind(&listen, "127.0.0.1", "0", MBEDTLS_NET_PROTO_TCP);
        sockaddr_in a{};
        socklen_t l = sizeof a;
        getsockname(listen.fd, (sockaddr*)&a, &l);
        port = ntohs(a.sin_port);
        th = std::thread([this] { run(); });
    }
    ~FakeUsbmuxd() {
        running = false;
        if (th.joinable()) th.join();
        mbedtls_net_free(&listen);
        for (int fd : tunnels) ::close(fd);
    }
    static uint32_t rd32(const uint8_t* p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }
    static void reply(mbedtls_net_context& c, const std::string& xml) {
        std::vector<uint8_t> pkt(16 + xml.size());
        uint32_t v[4] = {(uint32_t)pkt.size(), 1, 8, 1};
        for (int i = 0; i < 4; i++)
            for (int b = 0; b < 4; b++) pkt[i * 4 + b] = (uint8_t)(v[i] >> (8 * b));
        memcpy(&pkt[16], xml.data(), xml.size());
        mbedtls_net_send(&c, pkt.data(), pkt.size());
    }
    void run() {
        while (running) {
            if (mbedtls_net_poll(&listen, MBEDTLS_NET_POLL_READ, 100) <= 0) continue;
            mbedtls_net_context c;
            mbedtls_net_init(&c);
            if (mbedtls_net_accept(&listen, &c, nullptr, 0, nullptr)) continue;
            uint8_t h[16];
            size_t got = 0;
            while (got < 16) {
                int rc = mbedtls_net_recv_timeout(&c, h + got, 16 - got, 2000);
                if (rc <= 0) break;
                got += rc;
            }
            if (got < 16) { mbedtls_net_free(&c); continue; }
            std::string body(rd32(h) - 16, '\0');
            size_t b = 0;
            while (b < body.size()) {
                int rc = mbedtls_net_recv_timeout(&c, (uint8_t*)&body[b], body.size() - b, 2000);
                if (rc <= 0) break;
                b += rc;
            }
            std::string type;
            usbmux::plistString(body, "MessageType", type);
            if (type == "ListDevices") {
                std::string devs = attached ? "<dict><key>DeviceID</key><integer>7</integer><key>MessageType</key><string>Attached</string>"
                                              "<key>Properties</key><dict><key>ConnectionSpeed</key><integer>480000000</integer>"
                                              "<key>ConnectionType</key><string>USB</string><key>DeviceID</key><integer>7</integer>"
                                              "<key>SerialNumber</key><string>00008140-TEST</string></dict></dict>"
                                            : "";
                reply(c, "<plist version=\"1.0\"><dict><key>DeviceList</key><array>" + devs + "</array></dict></plist>");
                mbedtls_net_free(&c);
            } else if (type == "Connect") {
                int64_t dev = 0, pn = 0;
                usbmux::plistInt(body, "DeviceID", dev);
                usbmux::plistInt(body, "PortNumber", pn);
                bool ok = attached && dev == 7 && pn == ((47901 & 0xff) << 8 | 47901 >> 8);
                if (!ok) badPorts++;
                reply(c, "<plist version=\"1.0\"><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>" +
                             std::string(ok ? "0" : "3") + "</integer></dict></plist>");
                if (!ok) { mbedtls_net_free(&c); continue; }
                connects++;
                std::lock_guard<std::mutex> lk(mu);
                tunnels.push_back(c.fd);  // ownership moves to the test
                cv.notify_all();
            } else {
                mbedtls_net_free(&c);
            }
        }
    }
    int takeTunnel(int ms) {
        std::unique_lock<std::mutex> lk(mu);
        if (!cv.wait_for(lk, std::chrono::milliseconds(ms), [this] { return !tunnels.empty(); })) return -1;
        int fd = tunnels.front();
        tunnels.pop_front();
        return fd;
    }
};

// ---------------------------------------------------------------- integration tests
static void integrationTests() {
    FakeUsbmuxd usbd;
    setenv("ORION_USBMUXD", ("127.0.0.1:" + std::to_string(usbd.port)).c_str(), 1);
    fs::path home = fs::temp_directory_path() / ("orion-it-" + std::to_string(getpid()));
    fs::remove_all(home);
    PosixPlatform plat(home, /*autoApprove=*/true);
    Agent agent(plat);
    CHECK(agent.start(0, "127.0.0.1"));
    uint16_t port = agent.port();
    std::string fp = agent.fingerprint();
    ClientIdentity phone = makeRsaClientIdentity("Orion iPhone A");
    ClientIdentity stranger = makeRsaClientIdentity("Stranger");

    std::cout << "[it] pinning & unauthenticated access\n";
    {
        TestClient wrongPin(port, std::string(64, '0'), &phone);
        CHECK(!wrongPin.ok);  // MITM / wrong host is detected by the client
    }
    {
        TestClient noCert(port, fp, nullptr);
        CHECK(noCert.ok);
        json r = noCert.call({{"t", "hello"}, {"v", 1}});
        CHECK(r["t"] == "error" && r["code"] == "auth");
    }
    {
        TestClient c(port, fp, &stranger);
        json r = c.call({{"t", "hello"}, {"v", 1}});
        CHECK(r["t"] == "error" && r["code"] == "auth");  // not paired, no window
    }

    std::cout << "[it] pairing\n";
    PairingInfo pi = agent.openPairingWindow(120);
    CHECK(pi.qrUrl.find("fp=" + fp) != std::string::npos && pi.manualCode.size() == 9);
    std::string nonce = pi.qrUrl.substr(pi.qrUrl.find("&k=") + 3);
    {
        TestClient c(port, fp, &phone);
        json r = c.call({{"t", "pair.request"}, {"nonce", "wrong-nonce"}, {"deviceName", "iPhone"}});
        CHECK(r["t"] == "error" && r["code"] == "auth");
    }
    {
        TestClient c(port, fp, &phone);
        json r = c.call({{"t", "pair.request"}, {"nonce", nonce}, {"deviceName", "Tarun's iPhone"}, {"deviceId", "dev-1"}});
        CHECK(r["t"] == "pair.pending" && r["sas"] == plat.lastSas);
        CHECK(r["sas"] == crypto::pairingSas(fp, phone.fp, nonce));  // phone computes the same code
        Message m;
        CHECK(readMessage(c, m) == ReadResult::Ok && m.type() == "pair.ok");
        CHECK(m.h.value("sunshinePin", "").size() == 4 && m.h["hostId"] == agent.hostId());
        CHECK(plat.lastPinDevice == "Tarun's iPhone");
    }
    {
        TestClient c(port, fp, &stranger);  // replay of a consumed nonce
        json r = c.call({{"t", "pair.request"}, {"nonce", nonce}, {"deviceName", "evil"}});
        CHECK(r["t"] == "error");
    }
    // Manual code path + local decline.
    ClientIdentity phoneB = makeRsaClientIdentity("Orion iPhone B");
    pi = agent.openPairingWindow(120);
    plat.approve = false;
    {
        TestClient c(port, fp, &phoneB);
        std::string code = pi.manualCode;
        for (auto& ch : code) ch = (char)std::tolower(ch);  // case-insensitive entry
        json r = c.call({{"t", "pair.request"}, {"nonce", code}, {"deviceName", "B"}});
        CHECK(r["t"] == "pair.pending");
        Message m;
        CHECK(readMessage(c, m) == ReadResult::Ok && m.type() == "error");  // declined on PC
    }
    plat.approve = true;
    CHECK(agent.trustedDevices().size() == 1);
    {   // An already-trusted phone can pair again (e.g. after reinstalling the app).
        PairingInfo again = agent.openPairingWindow(120);
        std::string n2 = again.qrUrl.substr(again.qrUrl.find("&k=") + 3);
        TestClient c(port, fp, &phone);
        json r = c.call({{"t", "pair.request"}, {"nonce", n2}, {"deviceName", "Tarun's iPhone"}});
        CHECK(r["t"] == "pair.pending");
        Message m;
        CHECK(readMessage(c, m) == ReadResult::Ok && m.type() == "pair.ok");
        CHECK(agent.trustedDevices().size() == 1);
    }
    // Brute force guard closes the window after 5 bad codes.
    agent.openPairingWindow(120);
    for (int i = 0; i < 5; i++) {
        TestClient c(port, fp, &phoneB);
        c.call({{"t", "pair.request"}, {"nonce", "AAAA-AAAA"}});
    }
    CHECK(!agent.pairingWindowOpen());

    std::cout << "[it] session, epoch, idempotency\n";
    TestClient ctl(port, fp, &phone);
    CHECK(ctl.ok);
    json h = ctl.hello();
    CHECK(h["t"] == "hello.ok" && !ctl.sid.empty() && h["perms"].size() == 4);
    CHECK(ctl.call({{"t", "ping"}})["t"] == "pong");
    json p1 = ctl.call({{"t", "power.action"}, {"action", "lock"}, {"id", 500}});
    // The action runs just after the reply is sent (so the reply always reaches the phone): wait for it.
    for (int i = 0; i < 100 && plat.powerCalls < 1; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    CHECK(p1["acknowledged"] == true && plat.powerCalls == 1);
    json p2 = ctl.call({{"t", "power.action"}, {"action", "lock"}, {"id", 500}});  // duplicate delivery
    CHECK(p2["acknowledged"] == true && plat.powerCalls == 1);
    json st = ctl.call({{"t", "power.action"}, {"action", "lock"}, {"sid", "stale"}});
    CHECK(st["code"] == "stale" && plat.powerCalls == 1);
    CHECK(ctl.call({{"t", "power.action"}, {"action", "format-c"}})["code"] == "invalid");
    {
        json ns = ctl.call({{"t", "net.status"}, {"id", 501}});  // stats overlay: Wi-Fi band from the PC
        CHECK(ns["re"] == 501 && ns["wifi"]["band"] == "5 GHz" && ns["hotspot"]["on"] == false);
    }
    {
        // Clipboard sync: Unicode text both ways (in the body), 1 MB limit, UTF-8 check.
        std::string text = "Hello from iPhone \xE2\x9C\x93 \xE0\xA4\xA8\xE0\xA4\xAE\xE0\xA4\xB8\xE0\xA5\x8D\xE0\xA4\xA4\xE0\xA5\x87";
        auto bytes = [](const std::string& x) { return Bytes(x.begin(), x.end()); };
        CHECK(ctl.call({{"t", "clipboard.set"}}, bytes(text))["t"] == "ok");
        Message g = ctl.callFull({{"t", "clipboard.get"}});
        CHECK(g.h["t"] == "ok" && std::string(g.body.begin(), g.body.end()) == text && g.h["bytes"] == text.size());
        CHECK(ctl.call({{"t", "clipboard.set"}}, bytes("bad \xC0\xAF"))["code"] == "invalid");
        CHECK(ctl.call({{"t", "clipboard.set"}}, Bytes((1u << 20) + 1, 'x'))["code"] == "too_large");
        std::string big(300000, 'z');  // larger than a header could carry
        CHECK(ctl.call({{"t", "clipboard.set"}}, bytes(big))["t"] == "ok");
        Message g2 = ctl.callFull({{"t", "clipboard.get"}});
        CHECK(g2.body.size() == big.size());
        CHECK(ctl.call({{"t", "clipboard.set"}}, Bytes())["t"] == "ok");  // empty clears
    }
    {
        std::cout << "[it] USB cable tunnel (fake Apple Mobile Device Service)\n";
        CHECK(ctl.call({{"t", "net.status"}})["usb"]["attached"] == false);
        usbd.attached = true;
        int fd = usbd.takeTunnel(6000);  // the agent dials the iPhone app's port over the cable
        CHECK(fd >= 0 && usbd.badPorts == 0);
        if (fd >= 0) {
            TestClient cable(0, fp, &phone, 0, fd);  // same pinned TLS, end to end through the tunnel
            CHECK(cable.ok);
            json hh = cable.hello("files");
            CHECK(hh["t"] == "hello.ok");
            CHECK(cable.call({{"t", "ping"}})["t"] == "pong");
            for (int i = 0; i < 40 && !ctl.call({{"t", "net.status"}})["usb"]["ready"].get<bool>(); i++)
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            json us = ctl.call({{"t", "net.status"}})["usb"];
            CHECK(us["attached"] == true && us["ready"] == true && us["speedMbps"] == 480 && us["serial"] == "00008140-TEST");
            CHECK(usbd.connects >= 2);  // a spare tunnel is kept ready for the next connection
        }
        TestClient strangerCable(0, fp, &stranger, 0, usbd.takeTunnel(3000));  // cable doesn't bypass pairing
        CHECK(!strangerCable.ok || strangerCable.call({{"t", "hello"}, {"v", 1}})["t"] != "hello.ok");
        usbd.attached = false;
    }
    {
        // Parallel route probes open several control connections: each keeps a valid epoch.
        TestClient probe(port, fp, &phone);
        probe.hello();
        CHECK(probe.sid != ctl.sid);
        CHECK(probe.call({{"t", "power.action"}, {"action", "lock"}})["acknowledged"] == true);
        CHECK(ctl.call({{"t", "power.action"}, {"action", "lock"}})["acknowledged"] == true);
        CHECK(ctl.call({{"t", "power.action"}, {"action", "lock"}, {"sid", probe.sid}})["code"] == "stale");
        CHECK(plat.powerCalls == 3);
    }
    CHECK(ctl.call({{"t", "nope"}})["code"] == "invalid");
    CHECK(ctl.call({{"t", "privacy.set"}, {"active", true}})["code"] == "unsupported");  // honest on unsupported HW

    std::cout << "[it] upload: integrity, sanitizing, checksum failure\n";
    TestClient files(port, fp, &phone);
    files.hello("files");
    CHECK(files.call({{"t", "ping"}})["t"] == "pong");
    auto upload = [&](TestClient& c, const std::string& tid, const std::string& name, const Bytes& data, const std::string& sha,
                      size_t stopAfterChunks = SIZE_MAX) -> json {
        json acc = c.call({{"t", "file.offer"}, {"tid", tid}, {"name", name}, {"size", (uint64_t)data.size()}, {"sha256", sha},
                           {"dest", "downloads"}});
        if (acc["t"] != "file.accept") return acc;
        uint64_t off = acc["offset"];
        size_t chunks = 0;
        while (off < data.size()) {
            if (chunks++ == stopAfterChunks) return json{{"t", "stopped"}, {"offset", off}};
            size_t n = std::min<size_t>(kChunkSize, data.size() - off);
            c.send({{"t", "file.chunk"}, {"tid", tid}, {"offset", off}}, Bytes(data.begin() + off, data.begin() + off + n));
            off += n;
        }
        return c.call({{"t", "file.end"}, {"tid", tid}});
    };
    Bytes photo = randomData(5 * 1024 * 1024 + 123, 42);
    std::string photoSha = toHex(crypto::sha256(photo));
    json done = upload(files, "tid-photo-0001", "IMG_4242.HEIC", photo, photoSha);
    CHECK(done["t"] == "file.done" && done["sha256"] == photoSha);
    fs::path got = home / "files" / "downloads" / "IMG_4242.HEIC";
    CHECK(fs::exists(got) && fs::file_size(got) == photo.size() && fileSha(got) == photoSha);
    json done2 = upload(files, "tid-photo-0002", "IMG_4242.HEIC", photo, photoSha);  // duplicate name
    CHECK(done2["name"] == "IMG_4242 (1).HEIC");
    json evil = upload(files, "tid-evil-00001", "../../../evil.sh", Bytes{'h', 'i'}, toHex(crypto::sha256("hi", 2)));
    CHECK(evil["t"] == "file.done" && fs::exists(home / "files" / "downloads" / ".._.._.._evil.sh") && !fs::exists(home / "evil.sh"));
    json bad = upload(files, "tid-badsum-001", "x.bin", Bytes{'a', 'b'}, std::string(64, 'a'));
    CHECK(bad["code"] == "checksum" && !fs::exists(home / "files" / "downloads" / "x.bin"));
    json empty = upload(files, "tid-empty-0001", "empty.txt", Bytes{}, toHex(crypto::sha256("", 0)));
    CHECK(empty["t"] == "file.done" && fs::file_size(home / "files" / "downloads" / "empty.txt") == 0);
    {
        // iPhone categories land in Downloads sub-folders, keep original timestamps, verified on disk.
        Bytes clip = randomData(2 * 1024 * 1024 + 7, 7);
        std::string clipSha = toHex(crypto::sha256(clip));
        const int64_t shotMs = 1700000000123LL;  // 2023-11-14
        json acc = files.call({{"t", "file.offer"}, {"tid", "tid-iphvid-001"}, {"name", "IMG_0001.MOV"}, {"size", (uint64_t)clip.size()},
                               {"sha256", clipSha}, {"dest", "iphone-videos"}, {"created", shotMs}, {"modified", shotMs}});
        CHECK(acc["t"] == "file.accept");
        for (uint64_t off = 0; off < clip.size(); off += kChunkSize) {
            size_t n = std::min<size_t>(kChunkSize, clip.size() - off);
            files.send({{"t", "file.chunk"}, {"tid", "tid-iphvid-001"}, {"offset", off}}, Bytes(clip.begin() + off, clip.begin() + off + n));
        }
        json d = files.call({{"t", "file.end"}, {"tid", "tid-iphvid-001"}});
        fs::path v = home / "files" / "downloads" / "iPhone Videos" / "IMG_0001.MOV";
        CHECK(d["t"] == "file.done" && d["verifiedOnDisk"] == true && d["folder"] == "iPhone Videos");
        CHECK(fs::exists(v) && fileSha(v) == clipSha);
        struct stat st {};
        CHECK(stat(v.c_str(), &st) == 0 && (int64_t)st.st_mtime == shotMs / 1000);
        json img = upload(files, "tid-iphimg-001", "IMG_0002.HEIC", Bytes{'x'}, toHex(crypto::sha256("x", 1)));
        CHECK(img["t"] == "file.done");
        CHECK(files.call({{"t", "file.list"}, {"dir", "iphone-files"}, {"path", ""}})["t"] == "file.listing");
        CHECK(fs::is_directory(home / "files" / "downloads" / "iPhone Files"));
        // Single-pass streaming: checksum sent with file.end instead of the offer.
        Bytes big = randomData(3 * 1024 * 1024 + 99, 9);
        std::string bigSha = toHex(crypto::sha256(big));
        json acc2 = files.call({{"t", "file.offer"}, {"tid", "tid-stream-0001"}, {"name", "IMG_0003.MOV"}, {"size", (uint64_t)big.size()},
                                {"dest", "iphone-videos"}});
        CHECK(acc2["t"] == "file.accept" && acc2["offset"] == 0);
        for (uint64_t off = 0; off < big.size(); off += kChunkSize) {
            size_t n = std::min<size_t>(kChunkSize, big.size() - off);
            files.send({{"t", "file.chunk"}, {"tid", "tid-stream-0001"}, {"offset", off}}, Bytes(big.begin() + off, big.begin() + off + n));
        }
        CHECK(files.call({{"t", "file.end"}, {"tid", "tid-stream-0001"}})["code"] == "invalid");  // no checksum at all: refused
        json d2 = files.call({{"t", "file.end"}, {"tid", "tid-stream-0001"}, {"sha256", bigSha}});
        CHECK(d2["t"] == "file.done" && d2["sha256"] == bigSha && fileSha(home / "files" / "downloads" / "iPhone Videos" / "IMG_0003.MOV") == bigSha);
        // ...and a wrong end checksum discards the file.
        CHECK(files.call({{"t", "file.offer"}, {"tid", "tid-stream-0002"}, {"name", "bad.MOV"}, {"size", 1}, {"dest", "iphone-videos"}})["t"] ==
              "file.accept");
        files.send({{"t", "file.chunk"}, {"tid", "tid-stream-0002"}, {"offset", 0}}, Bytes{'z'});
        CHECK(files.call({{"t", "file.end"}, {"tid", "tid-stream-0002"}, {"sha256", std::string(64, 'b')}})["code"] == "checksum");
        CHECK(!fs::exists(home / "files" / "downloads" / "iPhone Videos" / "bad.MOV"));
        CHECK(files.call({{"t", "file.reveal"}, {"dir", "iphone-videos"}, {"path", "IMG_0003.MOV"}})["code"] == "unsupported");  // no desktop here
        CHECK(files.call({{"t", "file.reveal"}, {"dir", "iphone-videos"}, {"path", "../../x"}})["code"] != "ok");
        CHECK(files.call({{"t", "file.offer"}, {"tid", "tid-badkey-001"}, {"name", "a"}, {"size", 1}, {"sha256", std::string(64, 'a')},
                          {"dest", "iphone-../../etc"}})["code"] == "permission");
    }
    CHECK(files.call({{"t", "file.offer"}, {"tid", "x"}, {"name", "a"}, {"size", 1}, {"sha256", std::string(64, 'a')}})["code"] == "invalid");
    CHECK(files.call({{"t", "file.offer"}, {"tid", "tid-huge-00001"}, {"name", "a"}, {"size", (uint64_t)1 << 60},
                      {"sha256", std::string(64, 'a')}})["code"] == "no_space");

    std::cout << "[it] segmented upload over two connections at once (cable + Wi-Fi)\n";
    {
        const size_t blk = 64 * 1024;
        Bytes vid = randomData(blk * 9 + 777, 21);  // 10 blocks, short tail
        std::string vsha = toHex(crypto::sha256(vid));
        TestClient a(port, fp, &phone), b(port, fp, &phone);
        a.hello("files");
        b.hello("files");
        json o = a.call({{"t", "file.seg.open"}, {"tid", "tid-seg-000001"}, {"name", "IMG_9001.MOV"}, {"size", (uint64_t)vid.size()},
                         {"block", blk}, {"dest", "iphone-videos"}, {"created", 1700000000000LL}});
        CHECK(o["t"] == "file.seg.ready" && o["missing"] == json::array({json::array({0, 9})}));
        auto blockOf = [&](size_t i) { return Bytes(vid.begin() + i * blk, vid.begin() + std::min(vid.size(), (i + 1) * blk)); };
        // Out of order, split across both connections; block 6 held back.
        for (size_t i : {9, 0, 4, 2, 8}) a.send({{"t", "file.seg.chunk"}, {"tid", "tid-seg-000001"}, {"offset", i * blk}}, blockOf(i));
        for (size_t i : {1, 3, 5, 7}) b.send({{"t", "file.seg.chunk"}, {"tid", "tid-seg-000001"}, {"offset", i * blk}}, blockOf(i));
        b.call({{"t", "ping"}});
        a.call({{"t", "ping"}});
        json inc = a.call({{"t", "file.seg.end"}, {"tid", "tid-seg-000001"}, {"sha256", vsha}});
        CHECK(inc["t"] == "file.seg.incomplete" && inc["missing"] == json::array({json::array({6, 6})}));
        // A reconnect/second route asking again sees exactly what is missing.
        json again = b.call({{"t", "file.seg.open"}, {"tid", "tid-seg-000001"}, {"name", "IMG_9001.MOV"}, {"size", (uint64_t)vid.size()},
                             {"block", blk}, {"dest", "iphone-videos"}});
        CHECK(again["missing"] == json::array({json::array({6, 6})}));
        // Bad offsets / lengths are refused.
        CHECK(b.call({{"t", "file.seg.chunk"}, {"id", 9001}, {"tid", "tid-seg-000001"}, {"offset", 5}}, Bytes(10, 1))["t"] == "error");
        b.send({{"t", "file.seg.chunk"}, {"tid", "tid-seg-000001"}, {"offset", 6 * blk}}, blockOf(6));
        b.call({{"t", "ping"}});
        json done = a.call({{"t", "file.seg.end"}, {"tid", "tid-seg-000001"}, {"sha256", vsha}});
        CHECK(done["t"] == "file.done" && done["verifiedOnDisk"] == true && done["size"] == vid.size());
        fs::path got = home / "files" / "downloads" / "iPhone Videos" / "IMG_9001.MOV";
        CHECK(fs::exists(got) && fileSha(got) == vsha);
        // Wrong checksum: discarded, nothing left behind.
        Bytes small = randomData(blk + 5, 22);
        a.call({{"t", "file.seg.open"}, {"tid", "tid-seg-000002"}, {"name", "bad.MOV"}, {"size", (uint64_t)small.size()}, {"block", blk},
                {"dest", "iphone-videos"}});
        a.send({{"t", "file.seg.chunk"}, {"tid", "tid-seg-000002"}, {"offset", 0}}, Bytes(small.begin(), small.begin() + blk));
        a.send({{"t", "file.seg.chunk"}, {"tid", "tid-seg-000002"}, {"offset", blk}}, Bytes(small.begin() + blk, small.end()));
        CHECK(a.call({{"t", "file.seg.end"}, {"tid", "tid-seg-000002"}, {"sha256", std::string(64, 'c')}})["code"] == "checksum");
        CHECK(!fs::exists(home / "files" / "downloads" / "iPhone Videos" / "bad.MOV"));
        CHECK(a.call({{"t", "file.seg.open"}, {"tid", "tid-seg-000003"}, {"name", "x"}, {"size", 10}, {"block", 1}})["code"] == "invalid");
        CHECK(a.call({{"t", "file.seg.cancel"}, {"tid", "tid-seg-000002"}})["t"] == "ok");
    }

    std::cout << "[it] deferred verification: send everything first, verify the batch at the end\n";
    {
        TestClient c(port, fp, &phone);
        c.hello("files");
        Bytes v1 = randomData(300000, 31), v2 = randomData(5 * 65536 + 3, 32);
        std::string s1 = toHex(crypto::sha256(v1)), s2 = toHex(crypto::sha256(v2));
        CHECK(c.call({{"t", "file.offer"}, {"tid", "tid-defer-0001"}, {"name", "IMG_7001.MOV"}, {"size", (uint64_t)v1.size()},
                      {"dest", "iphone-videos"}})["t"] == "file.accept");
        c.send({{"t", "file.chunk"}, {"tid", "tid-defer-0001"}, {"offset", 0}}, v1);
        json d1 = c.call({{"t", "file.end"}, {"tid", "tid-defer-0001"}, {"sha256", s1}, {"deferVerify", true}});
        CHECK(d1["t"] == "file.done" && d1["verifiedOnDisk"] == false && d1["name"] == "IMG_7001.MOV");
        c.call({{"t", "file.seg.open"}, {"tid", "tid-defer-0002"}, {"name", "IMG_7002.MOV"}, {"size", (uint64_t)v2.size()},
                {"block", 65536}, {"dest", "iphone-videos"}});
        for (size_t o = 0; o < v2.size(); o += 65536)
            c.send({{"t", "file.seg.chunk"}, {"tid", "tid-defer-0002"}, {"offset", o}},
                   Bytes(v2.begin() + o, v2.begin() + std::min(v2.size(), o + 65536)));
        json d2 = c.call({{"t", "file.seg.end"}, {"tid", "tid-defer-0002"}, {"sha256", s2}, {"deferVerify", true}});
        CHECK(d2["t"] == "file.done" && d2["verifiedOnDisk"] == false);
        // The batch check at the end.
        auto verify = [&](const std::string& name, const std::string& sha, size_t size) {
            return c.call({{"t", "file.verify"}, {"dest", "iphone-videos"}, {"name", name}, {"sha256", sha}, {"size", size}});
        };
        CHECK(verify("IMG_7001.MOV", s1, v1.size())["verified"] == true);
        CHECK(verify("IMG_7002.MOV", s2, v2.size())["verified"] == true);
        // A corrupted copy is caught; names can't escape the folder.
        fs::path f1 = home / "files" / "downloads" / "iPhone Videos" / "IMG_7001.MOV";
        { std::fstream f(f1, std::ios::in | std::ios::out | std::ios::binary); f.seekp(1000); f.put('X'); }
        json bad = verify("IMG_7001.MOV", s1, v1.size());
        CHECK(bad["verified"] == false && bad["reason"] == "checksum");
        CHECK(verify("missing.MOV", s1, 10)["reason"] == "missing");
        CHECK(verify("../../etc/passwd", s1, 10)["code"] == "invalid");
        CHECK(c.call({{"t", "file.verify"}, {"dest", "../x"}, {"name", "a"}, {"sha256", s1}, {"size", 1}})["code"] != "ok");
    }

    std::cout << "[it] batch helpers: free space, files already on the PC, many small files on one connection\n";
    {
        TestClient c(port, fp, &phone);
        c.hello("files");
        json sp = c.call({{"t", "file.space"}, {"dest", "iphone-videos"}});
        CHECK(sp["t"] == "ok" && sp["free"].get<uint64_t>() > 0 && sp["total"].get<uint64_t>() >= sp["free"].get<uint64_t>());
        // 60 small originals back to back (600 KB-class videos): no per-file wait, all verify.
        std::vector<std::pair<std::string, std::string>> sent;
        for (int i = 0; i < 60; i++) {
            Bytes v = randomData(1000 + i * 977, 100 + i);
            std::string sha = toHex(crypto::sha256(v)), tid = "tid-small-" + std::to_string(1000 + i);
            std::string name = "IMG_8" + std::to_string(100 + i) + ".MOV";
            CHECK(c.call({{"t", "file.offer"}, {"tid", tid}, {"name", name}, {"size", (uint64_t)v.size()}, {"dest", "iphone-videos"}})["t"] ==
                  "file.accept");
            c.send({{"t", "file.chunk"}, {"tid", tid}, {"offset", 0}}, v);
            json d = c.call({{"t", "file.end"}, {"tid", tid}, {"sha256", sha}, {"deferVerify", true}});
            CHECK(d["t"] == "file.done" && d["name"] == name);
            sent.push_back({name, sha});
        }
        int ok = 0;
        for (int i = 0; i < 60; i++)
            ok += c.call({{"t", "file.verify"}, {"dest", "iphone-videos"}, {"name", sent[i].first}, {"sha256", sent[i].second},
                          {"size", 1000 + i * 977}})["verified"] == true;
        CHECK(ok == 60);
        json files = json::array();
        files.push_back({{"name", "IMG_8100.MOV"}, {"size", 1000}});          // there, same size
        files.push_back({{"name", "IMG_8101.MOV"}, {"size", 5}});             // there, other size
        files.push_back({{"name", "IMG_9999.MOV"}, {"size", 10}});            // not there
        files.push_back({{"name", "../IMG_8100.MOV"}, {"size", 1000}});       // never outside the folder
        json have = c.call({{"t", "file.have"}, {"dest", "iphone-videos"}, {"files", files}});
        CHECK(have["have"] == json::array({true, false, false, false}));
        CHECK(have["names"][0] == "IMG_8100.MOV" && have["names"][2] == "");
        {  // a copy saved under a numbered name counts too
            Bytes v = randomData(4321, 9);
            std::string sha = toHex(crypto::sha256(v));
            for (const char* tid : {"tid-dupe-0001", "tid-dupe-0002"}) {
                c.call({{"t", "file.offer"}, {"tid", tid}, {"name", "IMG_8200.MOV"}, {"size", (uint64_t)v.size()}, {"dest", "iphone-videos"}});
                c.send({{"t", "file.chunk"}, {"tid", tid}, {"offset", 0}}, Bytes(4321, 1));
                c.call({{"t", "file.end"}, {"tid", tid}, {"sha256", toHex(crypto::sha256(Bytes(4321, 1)))}, {"deferVerify", true}});
            }
            json f2 = json::array();
            f2.push_back({{"name", "IMG_8200.MOV"}, {"size", 4321}});
            CHECK(c.call({{"t", "file.have"}, {"dest", "iphone-videos"}, {"files", f2}})["names"][0] == "IMG_8200.MOV");
            fs::remove(home / "files" / "downloads" / "iPhone Videos" / "IMG_8200.MOV");
            CHECK(c.call({{"t", "file.have"}, {"dest", "iphone-videos"}, {"files", f2}})["names"][0] == "IMG_8200 (1).MOV");
            (void)sha;
        }
        CHECK(c.call({{"t", "file.have"}, {"dest", "iphone-videos"}})["code"] == "invalid");
    }

    std::cout << "[it] a mixed batch over 6 parallel lanes (tiny, medium and split big videos), then the batch check\n";
    {
        struct F {
            std::string name, tid, sha;
            size_t size;
            uint32_t seed;
        };
        std::vector<F> files;
        int n = 0;
        auto add = [&](size_t size, int count) {
            for (int i = 0; i < count; i++, n++)
                files.push_back({"MIX_" + std::to_string(1000 + n) + ".MOV", "tid-mix-" + std::to_string(100000 + n), "", size, (uint32_t)(500 + n)});
        };
        add(600 * 1000 + 13, 40);      // 600 KB clips
        add(7 * 1000 * 1000 + 1, 8);   // 7 MB
        add(25 * 1000 * 1000 + 3, 2);  // 25 MB
        add(40 * 1000 * 1000 + 7, 2);  // big: split into blocks over two connections
        // Mix the order like a real library.
        std::mt19937 rng(7);
        std::shuffle(files.begin(), files.end(), rng);
        std::atomic<size_t> next{0};
        std::atomic<int> okCount{0}, errCount{0};
        std::vector<std::string> shas(files.size());
        std::mutex claimMu;
        std::vector<bool> taken(files.size(), false);
        const size_t big = 32ull << 20;
        auto t0 = std::chrono::steady_clock::now();
        auto lane = [&](int li) {
            try {
                TestClient c(port, fp, &phone);
                c.hello("files");
                for (;;) {
                    size_t idx = files.size();
                    {
                        std::lock_guard<std::mutex> lk(claimMu);
                        for (size_t i = 0; i < files.size(); i++)
                            if (!taken[i] && (li < 3 || files[i].size < big)) {
                                taken[i] = true;
                                idx = i;
                                break;
                            }
                    }
                    if (idx == files.size()) return;
                    const F& f = files[idx];
                    Bytes data = randomData(f.size, f.seed);
                    std::string sha = toHex(crypto::sha256(data));
                    shas[idx] = sha;
                    json done;
                    if (f.size >= big) {
                        TestClient other(port, fp, &phone);  // the second route
                        other.hello("files");
                        c.call({{"t", "file.seg.open"}, {"tid", f.tid}, {"name", f.name}, {"size", (uint64_t)f.size}, {"block", (uint64_t)kChunkSize},
                                {"dest", "iphone-videos"}});
                        size_t i = 0;
                        for (size_t o = 0; o < f.size; o += kChunkSize, i++) {
                            Bytes blk(data.begin() + o, data.begin() + std::min(f.size, o + kChunkSize));
                            (i % 2 ? other : c).send({{"t", "file.seg.chunk"}, {"tid", f.tid}, {"offset", (uint64_t)o}}, blk);
                        }
                        other.call({{"t", "ping"}});
                        done = c.call({{"t", "file.seg.end"}, {"tid", f.tid}, {"sha256", sha}, {"deferVerify", true}});
                    } else {
                        json acc = c.call({{"t", "file.offer"}, {"tid", f.tid}, {"name", f.name}, {"size", (uint64_t)f.size}, {"dest", "iphone-videos"}});
                        if (acc["t"] != "file.accept") throw std::runtime_error("offer refused: " + acc.dump());
                        for (size_t o = 0; o < f.size; o += kChunkSize)
                            c.send({{"t", "file.chunk"}, {"tid", f.tid}, {"offset", (uint64_t)o}},
                                   Bytes(data.begin() + o, data.begin() + std::min(f.size, o + kChunkSize)));
                        done = c.call({{"t", "file.end"}, {"tid", f.tid}, {"sha256", sha}, {"deferVerify", true}});
                    }
                    if (done["t"] == "file.done" && done["name"] == f.name && done["verifiedOnDisk"] == false) okCount++; else {
                        errCount++;
                        std::cerr << "lane " << li << " " << f.name << ": " << done.dump() << "\n";
                    }
                }
            } catch (const std::exception& e) {
                errCount++;
                std::cerr << "lane " << li << " failed: " << e.what() << "\n";
            }
        };
        std::vector<std::thread> lanes;
        for (int li = 0; li < 6; li++) lanes.emplace_back(lane, li);
        for (auto& t : lanes) t.join();
        double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        size_t total = 0;
        for (auto& f : files) total += f.size;
        std::cout << "    " << files.size() << " files, " << total / 1000000 << " MB in " << secs << " s (" << (total / 1e6 / secs)
                  << " MB/s through TLS on this machine)\n";
        CHECK(okCount == (int)files.size() && errCount == 0);
        // The batch check at the end: every file read back from disk and compared.
        TestClient v(port, fp, &phone);
        v.hello("files");
        int verified = 0;
        auto tv = std::chrono::steady_clock::now();
        for (size_t i = 0; i < files.size(); i++)
            verified += v.call({{"t", "file.verify"}, {"dest", "iphone-videos"}, {"name", files[i].name}, {"sha256", shas[i]},
                                {"size", (uint64_t)files[i].size}})["verified"] == true;
        std::cout << "    batch check: " << verified << "/" << files.size() << " verified in "
                  << std::chrono::duration<double>(std::chrono::steady_clock::now() - tv).count() << " s\n";
        CHECK(verified == (int)files.size());
    }

    std::cout << "[unit] SHA-256 known answers (incremental == one-shot)\n";
    {
        CHECK(toHex(crypto::sha256(Bytes{})) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        Bytes abc{'a', 'b', 'c'};
        CHECK(toHex(crypto::sha256(abc)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        Bytes big = randomData(3 * 1000 * 1000 + 7, 77);
        crypto::Sha256 h;
        for (size_t o = 0; o < big.size(); o += 999983) h.update(big.data() + o, std::min<size_t>(999983, big.size() - o));
        CHECK(h.finishHex() == toHex(crypto::sha256(big)));
    }

    std::cout << "[it] upload resume after connection loss\n";
    Bytes video = randomData(7 * kChunkSize + 5, 7);
    std::string videoSha = toHex(crypto::sha256(video));
    {
        TestClient c1(port, fp, &phone);
        c1.hello("files");
        json s1 = upload(c1, "tid-video-0001", "Forest_scene.mov", video, videoSha, 3);
        CHECK(s1["t"] == "stopped");
        c1.call({{"t", "ping"}});  // make sure chunks were processed before dropping
    }  // connection dropped mid-transfer
    {
        TestClient c2(port, fp, &phone);
        c2.hello("files");
        json acc = c2.call({{"t", "file.offer"}, {"tid", "tid-video-0001"}, {"name", "Forest_scene.mov"}, {"size", (uint64_t)video.size()},
                            {"sha256", videoSha}, {"dest", "downloads"}});
        CHECK(acc["t"] == "file.accept" && acc["offset"] == 3 * kChunkSize);
        json fin = upload(c2, "tid-video-0001", "Forest_scene.mov", video, videoSha);
        CHECK(fin["t"] == "file.done" && fileSha(home / "files" / "downloads" / "Forest_scene.mov") == videoSha);
    }

    std::cout << "[it] download + listing\n";
    {
        TestClient c(port, fp, &phone);
        c.hello("files");
        json lst = c.call({{"t", "file.list"}, {"dir", "downloads"}});
        CHECK(lst["t"] == "file.listing" && lst["entries"].size() >= 4);
        CHECK(c.call({{"t", "file.list"}, {"dir", "downloads"}, {"path", ".."}})["code"] == "invalid");
        CHECK(c.call({{"t", "file.list"}, {"dir", "system32"}})["code"] == "not_found");
        json start = c.call({{"t", "file.get"}, {"dir", "downloads"}, {"path", "IMG_4242.HEIC"}, {"tid", "tid-dl-000001"}, {"offset", 1000}});
        CHECK(start["t"] == "file.start" && start["size"] == photo.size());
        Bytes recv(photo.begin(), photo.begin() + 1000);
        Message m;
        std::string eofSha;
        while (readMessage(c, m) == ReadResult::Ok) {
            if (m.type() == "file.data") {
                CHECK(m.h["offset"] == recv.size());
                recv.insert(recv.end(), m.body.begin(), m.body.end());
            } else {
                eofSha = m.h.value("sha256", "");
                break;
            }
        }
        CHECK(recv == photo && eofSha == photoSha);
    }

    std::cout << "[it] bounded memory on a large upload\n";
    {
        size_t mb = (getenv("ORION_BIG_TEST_MB") ? std::stoul(getenv("ORION_BIG_TEST_MB")) : 512) / (kChunkSize >> 20);  // chunks
        TestClient c(port, fp, &phone);
        c.hello("files");
        long rss0 = rssKb();
        // Stream a deterministic pattern without holding the whole file in memory.
        Bytes chunk = randomData(kChunkSize, 99);
        crypto::Sha256 h;
        for (size_t i = 0; i < mb; i++) h.update(chunk.data(), chunk.size());
        std::string sha = h.finishHex();
        uint64_t size = (uint64_t)mb * kChunkSize;
        json acc = c.call({{"t", "file.offer"}, {"tid", "tid-large-0001"}, {"name", "big.bin"}, {"size", size}, {"sha256", sha}});
        CHECK(acc["t"] == "file.accept");
        auto t0 = std::chrono::steady_clock::now();
        for (size_t i = 0; i < mb; i++) c.send({{"t", "file.chunk"}, {"tid", "tid-large-0001"}, {"offset", (uint64_t)i * kChunkSize}}, chunk);
        json fin = c.call({{"t", "file.end"}, {"tid", "tid-large-0001"}});
        double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        long rss1 = rssKb();
        CHECK(fin["t"] == "file.done" && fin["sha256"] == sha);
#if !defined(__SANITIZE_ADDRESS__)
        CHECK(rss1 - rss0 < 64 * 1024);  // < 64 MB growth for a multi-hundred-MB transfer
#endif
        std::cout << "    " << mb * (kChunkSize >> 20) << " MiB over loopback TLS in " << secs << " s (" << (mb * (kChunkSize >> 20) / secs) << " MiB/s), RSS delta "
                  << (rss1 - rss0) / 1024 << " MiB\n";
        fs::remove(home / "files" / "downloads" / "big.bin");
    }

    std::cout << "[it] concurrency, TLS 1.2 client, malformed input\n";
    {
        std::vector<std::thread> ths;
        std::atomic<int> okCount{0};
        for (int i = 0; i < 8; i++)
            ths.emplace_back([&] {
                TestClient c(port, fp, &phone);
                c.hello("files");
                for (int k = 0; k < 20; k++)
                    if (c.call({{"t", "ping"}})["t"] == "pong") okCount++;
            });
        for (auto& t : ths) t.join();
        CHECK(okCount == 160);
        TestClient t12(port, fp, &phone, MBEDTLS_SSL_VERSION_TLS1_2);
        CHECK(t12.ok && t12.hello("files")["t"] == "hello.ok");
        TestClient junk(port, fp, &phone);
        junk.hello("files");
        uint8_t garbage[] = {0x00, 0x00, 0x00, 0x05, 0x00, 0x03, 'a', 'b', 'c'};
        junk.writeAll(garbage, sizeof garbage);
        Message m;
        CHECK(readMessage(junk, m) == ReadResult::Ok && m.h["code"] == "invalid");
    }

    std::cout << "[it] revoke\n";
    {
        TestClient c(port, fp, &phone);
        c.hello();
        CHECK(c.call({{"t", "devices.list"}})["devices"].size() == 1);
        CHECK(c.call({{"t", "pair.revoke"}})["t"] == "ok");
        TestClient again(port, fp, &phone);
        CHECK(again.call({{"t", "hello"}, {"v", 1}})["code"] == "auth");
    }
    agent.stop();
    fs::remove_all(home);
}

int main() {
    if (!crypto::init()) {
        std::cerr << "crypto init failed\n";
        return 2;
    }
    unitTests();
    integrationTests();
    std::cout << "\n" << g_pass << " passed, " << g_fail << " failed\n";
    return g_fail ? 1 : 0;
}
