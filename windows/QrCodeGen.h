// QrCodeGen.h
#pragma once
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <cstdint>
#include <string>

struct QrDecodedInfo {
    bool        valid = false;
    std::string ip;
    uint16_t    port = 9527;
    std::string pairCode;
    std::string deviceName;
    std::string deviceId;
};

// 生成加密的 MFiles 二维码字符串：MFILES1:<Base64(Encrypt(MFQR...))>
std::string BuildEncryptedQrPayload(
    const std::string& ip,
    uint16_t port,
    const std::string& pairCode,
    const std::string& deviceName,
    const std::string& deviceId);

// 渲染带中心图标的二维码位图（H 级高容错）
HBITMAP RenderQrCodeBitmapWithIcon(const std::string& text, int targetSizePx, HICON hCenterIcon);
