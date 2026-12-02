#include "tls.hpp"

#include <mbedtls/error.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>

#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

#include <cstring>

#include "crypto.hpp"

namespace orion {

static std::string mbedErr(int rc) {
    char buf[160];
    mbedtls_strerror(rc, buf, sizeof buf);
    return buf;
}

// Accept self-signed client certificates at the TLS layer; identity is decided by the
// application from the certificate fingerprint (trust store). This is pinning, not "trust all".
static int acceptAnyChain(void*, mbedtls_x509_crt*, int, uint32_t* flags) {
    *flags = 0;
    return 0;
}

struct TlsServer::Impl {
    mbedtls_net_context listen;
    mbedtls_ssl_config conf;
    mbedtls_x509_crt cert;
    mbedtls_pk_context key;
    Impl() {
        mbedtls_net_init(&listen);
        mbedtls_ssl_config_init(&conf);
        mbedtls_x509_crt_init(&cert);
        mbedtls_pk_init(&key);
    }
    ~Impl() {
        mbedtls_net_free(&listen);
        mbedtls_ssl_config_free(&conf);
        mbedtls_x509_crt_free(&cert);
        mbedtls_pk_free(&key);
    }
};

struct TlsConnection::Impl {
    mbedtls_net_context net;
    mbedtls_ssl_context ssl;
    Impl() {
        mbedtls_net_init(&net);
        mbedtls_ssl_init(&ssl);
    }
    ~Impl() {
        mbedtls_ssl_free(&ssl);
        mbedtls_net_free(&net);
    }
};

TlsConnection::TlsConnection() : d(new Impl) {}
TlsConnection::~TlsConnection() { close(); }

bool TlsConnection::readExact(uint8_t* p, size_t n) {
    uint64_t lastProgress = monotonicMs();
    while (n > 0) {
        if (closed_) return false;
        int rc;
        {
            std::lock_guard<std::mutex> lk(ioMu_);
            rc = mbedtls_ssl_read(&d->ssl, p, n);
        }
        if (rc > 0) {
            p += rc;
            n -= (size_t)rc;
            lastProgress = monotonicMs();
            continue;
        }
        if (rc == MBEDTLS_ERR_SSL_TIMEOUT || rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (idleTimeoutMs_ && monotonicMs() - lastProgress > idleTimeoutMs_) return false;
            continue;
        }
        if (rc != 0 && rc != MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY && rc != MBEDTLS_ERR_NET_CONN_RESET)
            OLOGD("tls read: %s", mbedErr(rc).c_str());
        return false;
    }
    return true;
}

bool TlsConnection::writeAll(const uint8_t* p, size_t n) {
    std::lock_guard<std::mutex> lk(ioMu_);
    while (n > 0) {
        if (closed_) return false;
        int rc = mbedtls_ssl_write(&d->ssl, p, n);
        if (rc > 0) {
            p += rc;
            n -= (size_t)rc;
        } else if (rc == MBEDTLS_ERR_SSL_WANT_WRITE || rc == MBEDTLS_ERR_SSL_WANT_READ) {
            continue;
        } else {
            OLOGD("tls write: %s", mbedErr(rc).c_str());
            return false;
        }
    }
    return true;
}

void TlsConnection::close() {
    bool expected = false;
    if (!closed_.compare_exchange_strong(expected, true)) return;
    // Wake a blocked reader: shutting the socket down makes recv() return immediately.
    if (d->net.fd >= 0) {
#if defined(_WIN32)
        ::shutdown((SOCKET)d->net.fd, SD_BOTH);
#else
        ::shutdown(d->net.fd, SHUT_RDWR);
#endif
    }
    std::lock_guard<std::mutex> lk(ioMu_);
    mbedtls_ssl_close_notify(&d->ssl);
}

TlsServer::TlsServer() : d(new Impl) {}
TlsServer::~TlsServer() { stop(); }

bool TlsServer::start(const std::string& certPem, const std::string& keyPem, const std::string& bindIp, uint16_t port, Handler h) {
    handler_ = std::move(h);
    int rc = mbedtls_x509_crt_parse(&d->cert, (const unsigned char*)certPem.c_str(), certPem.size() + 1);
    if (rc) {
        OLOGE("server cert parse: %s", mbedErr(rc).c_str());
        return false;
    }
    rc = mbedtls_pk_parse_key(&d->key, (const unsigned char*)keyPem.c_str(), keyPem.size() + 1, nullptr, 0,
                              crypto::rngCallback, nullptr);
    if (rc) {
        OLOGE("server key parse: %s", mbedErr(rc).c_str());
        return false;
    }
    rc = mbedtls_ssl_config_defaults(&d->conf, MBEDTLS_SSL_IS_SERVER, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
    if (rc) return false;
    mbedtls_ssl_conf_rng(&d->conf, crypto::rngCallback, nullptr);
    mbedtls_ssl_conf_min_tls_version(&d->conf, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_authmode(&d->conf, MBEDTLS_SSL_VERIFY_OPTIONAL);
    mbedtls_ssl_conf_verify(&d->conf, acceptAnyChain, nullptr);
    mbedtls_ssl_conf_read_timeout(&d->conf, 250);
    if ((rc = mbedtls_ssl_conf_own_cert(&d->conf, &d->cert, &d->key)) != 0) return false;

    std::string portStr = std::to_string(port);
    rc = mbedtls_net_bind(&d->listen, bindIp.empty() ? nullptr : bindIp.c_str(), portStr.c_str(), MBEDTLS_NET_PROTO_TCP);
    if (rc) {
        OLOGE("bind %s:%u failed: %s", bindIp.c_str(), port, mbedErr(rc).c_str());
        return false;
    }
    sockaddr_storage ss{};
    socklen_t sl = sizeof ss;
    if (getsockname(d->listen.fd, (sockaddr*)&ss, &sl) == 0) {
        port_ = ntohs(ss.ss_family == AF_INET6 ? ((sockaddr_in6*)&ss)->sin6_port : ((sockaddr_in*)&ss)->sin_port);
    }
    running_ = true;
    acceptThread_ = std::thread([this] { acceptLoop(); });
    OLOGI("agent listening on %s:%u", bindIp.empty() ? "*" : bindIp.c_str(), port_);
    return true;
}

void TlsServer::acceptLoop() {
    while (running_) {
        int pr = mbedtls_net_poll(&d->listen, MBEDTLS_NET_POLL_READ, 500);
        if (!running_) break;
        if (pr <= 0) continue;
        auto conn = std::shared_ptr<TlsConnection>(new TlsConnection());
        char ip[64] = {0};
        size_t ipLen = 0;
        if (mbedtls_net_accept(&d->listen, &conn->d->net, ip, sizeof ip, &ipLen) != 0) continue;
        if (active_.load() >= 32) {  // hard cap, protects against connection floods
            OLOGW("connection limit reached, rejecting");
            continue;
        }
        char ipStr[64] = "?";
        if (ipLen == 4) snprintf(ipStr, sizeof ipStr, "%u.%u.%u.%u", (uint8_t)ip[0], (uint8_t)ip[1], (uint8_t)ip[2], (uint8_t)ip[3]);
        else if (ipLen == 16) inet_ntop(AF_INET6, ip, ipStr, sizeof ipStr);
        conn->peerAddr_ = ipStr;
        active_++;
        serve(conn, nullptr);
    }
}

bool TlsServer::adoptSocket(int fd, const std::string& peerLabel, std::function<void()> onFirstByte) {
    auto conn = std::shared_ptr<TlsConnection>(new TlsConnection());
    conn->d->net.fd = fd;  // freed with the connection
    if (!running_ || active_.load() >= 32) return false;
    conn->peerAddr_ = peerLabel;
    active_++;
    serve(conn, std::move(onFirstByte));
    return true;
}

void TlsServer::serve(std::shared_ptr<TlsConnection> conn, std::function<void()> onFirstByte) {
    std::thread([this, conn, onFirstByte] {
        auto& ssl = conn->d->ssl;
        bool ok = true;
        if (onFirstByte) {
            // Spare tunnel: wait (as long as the agent runs) until the iPhone starts its handshake.
            for (;;) {
                if (!running_ || conn->closed()) { ok = false; break; }
                int pr = mbedtls_net_poll(&conn->d->net, MBEDTLS_NET_POLL_READ, 500);
                if (pr < 0) { ok = false; break; }
                if (pr > 0) break;
            }
            if (ok) {
                // Readable can also mean "closed": peek so an unplugged cable isn't counted as use.
                char b;
                int n = (int)::recv(conn->d->net.fd, &b, 1, MSG_PEEK);
                ok = n == 1;
            }
            try { onFirstByte(); } catch (...) {}
        }
        ok = ok && mbedtls_ssl_setup(&ssl, &d->conf) == 0;
        if (ok) {
            mbedtls_ssl_set_bio(&ssl, &conn->d->net, mbedtls_net_send, nullptr, mbedtls_net_recv_timeout);
            uint64_t deadline = monotonicMs() + 10000;
            int rc;
            while ((rc = mbedtls_ssl_handshake(&ssl)) != 0) {
                if ((rc == MBEDTLS_ERR_SSL_TIMEOUT || rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) &&
                    monotonicMs() < deadline && running_)
                    continue;
                OLOGW("handshake from %s failed: %s", conn->peerAddr_.c_str(), mbedErr(rc).c_str());
                ok = false;
                break;
            }
        }
        if (ok) {
            if (const mbedtls_x509_crt* peer = mbedtls_ssl_get_peer_cert(&ssl))
                conn->peerFp_ = toHex(crypto::sha256(peer->raw.p, peer->raw.len));
            try {
                handler_(conn);
            } catch (const std::exception& e) {
                OLOGE("connection handler exception: %s", e.what());
            }
        }
        conn->close();
        active_--;
    }).detach();
}

void TlsServer::stop() {
    if (!running_.exchange(false)) return;
    if (acceptThread_.joinable()) acceptThread_.join();
    mbedtls_net_free(&d->listen);
    // Connection threads observe running_/closed state and exit within the read timeout.
    for (int i = 0; i < 100 && active_.load() > 0; i++) std::this_thread::sleep_for(std::chrono::milliseconds(50));
}

}  // namespace orion
