// Orion wire framing (see docs/PROTOCOL.md).
#pragma once
#include <nlohmann/json.hpp>

#include "util.hpp"

namespace orion {

using json = nlohmann::json;

constexpr uint32_t kMaxHeader = 64 * 1024;
constexpr uint32_t kMaxBody = 16 * 1024 * 1024;
constexpr uint32_t kMaxFrame = 2 + kMaxHeader + kMaxBody;
constexpr int kMaxJsonDepth = 16;
constexpr int kProtocolVersion = 1;

// Byte stream abstraction so framing is testable without TLS.
class Stream {
public:
    virtual ~Stream() = default;
    // Blocks until n bytes are read; false on EOF/error/deadline.
    virtual bool readExact(uint8_t* p, size_t n) = 0;
    // Writes all bytes atomically with respect to other writers.
    virtual bool writeAll(const uint8_t* p, size_t n) = 0;
    virtual void close() = 0;
};

struct Message {
    json h;
    Bytes body;
    std::string type() const { return h.value("t", std::string()); }
    int64_t id() const { return h.value("id", (int64_t)0); }
};

enum class ReadResult { Ok, Closed, Malformed, TooLarge };

// Builds a complete frame. Header must be a JSON object.
Bytes encodeFrame(const json& header, const uint8_t* body = nullptr, size_t bodyLen = 0);
// Returns false if the JSON text nests deeper than maxDepth (checked before parsing).
bool jsonDepthOk(std::string_view text, int maxDepth);
ReadResult readMessage(Stream& s, Message& out);
bool writeMessage(Stream& s, const json& header, const uint8_t* body = nullptr, size_t bodyLen = 0);

// Response helpers.
json okFor(const Message& req, json extra = json::object());
json errorFor(int64_t reId, const std::string& code, const std::string& message);

struct ApiError : std::exception {
    std::string code, message;
    ApiError(std::string c, std::string m) : code(std::move(c)), message(std::move(m)) {}
    const char* what() const noexcept override { return message.c_str(); }
};

}  // namespace orion
