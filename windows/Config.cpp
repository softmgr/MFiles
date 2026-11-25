#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <fstream>
#include <sstream>
#include <algorithm>
#include "Config.h"
#include "Constants.h"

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
    std::wstring iniPath = GetExeDir() + L"\\config.ini";
    wchar_t dirBuf[MAX_PATH] = { 0 };
    GetPrivateProfileStringW(L"General", L"SaveDir", L"", dirBuf, MAX_PATH, iniPath.c_str());
    saveDir_ = dirBuf;
    if (saveDir_.empty()) {
        wchar_t desktop[MAX_PATH] = { 0 };
        if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_DESKTOPDIRECTORY, nullptr, 0, desktop))) {
            saveDir_ = std::wstring(desktop) + L"\\MFiles";
        } else {
            saveDir_ = GetExeDir() + L"\\RecvFiles";
        }
    }
    CreateDirectoryW(saveDir_.c_str(), nullptr);

    UINT port = GetPrivateProfileIntW(L"General", L"Port", MFilesConst::DEFAULT_PORT, iniPath.c_str());
    if (port == 0 || port > 65535) port = MFilesConst::DEFAULT_PORT;
    listenPort_ = static_cast<uint16_t>(port);

    // 加载已配对设备 peers.dat
    savedPeers_.clear();
    std::wstring peersPath = GetExeDir() + L"\\peers.dat";
    std::ifstream ifs(peersPath, std::ios::binary);
    std::string line;
    while (std::getline(ifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        std::stringstream ss(line);
        std::string id, name, ip, portStr, code;
        if (std::getline(ss, id, '\t') &&
            std::getline(ss, name, '\t') &&
            std::getline(ss, ip, '\t') &&
            std::getline(ss, portStr, '\t') &&
            std::getline(ss, code, '\t')) {
            PeerInfo p;
            p.deviceId = id;
            p.name     = name;
            p.ip       = ip;
            p.port     = static_cast<uint16_t>(std::atoi(portStr.c_str()));
            p.pairCode = code;
            savedPeers_.push_back(p);
        }
    }
}

void AppConfig::Save() {
    std::wstring iniPath = GetExeDir() + L"\\config.ini";
    WritePrivateProfileStringW(L"General", L"SaveDir", saveDir_.c_str(), iniPath.c_str());
    wchar_t portBuf[16] = { 0 };
    wsprintfW(portBuf, L"%u", listenPort_);
    WritePrivateProfileStringW(L"General", L"Port", portBuf, iniPath.c_str());

    std::wstring peersPath = GetExeDir() + L"\\peers.dat";
    std::ofstream ofs(peersPath, std::ios::binary | std::ios::trunc);
    for (const auto& p : savedPeers_) {
        ofs << p.deviceId << '\t' << p.name << '\t' << p.ip << '\t' << p.port << '\t' << p.pairCode << "\r\n";
    }
}

std::vector<PeerInfo> AppConfig::GetSavedPeers() const {
    return savedPeers_;
}

bool AppConfig::FindSavedPeer(const std::string& deviceId, PeerInfo& outPeer) const {
    for (const auto& p : savedPeers_) {
        if (p.deviceId == deviceId) {
            outPeer = p;
            return true;
        }
    }
    return false;
}

void AppConfig::UpsertSavedPeer(const PeerInfo& peer) {
    for (auto& p : savedPeers_) {
        if (p.deviceId == peer.deviceId) {
            p = peer;
            Save();
            return;
        }
    }
    savedPeers_.push_back(peer);
    Save();
}

void AppConfig::RemoveSavedPeer(const std::string& deviceId) {
    savedPeers_.erase(
        std::remove_if(savedPeers_.begin(), savedPeers_.end(),
            [&](const PeerInfo& p) { return p.deviceId == deviceId; }),
        savedPeers_.end());
    Save();
}
