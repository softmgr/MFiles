// QrCodeGen.h
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <cstdint>
#include <string>

// 生成精简加密的 MFiles 二维码字符串：MF2:<Base64(Encrypt(MFQR\x02...))>
std::string BuildEncryptedQrPayload(
    const std::string& ip,
    uint16_t port,
    const std::string& pairCode,
    const std::string& deviceName);

// 渲染精确 targetSizePx × targetSizePx 尺寸的带中心图标二维码位图（M 级容错）
HBITMAP RenderQrCodeBitmapWithIcon(const std::string& text, int targetSizePx, HICON hCenterIcon);
