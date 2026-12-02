// TLS server built on mbedTLS (portable: Windows + POSIX).
#pragma once
#include <atomic>
#include <functional>
#include <memory>
#include <thread>

#include "frame.hpp"

namespace orion {

class TlsConnection : public Stream {
public:
    ~TlsConnection() override;
    bool readExact(uint8_t* p, size_t n) override;
    bool writeAll(const uint8_t* p, size_t n) override;
    void close() override;

    const std::string& peerFingerprint() const { return peerFp_; }
    const std::string& peerAddress() const { return peerAddr_; }
    bool closed() const { return closed_; }
    // Inactivity limit for readExact (ms). 0 = none.
    void setIdleTimeoutMs(uint32_t ms) { idleTimeoutMs_ = ms; }

private:
    friend class TlsServer;
    TlsConnection();
    struct Impl;
    std::unique_ptr<Impl> d;
    std::string peerFp_, peerAddr_;
    std::atomic<bool> closed_{false};
    uint32_t idleTimeoutMs_ = 60000;
    std::mutex ioMu_;
};

class TlsServer {
public:
    using Handler = std::function<void(std::shared_ptr<TlsConnection>)>;
    TlsServer();
    ~TlsServer();
    // certPem/keyPem: server identity. port 0 = ephemeral (tests); actual port via port().
    bool start(const std::string& certPem, const std::string& keyPem, const std::string& bindIp, uint16_t port, Handler h);
    void stop();
    uint16_t port() const { return port_; }
    size_t activeConnections() const { return active_.load(); }
    // Serve an already-connected socket that *we* opened (USB cable tunnel to the iPhone): the TLS
    // roles stay the same (agent = server), only the TCP direction is reversed. The socket may sit
    // idle until the iPhone uses it; `onFirstByte` runs when it does (to keep a spare tunnel ready).
    // Takes ownership of `fd`. Returns false when the connection limit is reached.
    bool adoptSocket(int fd, const std::string& peerLabel, std::function<void()> onFirstByte);

private:
    void acceptLoop();
    void serve(std::shared_ptr<TlsConnection> conn, std::function<void()> onFirstByte);
    struct Impl;
    std::unique_ptr<Impl> d;
    Handler handler_;
    std::thread acceptThread_;
    std::atomic<bool> running_{false};
    std::atomic<size_t> active_{0};
    uint16_t port_ = 0;
};

}  // namespace orion
