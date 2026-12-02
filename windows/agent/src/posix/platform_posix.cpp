#include "platform_posix.hpp"

#include <ifaddrs.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

#include <fstream>
#include <iostream>
#include <sstream>

#include "../core/paths.hpp"

namespace orion {

PosixPlatform::PosixPlatform(std::filesystem::path home, bool autoApprove) : home_(std::move(home)), autoApprove_(autoApprove) {
    std::filesystem::create_directories(home_);
}

std::string PosixPlatform::hostName() {
    char b[256] = {0};
    gethostname(b, sizeof b - 1);
    return b;
}

bool PosixPlatform::saveSecret(const std::string& name, const std::string& data) {
    auto p = home_ / (name + ".secret");
    auto tmp = home_ / (name + ".secret.tmp");
    {
        std::ofstream f(tmp, std::ios::trunc | std::ios::binary);
        f << data;
        if (!f) return false;
    }
    chmod(tmp.c_str(), 0600);
    std::error_code ec;
    std::filesystem::rename(tmp, p, ec);
    return !ec;
}

std::optional<std::string> PosixPlatform::loadSecret(const std::string& name) {
    std::ifstream f(home_ / (name + ".secret"), std::ios::binary);
    if (!f) return std::nullopt;
    std::stringstream ss;
    ss << f.rdbuf();
    return ss.str();
}

void PosixPlatform::setFileTimes(const std::filesystem::path& file, int64_t, int64_t modifiedMs) {
    if (modifiedMs <= 0) return;  // POSIX has no settable creation time
    struct timespec ts[2];
    ts[0].tv_sec = ts[1].tv_sec = (time_t)(modifiedMs / 1000);
    ts[0].tv_nsec = ts[1].tv_nsec = (long)(modifiedMs % 1000) * 1000000L;
    utimensat(AT_FDCWD, file.c_str(), ts, 0);
}

std::optional<std::filesystem::path> PosixPlatform::folder(const std::string& key) {
    static const char* ok[] = {"downloads", "documents", "pictures", "videos", "desktop"};
    for (auto k : ok)
        if (key == k) {
            auto p = home_ / "files" / key;
            std::filesystem::create_directories(p);
            return p;
        }
    return std::nullopt;
}

std::vector<std::string> PosixPlatform::localAddresses() {
    std::vector<std::string> out;
    ifaddrs* ifs = nullptr;
    if (getifaddrs(&ifs) != 0) return out;
    for (auto* i = ifs; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        char b[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &((sockaddr_in*)i->ifa_addr)->sin_addr, b, sizeof b);
        if (std::string(b) != "127.0.0.1") out.push_back(b);
    }
    freeifaddrs(ifs);
    if (out.empty()) out.push_back("127.0.0.1");
    return out;
}

bool PosixPlatform::confirmPairing(const PairingPrompt& p) {
    lastSas = p.sas;
    if (autoApprove_) return approve.load();
    std::cout << "Pair '" << p.deviceName << "' from " << p.address << "? Code " << p.sas << " [y/N]: " << std::flush;
    std::string line;
    std::getline(std::cin, line);
    return !line.empty() && (line[0] == 'y' || line[0] == 'Y');
}

json PosixPlatform::power(const std::string& action) {
    powerCalls++;
    OLOGI("power action '%s' (posix test platform: not executed)", action.c_str());
    return json{{"acknowledged", true}};
}

json PosixPlatform::displayGet() { return json{{"t", "display.state"}, {"mode", "unknown"}, {"displays", json::array()}}; }
json PosixPlatform::displaySet(const json&) { throw ApiError("unsupported", "display control requires Windows"); }
json PosixPlatform::displayConfirm() { return json::object(); }
json PosixPlatform::privacyGet() {
    return json{{"t", "privacy.state"}, {"supported", false}, {"active", false}, {"reason", "requires Windows"}};
}
json PosixPlatform::privacySet(bool, const std::string&) { throw ApiError("unsupported", "privacy mode requires Windows"); }
json PosixPlatform::audioGet() { return json{{"t", "audio.state"}, {"supported", false}}; }
json PosixPlatform::audioSet(const json&) { throw ApiError("unsupported", "audio control requires Windows"); }
json PosixPlatform::sunshineInfo() { return json{{"running", false}, {"httpsPort", 47984}}; }
void PosixPlatform::sunshineApprovePairing(const std::string& deviceName, const std::string&) { lastPinDevice = deviceName; }
json PosixPlatform::startupInfo() { return json{{"registered", false}, {"platform", "posix-dev"}}; }

}  // namespace orion
