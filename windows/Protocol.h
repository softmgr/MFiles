// Protocol.h
#pragma once
#include <cstdint>
#include <string>
#include <vector>

enum class PacketCmd : uint8_t {
    AuthReq        = 0x01,
    AuthAck        = 0x02,
    Clipboard      = 0x03,
    TaskBegin      = 0x04,
    FileChunk      = 0x05,
    TaskEnd        = 0x06,
    TaskAbort      = 0x07,
    Heartbeat      = 0x08,
    PeerDisconnect = 0x09,
    PeerUnpair     = 0x0A
};

struct PeerInfo {
    std::string deviceId;
    std::string name;
    std::string ip;
    uint16_t    port = 0;
    std::string pairCode;
    bool        connected = false;
};

struct DiscoveredDevice {
    std::string deviceId;
    std::string name;
    std::string ip;
    uint16_t    port = 0;
    uint64_t    lastSeenTick = 0;
};

struct ProgressSnapshot {
    bool        active = false;
    bool        isSending = true;
    std::string peerName;
    std::string currentFile;
    uint64_t    transferredBytes = 0;
    uint64_t    totalBytes = 0;
    double      speedMBps = 0.0;
};

inline void WriteU16BE(std::vector<uint8_t>& buf, uint16_t v) {
    buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>(v & 0xFF));
}

inline void WriteU32BE(std::vector<uint8_t>& buf, uint32_t v) {
    buf.push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
    buf.push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
    buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>(v & 0xFF));
}

inline void WriteU64BE(std::vector<uint8_t>& buf, uint64_t v) {
    for (int i = 7; i >= 0; --i) {
        buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
    }
}

inline uint16_t ReadU16BE(const uint8_t* p) {
    return (static_cast<uint16_t>(p[0]) << 8) | static_cast<uint16_t>(p[1]);
}

inline uint32_t ReadU32BE(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8)  |
           static_cast<uint32_t>(p[3]);
}

inline uint64_t ReadU64BE(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v = (v << 8) | static_cast<uint64_t>(p[i]);
    }
    return v;
}
