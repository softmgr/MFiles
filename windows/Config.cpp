// Config.cpp
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <fstream>
#include <sstream>
#include <algorithm>
#include <mutex>
#include "Config.h"
#include "Constants.h"

#pragma comment(lib, "advapi32.lib")

static std::recursive_mutex g_cfgMutex;

static std::string TrimCfgStr(const std::string& s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return {};
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

static uint16_t NormalizePeerPort(uint16_t port) {
    return (port > 0) ? port : MFilesConst::DEFAULT_PORT;
}

const std::wstring& GetMFilesDataDir() {
    static const std::wstring s_dataDir = []() -> std::wstring {
        wchar_t buf[MAX_PATH] = { 0 };
        GetModuleFileNameW(nullptr, buf, MAX_PATH);
        std::wstring exeDir(buf);
        size_t pos = exeDir.find_last_of(L"\\/");
        exeDir = (pos != std::wstring::npos) ? exeDir.substr(0, pos) : L".";

        std::wstring probePath = exeDir + L"\\.mfiles_write_probe";
        HANDLE hProbe = CreateFileW(probePath.c_str(), GENERIC_WRITE, 0, nullptr,
            CREATE_ALWAYS, FILE_ATTRIBUTE_HIDDEN | FILE_FLAG_DELETE_ON_CLOSE, nullptr);
        if (hProbe != INVALID_HANDLE_VALUE) {
            CloseHandle(hProbe);
            return exeDir;
        }

        wchar_t appData[MAX_PATH] = { 0 };
        if (GetEnvironmentVariableW(L"APPDATA", appData, MAX_PATH) > 0 && wcslen(appData) > 0) {
            std::wstring fallback = std::wstring(appData) + L"\\MFiles";
            CreateDirectoryW(fallback.c_str(), nullptr);
            return fallback;
        }
        return exeDir;
    }();
    return s_dataDir;
}

AppConfig& AppConfig::Instance() {
    static AppConfig inst;
    return inst;
}

std::wstring AppConfig::GetExeDir() const {
    wchar_t path[MAX_PATH] = { 0 };
    GetModuleFileNameW(nullptr, path, MAX_PATH);
    std::wstring s(path);
    size_t pos = s.find_last_of(L"\\/");
    return (pos != std::wstring::npos) ? s.substr(0, pos) : L".";
}

void AppConfig::Load() {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::wstring iniPath = GetMFilesDataDir() + L"\\config.ini";
    wchar_t dirBuf[MAX_PATH] = { 0 };
    GetPrivateProfileStringW(L"General", L"SaveDir", L"", dirBuf, MAX_PATH, iniPath.c_str());
    saveDir_ = dirBuf;
    if (saveDir_.empty()) {
        wchar_t desktop[MAX_PATH] = { 0 };
        if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_DESKTOPDIRECTORY, nullptr, 0, desktop))) {
            saveDir_ = std::wstring(desktop) + L"\\MFiles";
        } else {
            saveDir_ = GetMFilesDataDir() + L"\\RecvFiles";
        }
    }
    CreateDirectoryW(saveDir_.c_str(), nullptr);

    UINT port = GetPrivateProfileIntW(L"General", L"Port", MFilesConst::DEFAULT_PORT, iniPath.c_str());
    if (port == 0 || port > 65535) port = MFilesConst::DEFAULT_PORT;
    listenPort_ = static_cast<uint16_t>(port);

    autoSendClipboard_ = (GetPrivateProfileIntW(L"General", L"AutoSendClipboard", 0, iniPath.c_str()) != 0);

    // 加载已配对设备 peers.dat
    savedPeers_.clear();
    bool needRewritePeers = false;
    std::wstring peersPath = GetMFilesDataDir() + L"\\peers.dat";
    std::ifstream ifs(peersPath, std::ios::binary);
    std::string line;
    while (std::getline(ifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        std::stringstream ss(line);
        std::string id, name, ip, portStr, code;
        if (std::getline(ss, id, '\t') &&
            std::getline(ss, name, '\t') &&
            std::getline(ss, ip, '\t') &&
            std::getline(ss, portStr, '\t')) {
            std::getline(ss, code, '\t');
            id = TrimCfgStr(id);
            if (id.empty()) {
                needRewritePeers = true;
                continue;
            }

            PeerInfo p;
            p.deviceId = id;
            p.name     = TrimCfgStr(name);
            p.ip       = TrimCfgStr(ip);
            p.port     = NormalizePeerPort(static_cast<uint16_t>(std::atoi(portStr.c_str())));
            p.pairCode = TrimCfgStr(code);

            bool dup = false;
            for (auto& existing : savedPeers_) {
                bool sameId = (existing.deviceId == p.deviceId);
                // 仅当 IP、端口与 6 位配对码三者全部相同时才判定为同一物理设备的历史残留记录
                bool sameReinstalledDevice = (!p.ip.empty() && !p.pairCode.empty() &&
                    existing.ip == p.ip &&
                    NormalizePeerPort(existing.port) == p.port &&
                    existing.pairCode == p.pairCode);
                if (sameId || sameReinstalledDevice) {
                    if (existing.pairCode.empty() && !p.pairCode.empty()) {
                        existing.pairCode = p.pairCode;
                    }
                    dup = true;
                    needRewritePeers = true;
                    break;
                }
            }
            if (dup) continue;

            savedPeers_.push_back(p);
        }
    }
    ifs.close();

    // savedPeers_ 始终按最近连接时间从新到旧排列，超出 MAX_SAVED_PEERS 台时移除末尾最久未连接的设备
    if (savedPeers_.size() > MFilesConst::MAX_SAVED_PEERS) {
        savedPeers_.resize(MFilesConst::MAX_SAVED_PEERS);
        needRewritePeers = true;
    }

    unpairedPeers_.clear();
    std::wstring unpairedPath = GetMFilesDataDir() + L"\\unpaired.dat";
    std::ifstream uifs(unpairedPath, std::ios::binary);
    while (std::getline(uifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        std::string uid = TrimCfgStr(line);
        if (!uid.empty() && std::find(unpairedPeers_.begin(), unpairedPeers_.end(), uid) == unpairedPeers_.end()) {
            unpairedPeers_.push_back(uid);
        }
    }
    uifs.close();

    if (needRewritePeers) {
        Save();
    }
}

void AppConfig::Save() {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::wstring iniPath = GetMFilesDataDir() + L"\\config.ini";
    WritePrivateProfileStringW(L"General", L"SaveDir", saveDir_.c_str(), iniPath.c_str());
    wchar_t portBuf[16] = { 0 };
    wsprintfW(portBuf, L"%u", listenPort_);
    WritePrivateProfileStringW(L"General", L"Port", portBuf, iniPath.c_str());
    WritePrivateProfileStringW(L"General", L"AutoSendClipboard", autoSendClipboard_ ? L"1" : L"0", iniPath.c_str());

    std::wstring peersPath = GetMFilesDataDir() + L"\\peers.dat";
    std::ofstream ofs(peersPath, std::ios::binary | std::ios::trunc);
    for (const auto& p : savedPeers_) {
        ofs << p.deviceId << '\t' << p.name << '\t' << p.ip << '\t' << NormalizePeerPort(p.port) << '\t' << p.pairCode << "\r\n";
    }

    std::wstring unpairedPath = GetMFilesDataDir() + L"\\unpaired.dat";
    std::ofstream uofs(unpairedPath, std::ios::binary | std::ios::trunc);
    for (const auto& uid : unpairedPeers_) {
        uofs << uid << "\r\n";
    }
}

bool AppConfig::IsAutoStartEnabled() const {
    HKEY hKey = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run", 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return false;
    }
    DWORD type = 0;
    DWORD size = 0;
    LONG res = RegQueryValueExW(hKey, L"MFiles-Windows", nullptr, &type, nullptr, &size);
    RegCloseKey(hKey);
    return (res == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && size > sizeof(wchar_t));
}

bool AppConfig::SetAutoStartEnabled(bool enable) {
    HKEY hKey = nullptr;
    if (enable) {
        if (RegCreateKeyExW(HKEY_CURRENT_USER, L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run", 0, nullptr,
            REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &hKey, nullptr) != ERROR_SUCCESS) {
            return false;
        }
        wchar_t exePath[MAX_PATH] = { 0 };
        GetModuleFileNameW(nullptr, exePath, MAX_PATH);
        std::wstring cmd = std::wstring(L"\"") + exePath + L"\" --silent";
        DWORD bytes = static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
        LONG res = RegSetValueExW(hKey, L"MFiles-Windows", 0, REG_SZ,
            reinterpret_cast<const BYTE*>(cmd.c_str()), bytes);
        RegCloseKey(hKey);
        return (res == ERROR_SUCCESS);
    } else {
        if (RegOpenKeyExW(HKEY_CURRENT_USER, L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run", 0, KEY_SET_VALUE, &hKey) != ERROR_SUCCESS) {
            return true;
        }
        LONG res = RegDeleteValueW(hKey, L"MFiles-Windows");
        RegCloseKey(hKey);
        return (res == ERROR_SUCCESS || res == ERROR_FILE_NOT_FOUND);
    }
}

std::vector<PeerInfo> AppConfig::GetSavedPeers() const {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    return savedPeers_;
}

bool AppConfig::FindSavedPeer(const std::string& deviceId, PeerInfo& outPeer) const {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    for (const auto& p : savedPeers_) {
        if (p.deviceId == cid) {
            outPeer = p;
            return true;
        }
    }
    return false;
}

void AppConfig::UpsertSavedPeer(const PeerInfo& peer) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    PeerInfo clean = peer;
    clean.deviceId  = TrimCfgStr(clean.deviceId);
    clean.name      = TrimCfgStr(clean.name);
    clean.ip        = TrimCfgStr(clean.ip);
    clean.port      = NormalizePeerPort(clean.port);
    clean.pairCode  = TrimCfgStr(clean.pairCode);
    clean.connected = false;
    if (clean.deviceId.empty()) return;

    for (const auto& old : savedPeers_) {
        if (old.deviceId == clean.deviceId && clean.pairCode.empty() && !old.pairCode.empty()) {
            clean.pairCode = old.pairCode;
            break;
        }
    }

    auto isSamePeerRecord = [&](const PeerInfo& old) -> bool {
        if (old.deviceId == clean.deviceId) return true;
        if (!clean.ip.empty() && !clean.pairCode.empty() &&
            old.ip == clean.ip &&
            NormalizePeerPort(old.port) == clean.port &&
            old.pairCode == clean.pairCode) {
            return true;
        }
        return false;
    };

    savedPeers_.erase(
        std::remove_if(savedPeers_.begin(), savedPeers_.end(), isSamePeerRecord),
        savedPeers_.end());
    // 每次连接（含重连）均将该设备移至首位，确保末尾始终为距离现在最久未连接的设备
    savedPeers_.insert(savedPeers_.begin(), clean);
    while (savedPeers_.size() > MFilesConst::MAX_SAVED_PEERS) {
        savedPeers_.pop_back();
    }
    Save();
}

void AppConfig::RemoveSavedPeer(const std::string& deviceId) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    savedPeers_.erase(
        std::remove_if(savedPeers_.begin(), savedPeers_.end(),
            [&](const PeerInfo& p) { return p.deviceId == cid; }),
        savedPeers_.end());
    Save();
}

bool AppConfig::MoveSavedPeerUp(const std::string& deviceId) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    for (size_t i = 1; i < savedPeers_.size(); ++i) {
        if (savedPeers_[i].deviceId == cid) {
            std::swap(savedPeers_[i - 1], savedPeers_[i]);
            Save();
            return true;
        }
    }
    return false;
}

bool AppConfig::MoveSavedPeerDown(const std::string& deviceId) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    for (size_t i = 0; i + 1 < savedPeers_.size(); ++i) {
        if (savedPeers_[i].deviceId == cid) {
            std::swap(savedPeers_[i], savedPeers_[i + 1]);
            Save();
            return true;
        }
    }
    return false;
}

bool AppConfig::IsPeerUnpaired(const std::string& deviceId) const {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    return std::find(unpairedPeers_.begin(), unpairedPeers_.end(), cid) != unpairedPeers_.end();
}

void AppConfig::MarkPeerUnpaired(const std::string& deviceId) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    if (cid.empty()) return;
    if (std::find(unpairedPeers_.begin(), unpairedPeers_.end(), cid) == unpairedPeers_.end()) {
        unpairedPeers_.push_back(cid);
        while (unpairedPeers_.size() > 200) {
            unpairedPeers_.erase(unpairedPeers_.begin());
        }
        Save();
    }
}

void AppConfig::ClearPeerUnpaired(const std::string& deviceId) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMutex);
    std::string cid = TrimCfgStr(deviceId);
    auto it = std::remove(unpairedPeers_.begin(), unpairedPeers_.end(), cid);
    if (it != unpairedPeers_.end()) {
        unpairedPeers_.erase(it, unpairedPeers_.end());
        Save();
    }
}
