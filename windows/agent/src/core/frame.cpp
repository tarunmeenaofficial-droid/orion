#include "frame.hpp"

namespace orion {

Bytes encodeFrame(const json& header, const uint8_t* body, size_t bodyLen) {
    std::string h = header.dump(-1, ' ', false, json::error_handler_t::replace);
    if (h.size() > kMaxHeader || bodyLen > kMaxBody) return {};
    uint32_t frameLen = (uint32_t)(2 + h.size() + bodyLen);
    Bytes out;
    out.reserve(4 + frameLen);
    out.push_back((uint8_t)(frameLen >> 24));
    out.push_back((uint8_t)(frameLen >> 16));
    out.push_back((uint8_t)(frameLen >> 8));
    out.push_back((uint8_t)frameLen);
    out.push_back((uint8_t)(h.size() >> 8));
    out.push_back((uint8_t)h.size());
    out.insert(out.end(), h.begin(), h.end());
    if (bodyLen) out.insert(out.end(), body, body + bodyLen);
    return out;
}

bool jsonDepthOk(std::string_view t, int maxDepth) {
    int depth = 0;
    bool inStr = false, esc = false;
    for (char c : t) {
        if (inStr) {
            if (esc) esc = false;
            else if (c == '\\') esc = true;
            else if (c == '"') inStr = false;
            continue;
        }
        if (c == '"') inStr = true;
        else if (c == '{' || c == '[') {
            if (++depth > maxDepth) return false;
        } else if (c == '}' || c == ']') depth--;
    }
    return true;
}

ReadResult readMessage(Stream& s, Message& out) {
    uint8_t hdr[6];
    if (!s.readExact(hdr, 4)) return ReadResult::Closed;
    uint32_t frameLen = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) | ((uint32_t)hdr[2] << 8) | hdr[3];
    if (frameLen < 2 || frameLen > kMaxFrame) return ReadResult::TooLarge;
    if (!s.readExact(hdr + 4, 2)) return ReadResult::Closed;
    uint32_t headerLen = ((uint32_t)hdr[4] << 8) | hdr[5];
    if (headerLen == 0 || headerLen > frameLen - 2) return ReadResult::Malformed;
    uint32_t bodyLen = frameLen - 2 - headerLen;
    if (bodyLen > kMaxBody) return ReadResult::TooLarge;
    std::string text(headerLen, '\0');
    if (!s.readExact((uint8_t*)text.data(), headerLen)) return ReadResult::Closed;
    out.body.resize(bodyLen);
    if (bodyLen && !s.readExact(out.body.data(), bodyLen)) return ReadResult::Closed;
    if (!jsonDepthOk(text, kMaxJsonDepth)) return ReadResult::Malformed;
    out.h = json::parse(text, nullptr, false);
    if (out.h.is_discarded() || !out.h.is_object()) return ReadResult::Malformed;
    if (!out.h.contains("t") || !out.h["t"].is_string()) return ReadResult::Malformed;
    return ReadResult::Ok;
}

bool writeMessage(Stream& s, const json& header, const uint8_t* body, size_t bodyLen) {
    json h = header;
    h["v"] = kProtocolVersion;
    if (!h.contains("ts")) h["ts"] = (int64_t)monotonicMs();
    Bytes f = encodeFrame(h, body, bodyLen);
    if (f.empty()) return false;
    return s.writeAll(f.data(), f.size());
}

json okFor(const Message& req, json extra) {
    json j = std::move(extra);
    if (!j.is_object()) j = json::object();
    j["t"] = j.value("t", std::string("ok"));
    j["re"] = req.id();
    return j;
}

json errorFor(int64_t reId, const std::string& code, const std::string& message) {
    return json{{"t", "error"}, {"re", reId}, {"code", code}, {"message", message}};
}

}  // namespace orion
