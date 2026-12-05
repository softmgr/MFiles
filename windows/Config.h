// Config.h
#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include "Protocol.h"

const std::wstring& GetMFilesDataDir();

class AppConfig {
public:
    static AppConfig& Instance();
    void Load();
    void Save();

    std::wstring GetSaveDir() const { return saveDir_; }
    void SetSaveDir(const std::wstring& dir) { saveDir_ = dir; }

    uint16_t GetListenPort() const { return listenPort_; }
    void SetListenPort(uint16_t port) { listenPort_ = port; }

    bool GetAutoSendClipboard() const { return autoSendClipboard_; }
    void SetAutoSendClipboard(bool enable) { autoSendClipboard_ = enable; }

    bool IsAutoStartEnabled() const;
    bool SetAutoStartEnabled(bool enable);

    std::vector<PeerInfo> GetSavedPeers() const;
    bool FindSavedPeer(const std::string& deviceId, PeerInfo& outPeer) const;
    void UpsertSavedPeer(const PeerInfo& peer);
    void RemoveSavedPeer(const std::string& deviceId);
    bool MoveSavedPeerUp(const std::string& deviceId);
    bool MoveSavedPeerDown(const std::string& deviceId);
    bool IsPeerUnpaired(const std::string& deviceId) const;
    void MarkPeerUnpaired(const std::string& deviceId);
    void ClearPeerUnpaired(const std::string& deviceId);
    std::wstring GetExeDir() const;

private:
    AppConfig() = default;

    std::wstring saveDir_;
    uint16_t listenPort_ = 9527;
    bool autoSendClipboard_ = false;
    std::vector<PeerInfo> savedPeers_;
    std::vector<std::string> unpairedPeers_;
};
