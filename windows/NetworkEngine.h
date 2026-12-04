// NetworkEngine.h
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <atomic>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include "Protocol.h"
#include "DeviceIdentity.h"

struct PeerSession {
    SOCKET      sock = INVALID_SOCKET;
    PeerInfo    info;
    std::mutex  sendMutex;
    std::atomic<bool> alive{ true };
    std::atomic<uint64_t> lastSendMs{ 0 };
    std::atomic<uint64_t> lastRecvMs{ 0 };

    // 接收文件句柄复用状态
    uint64_t     recvTaskId = 0;
    uint32_t     recvFileIndex = UINT32_MAX;
    HANDLE       hWriteFile = INVALID_HANDLE_VALUE;
    std::wstring currentWritePath;
    uint64_t     recvTotalBytes = 0;
    uint64_t     recvDoneBytes = 0;
    uint64_t     recvStartTick = 0;
    uint32_t     recvFileCount = 0;
};

struct PeerDisplayItem {
    PeerInfo info;
    bool     onlineInLan = false; // 未连接但在局域网广播中在线
};

class NetworkEngine {
public:
    using NotifyCallback = std::function<void()>;
    using ClipboardCallback = std::function<void(const std::string& text)>;
    using AlertCallback = std::function<void(const std::wstring& msg)>;
    using TrayNotifyCallback = std::function<void(const std::wstring& title, const std::wstring& msg)>;

    static NetworkEngine& Instance();

    bool Start(uint16_t port);
    void Stop();
    bool RestartListener(uint16_t newPort);

    void ConnectToPeer(const std::string& ip, uint16_t port, const std::string& targetPairCode, const std::string& targetDeviceId = "");
    void DisconnectPeer(const std::string& deviceId);
    void UnpairPeer(const std::string& deviceId);

    std::vector<PeerDisplayItem> GetAllPeersMerged() const;
    std::vector<PeerInfo> GetConnectedPeers() const;
    std::vector<DiscoveredDevice> GetDiscoveredDevices() const;
    std::vector<std::string> GetLocalIPv4s() const;
    std::string GetPrimaryQrIPv4() const;
    LocalIdentity GetIdentity() const { return identity_; }

    void AppendLog(const std::wstring& msg);
    std::wstring GetLogsText() const;

    void SendClipboardToTargets(const std::string& text, const std::vector<std::string>& targetDeviceIds);
    void SendFilesToTargets(const std::vector<std::wstring>& filePaths, const std::vector<std::string>& targetDeviceIds);
    void AbortCurrentTransfer();
    ProgressSnapshot GetProgress() const;

    NotifyCallback    onPeersChanged;
    NotifyCallback    onPeerConnected;
    NotifyCallback    onDiscoveryChanged;
    NotifyCallback    onProgressChanged;
    NotifyCallback    onLogsChanged;
    ClipboardCallback onClipboardReceived;
    AlertCallback     onAlert;
    TrayNotifyCallback onTrayNotify;

private:
    NetworkEngine() = default;
    void AcceptLoop();
    void DiscoveryRecvLoop();
    void DiscoverySendLoop();
    void HeartbeatLoop();
    void HandleClientSocket(SOCKET s, std::string remoteIp, bool isOutbound, std::string expectedPairCode);
    std::vector<uint32_t> GetAllBroadcastAddrs() const;

    bool SendEncryptedFrame(PeerSession& session, const std::vector<uint8_t>& plain);
    bool RecvEncryptedFrame(SOCKET s, std::vector<uint8_t>& outPlain);
    void CloseSessionFile(PeerSession& session, bool deletePartial);
    std::wstring BuildUniqueSavePath(const std::wstring& rawUtf16Name);

    LocalIdentity identity_;
    std::atomic<bool> running_{ false };
    uint16_t listenPort_ = 9527;
    SOCKET listenSock_ = INVALID_SOCKET;
    SOCKET udpSock_    = INVALID_SOCKET;

    mutable std::mutex sessionsMutex_;
    std::map<std::string, std::shared_ptr<PeerSession>> sessions_;

    mutable std::mutex discoveryMutex_;
    std::map<std::string, DiscoveredDevice> discovered_;

    mutable std::mutex logMutex_;
    std::deque<std::wstring> logs_;

    mutable std::mutex progressMutex_;
    ProgressSnapshot progress_;
    std::atomic<bool> abortRequested_{ false };
    std::atomic<uint64_t> activeTaskId_{ 0 };
};
