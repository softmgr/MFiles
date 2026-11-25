// DeviceIdentity.cpp
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cstdio>
#include "DeviceIdentity.h"
#include "Crypto.h"

static std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    std::string out(len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), len, nullptr, nullptr);
    return out;
}

LocalIdentity GetLocalDeviceIdentity() {
    LocalIdentity id;

    wchar_t compName[MAX_COMPUTERNAME_LENGTH + 1] = { 0 };
    DWORD compLen = MAX_COMPUTERNAME_LENGTH + 1;
    if (GetComputerNameW(compName, &compLen)) {
        id.deviceName = WideToUtf8(compName);
    } else {
        id.deviceName = "Windows-PC";
    }

    std::string machineGuid = "fallback-guid";
    HKEY hKey = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Cryptography", 0, KEY_READ | KEY_WOW64_64KEY, &hKey) == ERROR_SUCCESS) {
        wchar_t buf[128] = { 0 };
        DWORD bufSize = sizeof(buf);
        if (RegQueryValueExW(hKey, L"MachineGuid", nullptr, nullptr, reinterpret_cast<LPBYTE>(buf), &bufSize) == ERROR_SUCCESS) {
            machineGuid = WideToUtf8(buf);
        }
        RegCloseKey(hKey);
    }

    DWORD volSerial = 0;
    wchar_t sysDrive[4] = L"C:\\";
    wchar_t winDir[MAX_PATH] = { 0 };
    if (GetWindowsDirectoryW(winDir, MAX_PATH) >= 3) {
        sysDrive[0] = winDir[0];
    }
    GetVolumeInformationW(sysDrive, nullptr, 0, &volSerial, nullptr, nullptr, nullptr, 0);

    char seed[256] = { 0 };
    std::snprintf(seed, sizeof(seed), "MFiles-Win32-%s-%08lX", machineGuid.c_str(), volSerial);
    auto hash = CryptoEngine::Sha256(seed, std::strlen(seed));

    char hexId[17] = { 0 };
    for (int i = 0; i < 8; ++i) {
        std::snprintf(hexId + i * 2, 3, "%02X", hash[i]);
    }
    id.deviceId = hexId;

    uint32_t num = (static_cast<uint32_t>(hash[8]) << 24) |
                   (static_cast<uint32_t>(hash[9]) << 16) |
                   (static_cast<uint32_t>(hash[10]) << 8) |
                   static_cast<uint32_t>(hash[11]);
    char codeBuf[8] = { 0 };
    std::snprintf(codeBuf, sizeof(codeBuf), "%06u", num % 1000000u);
    id.pairCode = codeBuf;

    return id;
}
