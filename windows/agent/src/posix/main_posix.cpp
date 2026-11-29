// Development agent for Linux/macOS: speaks the full Orion protocol (pairing, files) so the iOS
// app can be exercised without Windows. Windows-only features report "unsupported".
#include <csignal>
#include <iostream>
#include <thread>

#include "../core/agent.hpp"
#include "platform_posix.hpp"

static volatile std::sig_atomic_t g_stop = 0;

int main(int argc, char** argv) {
    std::signal(SIGINT, [](int) { g_stop = 1; });
    std::signal(SIGTERM, [](int) { g_stop = 1; });
    const char* home = getenv("ORION_HOME");
    std::filesystem::path dir = home ? home : (std::string(getenv("HOME") ? getenv("HOME") : ".") + "/.orion-dev");
    orion::PosixPlatform plat(dir);
    orion::Agent agent(plat);
    uint16_t port = argc > 1 ? (uint16_t)std::stoi(argv[1]) : 47900;
    if (!agent.start(port)) return 1;
    auto info = agent.openPairingWindow(300);
    std::cout << "Pair URL : " << info.qrUrl << "\nManual   : " << info.manualCode << "\n";
    while (!g_stop) std::this_thread::sleep_for(std::chrono::milliseconds(200));
    agent.stop();
    return 0;
}
