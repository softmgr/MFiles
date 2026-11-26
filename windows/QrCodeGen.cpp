// QrCodeGen.cpp
#include "QrCodeGen.h"
#include "Crypto.h"
#include <ws2tcpip.h>
#include <wincrypt.h>
#include <vector>
#include <algorithm>
#include <cstring>

#pragma comment(lib, "crypt32.lib")
#pragma comment(lib, "ws2_32.lib")

namespace {
    struct QrVersionInfo {
        int version;
        int totalDataCodewords;
        int ecCodewordsPerBlock;
        int g1Blocks;
        int g1Data;
        int g2Blocks;
        int g2Data;
    };

    // ISO/IEC 18004 标准 ECC Level M 参数表（Version 1 ~ 12）
    constexpr QrVersionInfo kVersionsM[] = {
        {  1,  16, 10, 1, 16, 0,  0 },
        {  2,  28, 16, 1, 28, 0,  0 },
        {  3,  44, 26, 1, 44, 0,  0 },
        {  4,  64, 18, 2, 32, 0,  0 },
        {  5,  86, 24, 2, 43, 0,  0 },
        {  6, 108, 16, 4, 27, 0,  0 },
        {  7, 124, 18, 4, 31, 0,  0 },
        {  8, 154, 22, 2, 38, 2, 39 },
        {  9, 182, 22, 3, 36, 2, 37 },
        { 10, 216, 26, 4, 43, 1, 44 },
        { 11, 254, 30, 1, 50, 4, 51 },
        { 12, 290, 22, 6, 36, 2, 37 }
    };

    uint8_t GfMul(uint8_t a, uint8_t b) {
        uint8_t r = 0;
        for (int i = 0; i < 8; ++i) {
            if (b & 1) r ^= a;
            bool hi = (a & 0x80) != 0;
            a <<= 1;
            if (hi) a ^= 0x1D;
            b >>= 1;
        }
        return r;
    }

    std::vector<uint8_t> RsCompute(const std::vector<uint8_t>& data, int ecCount) {
        std::vector<uint8_t> gen(ecCount + 1, 0);
        gen[0] = 1;
        uint8_t root = 1;
        for (int i = 0; i < ecCount; ++i) {
            for (int j = i + 1; j >= 1; --j) {
                gen[j] = gen[j - 1] ^ GfMul(gen[j], root);
            }
            gen[0] = GfMul(gen[0], root);
            root = GfMul(root, 2);
        }
        std::vector<uint8_t> rem(ecCount, 0);
        for (uint8_t d : data) {
            uint8_t factor = d ^ rem[0];
            for (int i = 0; i < ecCount - 1; ++i) {
                rem[i] = rem[i + 1] ^ GfMul(gen[ecCount - 1 - i], factor);
            }
            rem[ecCount - 1] = GfMul(gen[0], factor);
        }
        return rem;
    }

    int CalcFormatBits(int maskId) {
        int data = (0 << 3) | maskId; // ECC Level M = 0 (binary 00)
        int d = data << 10;
        for (int i = 4; i >= 0; --i) {
            if (d & (1 << (i + 10))) d ^= (0x537 << i);
        }
        return ((data << 10) | d) ^ 0x5412;
    }

    int CalcVersionBits(int ver) {
        int d = ver << 12;
        for (int i = 5; i >= 0; --i) {
            if (d & (1 << (i + 12))) d ^= (0x1F25 << i);
        }
        return (ver << 12) | d;
    }

    std::vector<int> GetAlignmentCenters(int ver) {
        if (ver <= 1) return {};
        int step = (ver == 7) ? 16 : ((ver == 8) ? 18 : ((ver == 9) ? 20 : ((ver == 10) ? 22 : ((ver == 11) ? 24 : ((ver == 12) ? 26 : 0)))));
        int last = 4 * ver + 10;
        if (ver <= 6) return { 6, last };
        return { 6, last - step, last };
    }

    bool EncodeQrMatrix(const std::string& text, std::vector<uint8_t>& outModules, int& outSize) {
        int verIdx = -1;
        for (int i = 0; i < 12; ++i) {
            int headerBits = (kVersionsM[i].version <= 9) ? 12 : 20;
            int capBytes = (kVersionsM[i].totalDataCodewords * 8 - headerBits) / 8;
            if (static_cast<int>(text.size()) <= capBytes) {
                verIdx = i;
                break;
            }
        }
        if (verIdx < 0) return false;
        const auto& info = kVersionsM[verIdx];
        int ver = info.version;
        int sz = 17 + 4 * ver;
        outSize = sz;

        // 1. 构建数据比特流（Byte 模式）
        std::vector<int> bits;
        auto pushBits = [&](int val, int len) {
            for (int i = len - 1; i >= 0; --i) bits.push_back((val >> i) & 1);
        };
        pushBits(0b0100, 4);
        pushBits(static_cast<int>(text.size()), ver <= 9 ? 8 : 16);
        for (unsigned char c : text) pushBits(c, 8);
        int totalBits = info.totalDataCodewords * 8;
        int term = std::min(4, totalBits - static_cast<int>(bits.size()));
        pushBits(0, term);
        while (bits.size() % 8 != 0) bits.push_back(0);

        std::vector<uint8_t> dataCw;
        for (size_t i = 0; i < bits.size(); i += 8) {
            uint8_t b = 0;
            for (int j = 0; j < 8; ++j) b = (b << 1) | bits[i + j];
            dataCw.push_back(b);
        }
        uint8_t padBytes[2] = { 0xEC, 0x11 };
        int padIdx = 0;
        while (static_cast<int>(dataCw.size()) < info.totalDataCodewords) {
            dataCw.push_back(padBytes[padIdx++ & 1]);
        }

        // 2. 分块计算 Reed-Solomon 纠错码并交织
        std::vector<std::vector<uint8_t>> dataBlocks;
        std::vector<std::vector<uint8_t>> ecBlocks;
        int offset = 0;
        for (int b = 0; b < info.g1Blocks; ++b) {
            std::vector<uint8_t> blk(dataCw.begin() + offset, dataCw.begin() + offset + info.g1Data);
            offset += info.g1Data;
            ecBlocks.push_back(RsCompute(blk, info.ecCodewordsPerBlock));
            dataBlocks.push_back(std::move(blk));
        }
        for (int b = 0; b < info.g2Blocks; ++b) {
            std::vector<uint8_t> blk(dataCw.begin() + offset, dataCw.begin() + offset + info.g2Data);
            offset += info.g2Data;
            ecBlocks.push_back(RsCompute(blk, info.ecCodewordsPerBlock));
            dataBlocks.push_back(std::move(blk));
        }

        std::vector<uint8_t> finalCw;
        int maxDataLen = std::max(info.g1Data, info.g2Data);
        for (int i = 0; i < maxDataLen; ++i) {
            for (const auto& blk : dataBlocks) {
                if (i < static_cast<int>(blk.size())) finalCw.push_back(blk[i]);
            }
        }
        for (int i = 0; i < info.ecCodewordsPerBlock; ++i) {
            for (const auto& ec : ecBlocks) finalCw.push_back(ec[i]);
        }

        // 3. 布置功能图形
        std::vector<uint8_t> mod(sz * sz, 0);
        std::vector<uint8_t> isFunc(sz * sz, 0);
        auto setFunc = [&](int r, int c, int dark) {
            if (r >= 0 && r < sz && c >= 0 && c < sz) {
                mod[r * sz + c] = dark ? 1 : 0;
                isFunc[r * sz + c] = 1;
            }
        };

        auto drawFinder = [&](int top, int left) {
            for (int r = -1; r <= 7; ++r) {
                for (int c = -1; c <= 7; ++c) {
                    bool dark = (r >= 0 && r <= 6 && c >= 0 && c <= 6) &&
                        (r == 0 || r == 6 || c == 0 || c == 6 || (r >= 2 && r <= 4 && c >= 2 && c <= 4));
                    setFunc(top + r, left + c, dark ? 1 : 0);
                }
            }
        };
        drawFinder(0, 0);
        drawFinder(0, sz - 7);
        drawFinder(sz - 7, 0);

        auto alignCenters = GetAlignmentCenters(ver);
        for (int r : alignCenters) {
            for (int c : alignCenters) {
                if ((r <= 8 && c <= 8) || (r <= 8 && c >= sz - 9) || (r >= sz - 9 && c <= 8)) continue;
                for (int dr = -2; dr <= 2; ++dr) {
                    for (int dc = -2; dc <= 2; ++dc) {
                        bool dark = (std::abs(dr) == 2 || std::abs(dc) == 2 || (dr == 0 && dc == 0));
                        setFunc(r + dr, c + dc, dark ? 1 : 0);
                    }
                }
            }
        }

        for (int i = 8; i < sz - 8; ++i) {
            setFunc(6, i, (i % 2 == 0) ? 1 : 0);
            setFunc(i, 6, (i % 2 == 0) ? 1 : 0);
        }
        setFunc(sz - 8, 8, 1);

        // 格式与版本保留区
        for (int i = 0; i <= 8; ++i) {
            if (i != 6) { setFunc(8, i, 0); setFunc(i, 8, 0); }
        }
        for (int i = 0; i < 8; ++i) setFunc(8, sz - 1 - i, 0);
        for (int i = 0; i < 7; ++i) setFunc(sz - 1 - i, 8, 0);

        if (ver >= 7) {
            int vbits = CalcVersionBits(ver);
            for (int i = 0; i < 18; ++i) {
                int bit = (vbits >> i) & 1;
                int a = sz - 11 + (i % 3);
                int b = i / 3;
                setFunc(a, b, bit);
                setFunc(b, a, bit);
            }
        }

        // 4. 蛇形填充数据位（应用 Mask 0: (r + c) % 2 == 0）
        int bitIdx = 0;
        int totalStreamBits = static_cast<int>(finalCw.size()) * 8;
        int dir = -1;
        int col = sz - 1;
        while (col > 0) {
            if (col == 6) --col;
            for (int step = 0; step < sz; ++step) {
                int r = (dir < 0) ? (sz - 1 - step) : step;
                for (int dx = 0; dx < 2; ++dx) {
                    int c = col - dx;
                    if (isFunc[r * sz + c]) continue;
                    int bit = 0;
                    if (bitIdx < totalStreamBits) {
                        bit = (finalCw[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1;
                        ++bitIdx;
                    }
                    if (((r + c) % 2) == 0) bit ^= 1;
                    mod[r * sz + c] = static_cast<uint8_t>(bit);
                }
            }
            dir = -dir;
            col -= 2;
        }

        // 5. 写入格式信息
        int fmt = CalcFormatBits(0);
        for (int i = 0; i <= 5; ++i) mod[8 * sz + i] = (fmt >> i) & 1;
        mod[8 * sz + 7] = (fmt >> 6) & 1;
        mod[8 * sz + 8] = (fmt >> 7) & 1;
        mod[7 * sz + 8] = (fmt >> 8) & 1;
        for (int i = 9; i < 15; ++i) mod[(14 - i) * sz + 8] = (fmt >> i) & 1;

        for (int i = 0; i < 8; ++i) mod[8 * sz + (sz - 1 - i)] = (fmt >> i) & 1;
        for (int i = 8; i < 15; ++i) mod[(sz - 15 + i) * sz + 8] = (fmt >> i) & 1;

        outModules = std::move(mod);
        return true;
    }
}

std::string BuildEncryptedQrPayload(
    const std::string& ip,
    uint16_t port,
    const std::string& pairCode,
    const std::string& deviceName) {
    // 机器名截断至最多 16 字节 UTF-8，确保二维码点阵极度精简（Version 4~5）
    std::string shortName = deviceName;
    if (shortName.size() > 16) {
        shortName.resize(16);
        while (!shortName.empty() && (static_cast<unsigned char>(shortName.back()) & 0xC0) == 0x80) {
            shortName.pop_back();
        }
    }

    std::vector<uint8_t> plain = { 'M', 'F', 'Q', 'R' };
    in_addr ia{};
    if (inet_pton(AF_INET, ip.c_str(), &ia) == 1) {
        plain.push_back(0x02);
        const uint8_t* p4 = reinterpret_cast<const uint8_t*>(&ia.s_addr);
        plain.insert(plain.end(), p4, p4 + 4);
    } else {
        plain.push_back(0x01);
        plain.push_back(static_cast<uint8_t>(ip.size()));
        plain.insert(plain.end(), ip.begin(), ip.end());
    }
    plain.push_back(static_cast<uint8_t>((port >> 8) & 0xFF));
    plain.push_back(static_cast<uint8_t>(port & 0xFF));
    plain.push_back(static_cast<uint8_t>(pairCode.size()));
    plain.insert(plain.end(), pairCode.begin(), pairCode.end());
    plain.push_back(static_cast<uint8_t>(shortName.size()));
    plain.insert(plain.end(), shortName.begin(), shortName.end());

    std::vector<uint8_t> cipher;
    if (!CryptoEngine::Instance().Encrypt(plain, cipher)) return {};

    DWORD b64Len = 0;
    if (!CryptBinaryToStringA(cipher.data(), static_cast<DWORD>(cipher.size()),
        CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, nullptr, &b64Len)) {
        return {};
    }
    std::string b64(b64Len, '\0');
    CryptBinaryToStringA(cipher.data(), static_cast<DWORD>(cipher.size()),
        CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, b64.data(), &b64Len);
    while (!b64.empty() && b64.back() == '\0') b64.pop_back();
    return "MF2:" + b64;
}

HBITMAP RenderQrCodeBitmapWithIcon(const std::string& text, int targetSizePx, HICON hCenterIcon) {
    std::vector<uint8_t> mod;
    int qrSize = 0;
    if (!EncodeQrMatrix(text, mod, qrSize) || qrSize <= 0 || targetSizePx <= 0) return nullptr;

    // 创建 32 位 BGRA DIBSection，确保每个像素都带有不透明 Alpha=0xFF，彻底避免 CommonControls v6 下变成全透明
    BITMAPINFO bi{};
    bi.bmiHeader.biSize        = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth       = targetSizePx;
    bi.bmiHeader.biHeight      = -targetSizePx; // 自顶向下
    bi.bmiHeader.biPlanes      = 1;
    bi.bmiHeader.biBitCount    = 32;
    bi.bmiHeader.biCompression = BI_RGB;

    uint32_t* pBits = nullptr;
    HDC hdcScreen = GetDC(nullptr);
    HBITMAP hBmp = CreateDIBSection(hdcScreen, &bi, DIB_RGB_COLORS, reinterpret_cast<void**>(&pBits), nullptr, 0);
    if (!hBmp || !pBits) {
        if (hBmp) DeleteObject(hBmp);
        ReleaseDC(nullptr, hdcScreen);
        return nullptr;
    }

    int quietModules = qrSize + 2; // 1 格极窄白边
    for (int y = 0; y < targetSizePx; ++y) {
        int my = (y * quietModules) / targetSizePx - 1;
        uint32_t* row = pBits + y * targetSizePx;
        for (int x = 0; x < targetSizePx; ++x) {
            int mx = (x * quietModules) / targetSizePx - 1;
            bool isDark = (my >= 0 && my < qrSize && mx >= 0 && mx < qrSize && mod[my * qrSize + mx] != 0);
            row[x] = isDark ? 0xFF000000u : 0xFFFFFFFFu;
        }
    }

    if (hCenterIcon) {
        int iconSize = static_cast<int>(targetSizePx * 0.18);
        int pad = std::max(2, targetSizePx / 48);
        int boxSize = iconSize + pad * 2;
        int bx = (targetSizePx - boxSize) / 2;
        int by = (targetSizePx - boxSize) / 2;

        for (int y = by; y < by + boxSize && y < targetSizePx; ++y) {
            if (y < 0) continue;
            for (int x = bx; x < bx + boxSize && x < targetSizePx; ++x) {
                if (x >= 0) pBits[y * targetSizePx + x] = 0xFFFFFFFFu;
            }
        }

        HDC hdcMem = CreateCompatibleDC(hdcScreen);
        HGDIOBJ hOld = SelectObject(hdcMem, hBmp);
        DrawIconEx(hdcMem, bx + pad, by + pad, hCenterIcon, iconSize, iconSize, 0, nullptr, DI_NORMAL);
        SelectObject(hdcMem, hOld);
        DeleteDC(hdcMem);

        // 强制将所有像素的 Alpha 通道设为 0xFF，防止 GDI 绘制使背景或点阵变为透明
        size_t totalPixels = static_cast<size_t>(targetSizePx) * static_cast<size_t>(targetSizePx);
        for (size_t i = 0; i < totalPixels; ++i) {
            pBits[i] |= 0xFF000000u;
        }
    }

    ReleaseDC(nullptr, hdcScreen);
    return hBmp;
}
