#include "usbmux.hpp"

#include <mbedtls/net_sockets.h>

#include <chrono>
#include <cstdlib>
#include <cstring>

#include "tls.hpp"
#include "util.hpp"

namespace orion {
namespace usbmux {

Daemon Daemon::fromEnv() {
    Daemon d;
    if (const char* e = std::getenv("ORION_USBMUXD")) {
        std::string s = e;
        auto c = s.rfind(':');
        if (c != std::string::npos) {
            d.host = s.substr(0, c);
            d.port = s.substr(c + 1);
        }
    }
    return d;
}

static std::string xmlEscape(const std::string& s) {
    std::string o;
    for (char ch : s) {
        if (ch == '&') o += "&amp;";
        else if (ch == '<') o += "&lt;";
        else if (ch == '>') o += "&gt;";
        else o += ch;
    }
    return o;
}

std::string plistDict(const std::vector<std::pair<std::string, std::string>>& strings,
                      const std::vector<std::pair<std::string, int64_t>>& ints) {
    std::string x =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n";
    for (auto& [k, v] : strings) x += "\t<key>" + xmlEscape(k) + "</key>\n\t<string>" + xmlEscape(v) + "</string>\n";
    for (auto& [k, v] : ints) x += "\t<key>" + xmlEscape(k) + "</key>\n\t<integer>" + std::to_string(v) + "</integer>\n";
    x += "</dict>\n</plist>\n";
    return x;
}

// Value element right after <key>key</key> (whitespace skipped). Flat lookups are enough here.
static bool valueAfterKey(const std::string& xml, const std::string& key, const std::string& tag, std::string& out) {
    std::string k = "<key>" + key + "</key>";
    size_t p = xml.find(k);
    if (p == std::string::npos) return false;
    p += k.size();
    while (p < xml.size() && (xml[p] == ' ' || xml[p] == '\t' || xml[p] == '\r' || xml[p] == '\n')) p++;
    std::string open = "<" + tag + ">", close = "</" + tag + ">";
    if (xml.compare(p, open.size(), open) != 0) return false;
    p += open.size();
    size_t e = xml.find(close, p);
    if (e == std::string::npos) return false;
    out = xml.substr(p, e - p);
    return true;
}

bool plistInt(const std::string& xml, const std::string& key, int64_t& out) {
    std::string v;
    if (!valueAfterKey(xml, key, "integer", v)) return false;
    char* end = nullptr;
    long long n = std::strtoll(v.c_str(), &end, 10);
    if (end == v.c_str()) return false;
    out = n;
    return true;
}

bool plistString(const std::string& xml, const std::string& key, std::string& out) {
    return valueAfterKey(xml, key, "string", out);
}

std::vector<Device> parseDeviceList(const std::string& xml) {
    // DeviceList is an array of {DeviceID, MessageType, Properties:{ConnectionSpeed, ConnectionType,
    // DeviceID, ..., SerialNumber}}. Each Properties dict is flat, so parse each one on its own.
    std::vector<Device> out;
    const std::string pk = "<key>Properties</key>";
    size_t p = 0;
    while ((p = xml.find(pk, p)) != std::string::npos) {
        size_t s = xml.find("<dict>", p);
        size_t e = s == std::string::npos ? s : xml.find("</dict>", s);
        if (e == std::string::npos) break;
        std::string props = xml.substr(s, e - s);
        Device d;
        int64_t id = 0, speed = 0;
        if (plistInt(props, "DeviceID", id)) {
            d.id = (int)id;
            plistString(props, "SerialNumber", d.serial);
            plistString(props, "ConnectionType", d.connectionType);
            if (plistInt(props, "ConnectionSpeed", speed)) d.speedBps = speed;
            out.push_back(d);
        }
        p = e;
    }
    return out;
}

namespace {

struct Net {
    mbedtls_net_context ctx;
    Net() { mbedtls_net_init(&ctx); }
    ~Net() { mbedtls_net_free(&ctx); }
    int release() {
        int fd = ctx.fd;
        ctx.fd = -1;
        return fd;
    }
};

bool sendAll(Net& n, const uint8_t* p, size_t len) {
    while (len > 0) {
        int rc = mbedtls_net_send(&n.ctx, p, len);
        if (rc <= 0) return false;
        p += rc;
        len -= (size_t)rc;
    }
    return true;
}

bool recvAll(Net& n, uint8_t* p, size_t len, uint32_t timeoutMs) {
    while (len > 0) {
        int rc = mbedtls_net_recv_timeout(&n.ctx, p, len, timeoutMs);
        if (rc <= 0) return false;
        p += rc;
        len -= (size_t)rc;
    }
    return true;
}

void put32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
uint32_t get32(const uint8_t* p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }

// usbmux framing: 16-byte little-endian header {length, version 1, message 8 = plist, tag}.
bool exchange(Net& n, const std::string& plist, std::string& reply) {
    std::vector<uint8_t> pkt(16 + plist.size());
    put32(&pkt[0], (uint32_t)pkt.size());
    put32(&pkt[4], 1);
    put32(&pkt[8], 8);
    put32(&pkt[12], 1);
    memcpy(&pkt[16], plist.data(), plist.size());
    if (!sendAll(n, pkt.data(), pkt.size())) return false;
    uint8_t h[16];
    if (!recvAll(n, h, 16, 3000)) return false;
    uint32_t len = get32(h);
    if (len < 16 || len > (4u << 20)) return false;
    std::string body(len - 16, '\0');
    if (len > 16 && !recvAll(n, (uint8_t*)body.data(), body.size(), 3000)) return false;
    reply = std::move(body);
    return true;
}

bool open(const Daemon& d, Net& n) {
    return mbedtls_net_connect(&n.ctx, d.host.c_str(), d.port.c_str(), MBEDTLS_NET_PROTO_TCP) == 0;
}

}  // namespace

bool listDevices(const Daemon& d, std::vector<Device>& out, std::string* err) {
    Net n;
    if (!open(d, n)) {
        if (err) *err = "Apple Mobile Device Service not reachable (install iTunes or Apple Devices)";
        return false;
    }
    std::string reply;
    if (!exchange(n, plistDict({{"MessageType", "ListDevices"}, {"ClientVersionString", "orion"}, {"ProgName", "Orion"}}, {}), reply)) {
        if (err) *err = "no answer from Apple Mobile Device Service";
        return false;
    }
    out = parseDeviceList(reply);
    return true;
}

int connectToDevice(const Daemon& d, int deviceId, uint16_t port, int* result) {
    Net n;
    if (result) *result = -1;
    if (!open(d, n)) return -1;
    // PortNumber is sent in network byte order (a quirk of the protocol).
    int64_t portBE = ((port & 0xff) << 8) | (port >> 8);
    std::string reply;
    if (!exchange(n, plistDict({{"MessageType", "Connect"}, {"ClientVersionString", "orion"}, {"ProgName", "Orion"}},
                               {{"DeviceID", deviceId}, {"PortNumber", portBE}}),
                  reply))
        return -1;
    int64_t num = -1;
    plistInt(reply, "Number", num);
    if (result) *result = (int)num;
    if (num != 0) return -1;
    return n.release();  // from here on the socket is a raw pipe to the iPhone's port
}

}  // namespace usbmux

UsbLink::UsbLink(TlsServer& server, usbmux::Daemon d, uint16_t phonePort)
    : server_(server), daemon_(std::move(d)), phonePort_(phonePort) {}

UsbLink::~UsbLink() { stop(); }

void UsbLink::start() {
    if (running_.exchange(true)) return;
    thread_ = std::thread([this] { loop(); });
}

void UsbLink::stop() {
    if (!running_.exchange(false)) return;
    {
        std::lock_guard<std::mutex> wl(wakeMu_);
        used_ = true;
    }
    wake_.notify_all();
    if (thread_.joinable()) thread_.join();
}

nlohmann::json UsbLink::status() const {
    std::lock_guard<std::mutex> lk(mu_);
    return {{"attached", attached_},
            {"ready", attached_ && spare_.load() > 0},
            {"serial", current_.serial},
            {"speedMbps", current_.speedBps / 1000000},
            {"service", daemonSeen_}};
}

static constexpr int kSpareTunnels = 4;

void UsbLink::loop() {
    bool loggedRefused = false;
    std::string lastSerial;
    while (running_) {
        std::vector<usbmux::Device> devs;
        std::string err;
        bool ok = usbmux::listDevices(daemon_, devs, &err);
        usbmux::Device usb;
        bool found = false;
        for (auto& d : devs)
            if (d.connectionType == "USB") { usb = d; found = true; break; }
        {
            std::lock_guard<std::mutex> lk(mu_);
            daemonSeen_ = ok;
            attached_ = found;
            current_ = found ? usb : usbmux::Device{};
        }
        if (found && usb.serial != lastSerial) {
            OLOGI("usb: iPhone connected by cable (%lld Mbit/s link)", (long long)(usb.speedBps / 1000000));
            lastSerial = usb.serial;
            loggedRefused = false;
        } else if (!found && !lastSerial.empty()) {
            OLOGI("usb: iPhone cable unplugged");
            lastSerial.clear();
        }
        // Keep four spare tunnels open to the app while it's running (it listens only while open):
        // parallel transfer lanes each take one, and a used one is replaced immediately.
        while (found && running_ && spare_.load() < kSpareTunnels) {
            int code = -1;
            int fd = usbmux::connectToDevice(daemon_, usb.id, phonePort_, &code);
            if (fd < 0) {
                if (!loggedRefused) OLOGD("usb: Orion not listening on the iPhone yet (usbmux %d)", code);
                loggedRefused = true;
                break;
            }
            loggedRefused = false;
            spare_++;
            if (!server_.adoptSocket(fd, "usb-cable", [this] {
                    spare_--;
                    {
                        std::lock_guard<std::mutex> wl(wakeMu_);
                        used_ = true;
                    }
                    wake_.notify_all();
                })) {
                spare_--;
                break;
            }
        }
        std::unique_lock<std::mutex> lk(wakeMu_);
        wake_.wait_for(lk, std::chrono::milliseconds(1500), [this] { return !running_ || used_; });
        used_ = false;
    }
}

}  // namespace orion
