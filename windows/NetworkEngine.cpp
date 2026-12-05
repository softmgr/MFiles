// NetworkEngine.cpp
#include "HistoryDatabase.h"
#include "NetworkEngine.h"
#include "Constants.h"
#include "Crypto.h"
#include "Config.h"
#include <iphlpapi.h>
#include <thread>
#include <algorithm>
#include <set>
#include <cstdio>

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "iphlpapi.lib")

#if __has_include("version.h")
#include "version.h"
#endif
#ifndef MFILES_VERSION_STR
#define MFILES_VERSION_STR "1.0.0"
#endif

#ifndef IF_TYPE_WWANPP
#define IF_TYPE_WWANPP 243
#endif
#ifndef IF_TYPE_WWANPP2
#define IF_TYPE_WWANPP2 244
#endif

using MutexGuard = std::lock_guard<std::mutex>;
static std::mutex g_recvFileMutex;
static std::map<std::string, uint64_t> g_abortedRecvTaskIds;
static std::mutex g_sendAbortMutex;
static std::set<std::string> g_activeSendTargets;
static std::set<std::string> g_abortedSendTargets;
static std::atomic<bool> g_peerAbortedSend{ false };
struct UdpPeerEndpoint {
    std::string ip;
    uint16_t udpPort = 0;
    uint16_t tcpPort = 0;
    uint64_t lastSeenTick = 0;
};
static std::mutex g_udpEndpointMutex;
static std::map<std::string, UdpPeerEndpoint> g_udpEndpoints;

static std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring out(len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), len);
    return out;
}

static std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    std::string out(len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), len, nullptr, nullptr);
    return out;
}

static size_t CountUtf8Chars(const std::string& s) {
    size_t count = 0;
    for (unsigned char c : s) {
        if ((c & 0xC0) != 0x80) ++count;
    }
    return count;
}

static std::string TrimStr(const std::string& s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return {};
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

static bool SendAllBytes(SOCKET s, const uint8_t* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int n = send(s, reinterpret_cast<const char*>(data + sent), static_cast<int>(len - sent), 0);
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

static bool RecvAllBytes(SOCKET s, uint8_t* buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        int n = recv(s, reinterpret_cast<char*>(buf + got), static_cast<int>(len - got), 0);
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

static void SendMFCRPacket(SOCKET udpSock, const std::string& ip, uint16_t udpPort, uint16_t myTcpPort, const std::string& myDeviceId) {
    if (udpSock == INVALID_SOCKET || ip.empty() || udpPort == 0) return;
    sockaddr_in dst{};
    dst.sin_family = AF_INET;
    dst.sin_port = htons(udpPort);
    if (inet_pton(AF_INET, ip.c_str(), &dst.sin_addr) != 1) return;

    std::vector<uint8_t> pkt = { 'M', 'F', 'C', 'R' };
    pkt.push_back(static_cast<uint8_t>((myTcpPort >> 8) & 0xFF));
    pkt.push_back(static_cast<uint8_t>(myTcpPort & 0xFF));
    pkt.push_back(static_cast<uint8_t>(myDeviceId.size()));
    pkt.insert(pkt.end(), myDeviceId.begin(), myDeviceId.end());
    sendto(udpSock, reinterpret_cast<const char*>(pkt.data()), static_cast<int>(pkt.size()), 0,
        reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
}

static void AppendPairedIdsExtension(std::vector<uint8_t>& pkt) {
    auto peers = AppConfig::Instance().GetSavedPeers();
    std::vector<std::string> ids;
    for (const auto& p : peers) {
        std::string cid = TrimStr(p.deviceId);
        if (!cid.empty()) {
            ids.push_back(cid);
            if (ids.size() >= 20) break;
        }
    }
    pkt.push_back(0x01);
    pkt.push_back(static_cast<uint8_t>(ids.size()));
    for (const auto& pid : ids) {
        uint8_t len = static_cast<uint8_t>((std::min<size_t>)(pid.size(), 255));
        pkt.push_back(len);
        pkt.insert(pkt.end(), pid.begin(), pid.begin() + len);
    }
}

namespace {
    struct RankedWinIPv4 {
        std::string ip;
        int priority = 99;
        bool isHotspot = false;
    };

    std::wstring ToLowerWideStr(const wchar_t* s) {
        if (!s) return {};
        std::wstring out(s);
        for (wchar_t& ch : out) {
            if (ch >= L'A' && ch <= L'Z') {
                ch = static_cast<wchar_t>(ch - L'A' + L'a');
            }
        }
        return out;
    }

    bool IsWinHotspotOrVirtualAdapter(
        const IP_ADAPTER_ADDRESSES* curr,
        const std::wstring& descLower,
        const std::wstring& friendlyLower
    ) {
        const wchar_t* virtualKeywords[] = {
            L"wi-fi direct",
            L"hosted network",
            L"virtual adapter",
            L"virtualbox",
            L"vmware",
            L"hyper-v",
            L"vethernet",
            L"wsl",
            L"wintun",
            L"wireguard",
            L"zerotier",
            L"tailscale",
            L"tap-windows",
            L"openvpn",
            L"loopback",
            L"vpn"
        };
        for (const wchar_t* kw : virtualKeywords) {
            if (descLower.find(kw) != std::wstring::npos) {
                return true;
            }
        }
        // Windows 移动热点虚拟共享网卡名称通常带有 '*'（如 "本地连接* 10" / "Local Area Connection* 10"）且无默认网关
        if (friendlyLower.find(L'*') != std::wstring::npos && curr->FirstGatewayAddress == nullptr) {
            return true;
        }
        return false;
    }

    std::vector<RankedWinIPv4> CollectRankedWinIPv4s() {
        std::vector<RankedWinIPv4> ranked;
        ULONG outBufLen = 15000;
        std::vector<uint8_t> buffer(outBufLen);
        auto* pAddresses = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data());
        ULONG flags = GAA_FLAG_INCLUDE_PREFIX | GAA_FLAG_INCLUDE_GATEWAYS;
        if (GetAdaptersAddresses(AF_INET, flags, nullptr, pAddresses, &outBufLen) != NO_ERROR) {
            return ranked;
        }

        for (auto* curr = pAddresses; curr; curr = curr->Next) {
            if (curr->OperStatus != IfOperStatusUp ||
                curr->IfType == IF_TYPE_SOFTWARE_LOOPBACK ||
                curr->IfType == IF_TYPE_TUNNEL) {
                continue;
            }

            std::wstring descLower = ToLowerWideStr(curr->Description);
            std::wstring friendlyLower = ToLowerWideStr(curr->FriendlyName);
            bool hasGateway = (curr->FirstGatewayAddress != nullptr);
            bool hotspot = IsWinHotspotOrVirtualAdapter(curr, descLower, friendlyLower);

            for (auto* ua = curr->FirstUnicastAddress; ua; ua = ua->Next) {
                if (!ua->Address.lpSockaddr || ua->Address.lpSockaddr->sa_family != AF_INET) {
                    continue;
                }
                auto* sa = reinterpret_cast<sockaddr_in*>(ua->Address.lpSockaddr);
                uint32_t ipHost = ntohl(sa->sin_addr.s_addr);
                // 过滤 127.0.0.0/8 回环与 169.254.0.0/16 APIPA 链路本地地址
                if ((ipHost & 0xFF000000u) == 0x7F000000u || (ipHost & 0xFFFF0000u) == 0xA9FE0000u) {
                    continue;
                }

                char ipStr[INET_ADDRSTRLEN] = { 0 };
                inet_ntop(AF_INET, &sa->sin_addr, ipStr, sizeof(ipStr));
                std::string ip(ipStr);
                if (ip.empty()) continue;

                int priority = 3;
                if (hotspot) {
                    priority = 10;
                } else if (curr->IfType == IF_TYPE_IEEE80211) {
                    priority = hasGateway ? 0 : 1; // 真实无线 Wi-Fi 最高优先级
                } else if (curr->IfType == IF_TYPE_ETHERNET_CSMACD) {
                    priority = hasGateway ? 0 : 1; // 有线局域网同级
                } else if (curr->IfType == IF_TYPE_WWANPP || curr->IfType == IF_TYPE_WWANPP2 || curr->IfType == IF_TYPE_PPP) {
                    priority = 2; // 蜂窝移动数据次之
                }

                auto existingIt = std::find_if(ranked.begin(), ranked.end(), [&](const RankedWinIPv4& item) {
                    return item.ip == ip;
                });
                if (existingIt == ranked.end()) {
                    ranked.push_back({ ip, priority, hotspot });
                } else if (priority < existingIt->priority) {
                    existingIt->priority = priority;
                    existingIt->isHotspot = hotspot;
                }
            }
        }

        std::stable_sort(ranked.begin(), ranked.end(), [](const RankedWinIPv4& a, const RankedWinIPv4& b) {
            return a.priority < b.priority;
        });
        return ranked;
    }
}

NetworkEngine& NetworkEngine::Instance() {
    static NetworkEngine inst;
    return inst;
}

void NetworkEngine::AppendLog(const std::wstring& msg) {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    wchar_t ts[32] = { 0 };
    swprintf_s(ts, L"[%02d:%02d:%02d] ", st.wHour, st.wMinute, st.wSecond);
    {
        MutexGuard lk(logMutex_);
        logs_.push_front(std::wstring(ts) + msg);
        while (logs_.size() > 1000) logs_.pop_back();
    }
    if (onLogsChanged) onLogsChanged();
}

std::wstring NetworkEngine::GetLogsText() const {
    MutexGuard lk(logMutex_);
    std::wstring all;
    for (size_t i = 0; i < logs_.size(); ++i) {
        if (i > 0) all += L"\r\n";
        all += logs_[i];
    }
    return all;
}

bool NetworkEngine::Start(uint16_t port) {
    HistoryDatabase::Instance().InitializeAsync();

    WSADATA wsa{};
    WSAStartup(MAKEWORD(2, 2), &wsa);
    identity_ = GetLocalDeviceIdentity();
    listenPort_ = port;
    running_ = true;

    listenSock_ = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listenSock_ == INVALID_SOCKET) return false;

    BOOL opt = TRUE;
    setsockopt(listenSock_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&opt), sizeof(opt));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = INADDR_ANY;
    addr.sin_port = htons(listenPort_);
    if (bind(listenSock_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == SOCKET_ERROR ||
        listen(listenSock_, SOMAXCONN) == SOCKET_ERROR) {
        closesocket(listenSock_);
        listenSock_ = INVALID_SOCKET;
        return false;
    }

    udpSock_ = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (udpSock_ != INVALID_SOCKET) {
        setsockopt(udpSock_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&opt), sizeof(opt));
        setsockopt(udpSock_, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<const char*>(&opt), sizeof(opt));
        sockaddr_in uaddr{};
        uaddr.sin_family = AF_INET;
        uaddr.sin_addr.s_addr = INADDR_ANY;
        uaddr.sin_port = htons(MFilesConst::DISCOVERY_UDP_PORT);
        bind(udpSock_, reinterpret_cast<sockaddr*>(&uaddr), sizeof(uaddr));
    }

    AppendLog(std::wstring(MFilesConst::APP_NAME) + L" " + Utf8ToWide(MFILES_VERSION_STR) +
        L" 服务已启动，配对码：" + Utf8ToWide(identity_.pairCode));

    std::thread([]() {
        std::wstring saveDir = AppConfig::Instance().GetSaveDir();
        WIN32_FIND_DATAW fd{};
        HANDLE hFind = FindFirstFileW((saveDir + L"\\*.mfiles_part_tmp").c_str(), &fd);
        if (hFind != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
                    DeleteFileW((saveDir + L"\\" + fd.cFileName).c_str());
                }
            } while (FindNextFileW(hFind, &fd));
            FindClose(hFind);
        }
    }).detach();

    std::thread(&NetworkEngine::AcceptLoop, this).detach();
    std::thread(&NetworkEngine::DiscoveryRecvLoop, this).detach();
    std::thread(&NetworkEngine::DiscoverySendLoop, this).detach();
    std::thread(&NetworkEngine::HeartbeatLoop, this).detach();
    return true;
}

void NetworkEngine::Stop() {
    running_ = false;
    if (listenSock_ != INVALID_SOCKET) {
        closesocket(listenSock_);
        listenSock_ = INVALID_SOCKET;
    }
    if (udpSock_ != INVALID_SOCKET) {
        closesocket(udpSock_);
        udpSock_ = INVALID_SOCKET;
    }
    MutexGuard lk(sessionsMutex_);
    for (auto& kv : sessions_) {
        kv.second->alive = false;
        closesocket(kv.second->sock);
        CloseSessionFile(*kv.second, true);
    }
    sessions_.clear();
}

bool NetworkEngine::RestartListener(uint16_t newPort) {
    if (newPort == listenPort_ && listenSock_ != INVALID_SOCKET) return true;
    if (listenSock_ != INVALID_SOCKET) {
        closesocket(listenSock_);
        listenSock_ = INVALID_SOCKET;
    }
    listenPort_ = newPort;
    listenSock_ = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listenSock_ == INVALID_SOCKET) return false;
    BOOL opt = TRUE;
    setsockopt(listenSock_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&opt), sizeof(opt));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = INADDR_ANY;
    addr.sin_port = htons(listenPort_);
    if (bind(listenSock_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == SOCKET_ERROR ||
        listen(listenSock_, SOMAXCONN) == SOCKET_ERROR) {
        closesocket(listenSock_);
        listenSock_ = INVALID_SOCKET;
        return false;
    }
    AppendLog(L"监听端口已变更为：" + std::to_wstring(listenPort_));
    std::thread(&NetworkEngine::AcceptLoop, this).detach();
    return true;
}

void NetworkEngine::AcceptLoop() {
    while (running_ && listenSock_ != INVALID_SOCKET) {
        sockaddr_in clientAddr{};
        int addrLen = sizeof(clientAddr);
        SOCKET cs = accept(listenSock_, reinterpret_cast<sockaddr*>(&clientAddr), &addrLen);
        if (cs == INVALID_SOCKET) break;
        char ipStr[INET_ADDRSTRLEN] = { 0 };
        inet_ntop(AF_INET, &clientAddr.sin_addr, ipStr, sizeof(ipStr));
        std::thread(&NetworkEngine::HandleClientSocket, this, cs, std::string(ipStr), false, std::string()).detach();
    }
}

void NetworkEngine::ConnectToPeer(const std::string& ip, uint16_t port, const std::string& targetPairCode, const std::string& targetDeviceId) {
    std::thread([this, ip, port, targetPairCode, targetDeviceId]() {
        std::string resolvedDevId = TrimStr(targetDeviceId);
        if (!resolvedDevId.empty()) {
            PeerInfo savedCheck;
            if (!AppConfig::Instance().FindSavedPeer(resolvedDevId, savedCheck)) {
                AppendLog(L"拒绝连接：未在已配对设备列表中找到该设备");
                return;
            }
        }

        AppendLog(L"正在连接 " + Utf8ToWide(ip) + L":" + std::to_wstring(port) + L" ...");
        if (resolvedDevId.empty()) {
            for (const auto& sp : AppConfig::Instance().GetSavedPeers()) {
                if (sp.ip == ip && (targetPairCode.empty() || sp.pairCode == targetPairCode)) {
                    resolvedDevId = TrimStr(sp.deviceId);
                    break;
                }
            }
        }

        std::vector<uint16_t> targetUdpPorts;
        {
            MutexGuard ulk(g_udpEndpointMutex);
            uint64_t now = GetTickCount64();
            if (!resolvedDevId.empty()) {
                auto it = g_udpEndpoints.find(resolvedDevId);
                if (it != g_udpEndpoints.end() && it->second.udpPort != 0 && (now - it->second.lastSeenTick) < 120000) {
                    targetUdpPorts.push_back(it->second.udpPort);
                }
            }
            if (targetUdpPorts.empty()) {
                for (const auto& kv : g_udpEndpoints) {
                    if (kv.second.ip == ip && kv.second.udpPort != 0 && (now - kv.second.lastSeenTick) < 120000) {
                        if (std::find(targetUdpPorts.begin(), targetUdpPorts.end(), kv.second.udpPort) == targetUdpPorts.end()) {
                            targetUdpPorts.push_back(kv.second.udpPort);
                        }
                    }
                }
            }
        }

        // 若对方位于下层 NAT 路由器后方，预先通过活跃 UDP 孔洞发送反向回连请求
        bool sentReverseReq = false;
        for (uint16_t uPort : targetUdpPorts) {
            if (uPort != MFilesConst::DISCOVERY_UDP_PORT) {
                SendMFCRPacket(udpSock_, ip, uPort, listenPort_, identity_.deviceId);
                sentReverseReq = true;
            }
        }

        SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (s == INVALID_SOCKET) {
            if (onAlert) onAlert(L"创建网络套接字失败。");
            return;
        }
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(port);
        if (inet_pton(AF_INET, ip.c_str(), &addr.sin_addr) != 1) {
            closesocket(s);
            AppendLog(L"连接失败：IP 地址格式无效");
            if (onAlert) onAlert(L"IP 地址格式无效。");
            return;
        }

        u_long nonBlock = 1;
        ioctlsocket(s, FIONBIO, &nonBlock);
        int connRes = connect(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
        bool tcpConnected = (connRes == 0);
        if (!tcpConnected && WSAGetLastError() == WSAEWOULDBLOCK) {
            fd_set wfds, efds;
            FD_ZERO(&wfds);
            FD_ZERO(&efds);
            FD_SET(s, &wfds);
            FD_SET(s, &efds);
            timeval tv{};
            tv.tv_sec = 1;
            tv.tv_usec = 500000;
            if (select(0, nullptr, &wfds, &efds, &tv) > 0 && FD_ISSET(s, &wfds)) {
                int soErr = 0;
                int optLen = sizeof(soErr);
                getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&soErr), &optLen);
                tcpConnected = (soErr == 0);
            }
        }
        u_long blockMode = 0;
        ioctlsocket(s, FIONBIO, &blockMode);

        if (tcpConnected) {
            HandleClientSocket(s, ip, true, targetPairCode);
            return;
        }
        closesocket(s);

        // 直连被下层路由器防火墙拦截时，补发反向回连请求并等待对端入站 TCP
        if (!targetUdpPorts.empty()) {
            if (!sentReverseReq) {
                for (uint16_t uPort : targetUdpPorts) {
                    SendMFCRPacket(udpSock_, ip, uPort, listenPort_, identity_.deviceId);
                }
            }
            for (int i = 0; i < 25; ++i) {
                Sleep(100);
                MutexGuard slk(sessionsMutex_);
                if (!resolvedDevId.empty()) {
                    auto sit = sessions_.find(resolvedDevId);
                    if (sit != sessions_.end() && sit->second && sit->second->alive) return;
                } else {
                    for (const auto& kv : sessions_) {
                        if (kv.second && kv.second->alive && kv.second->info.ip == ip) return;
                    }
                }
            }
        }

        AppendLog(L"无法连接到目标设备：" + Utf8ToWide(ip));
        if (onAlert) onAlert(L"无法连接到目标设备，请检查 IP、端口或防火墙设置。");
    }).detach();
}

void NetworkEngine::DisconnectPeer(const std::string& deviceId) {
    std::string cleanId = TrimStr(deviceId);
    std::shared_ptr<PeerSession> target;
    {
        MutexGuard lk(sessionsMutex_);
        auto it = sessions_.find(cleanId);
        if (it != sessions_.end()) {
            target = it->second;
            sessions_.erase(it);
        }
    }
    if (target) {
        // 主动断开前发送 0x09 通知对端（对端收到后同样取消自动重连）
        PeerSession& sessRef = *target;
        std::vector<uint8_t> discPkt = { static_cast<uint8_t>(PacketCmd::PeerDisconnect) };
        SendEncryptedFrame(sessRef, discPkt);
        Sleep(30);

        sessRef.alive = false;
        closesocket(sessRef.sock);
        CloseSessionFile(sessRef, true);

        // 主动断开后直接写入在线发现缓存，使列表立即平滑显示为 [在线]
        {
            MutexGuard dlk(discoveryMutex_);
            discovered_[cleanId] = { cleanId, sessRef.info.name, sessRef.info.ip, sessRef.info.port, GetTickCount64() };
        }
        AppendLog(L"已主动断开设备：" + Utf8ToWide(sessRef.info.name));
    }
    if (onPeersChanged) onPeersChanged();
    if (onDiscoveryChanged) onDiscoveryChanged();
}

void NetworkEngine::UnpairPeer(const std::string& deviceId) {
    std::string cleanId = TrimStr(deviceId);
    PeerInfo savedCopy;
    bool hadSaved = AppConfig::Instance().FindSavedPeer(cleanId, savedCopy);

    std::shared_ptr<PeerSession> target;
    {
        MutexGuard lk(sessionsMutex_);
        auto it = sessions_.find(cleanId);
        if (it != sessions_.end()) {
            target = it->second;
            sessions_.erase(it);
        }
    }

    AppConfig::Instance().MarkPeerUnpaired(cleanId);
    AppConfig::Instance().RemoveSavedPeer(cleanId);

    if (target) {
        PeerSession& sessRef = *target;
        std::vector<uint8_t> unpairPkt = { static_cast<uint8_t>(PacketCmd::PeerUnpair) };
        SendEncryptedFrame(sessRef, unpairPkt);
        Sleep(30);
        sessRef.alive = false;
        closesocket(sessRef.sock);
        CloseSessionFile(sessRef, true);
        AppendLog(L"已解除与 " + Utf8ToWide(sessRef.info.name) + L" 的配对");
    } else if (hadSaved && !savedCopy.ip.empty()) {
        // 若当前处于已断开状态但对端仍在线，后台短连接通知对端同步解除配对
        std::thread([this, savedCopy]() {
            SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            if (s == INVALID_SOCKET) return;
            DWORD timeoutMs = 1500;
            setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));

            sockaddr_in addr{};
            addr.sin_family = AF_INET;
            uint16_t port = (savedCopy.port > 0) ? savedCopy.port : MFilesConst::DEFAULT_PORT;
            addr.sin_port = htons(port);
            if (inet_pton(AF_INET, savedCopy.ip.c_str(), &addr.sin_addr) == 1 &&
                connect(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) {
                PeerSession tmp;
                tmp.sock = s;
                std::vector<uint8_t> req;
                req.push_back(static_cast<uint8_t>(PacketCmd::AuthReq));
                req.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
                req.insert(req.end(), identity_.deviceId.begin(), identity_.deviceId.end());
                req.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
                req.insert(req.end(), identity_.deviceName.begin(), identity_.deviceName.end());
                WriteU16BE(req, listenPort_);
                req.push_back(static_cast<uint8_t>(savedCopy.pairCode.size()));
                req.insert(req.end(), savedCopy.pairCode.begin(), savedCopy.pairCode.end());
                req.push_back(static_cast<uint8_t>(identity_.pairCode.size()));
                req.insert(req.end(), identity_.pairCode.begin(), identity_.pairCode.end());
                std::vector<uint8_t> ack;
                if (SendEncryptedFrame(tmp, req) && RecvEncryptedFrame(s, ack)) {
                    std::vector<uint8_t> unpairPkt = { static_cast<uint8_t>(PacketCmd::PeerUnpair) };
                    SendEncryptedFrame(tmp, unpairPkt);
                    Sleep(30);
                }
            }
            closesocket(s);
        }).detach();
        AppendLog(L"已删除配对记录：" + Utf8ToWide(savedCopy.name));
    }

    if (onPeersChanged) onPeersChanged();
    if (onDiscoveryChanged) onDiscoveryChanged();
}

bool NetworkEngine::SendEncryptedFrame(PeerSession& session, const std::vector<uint8_t>& plain) {
    std::vector<uint8_t> cipherBlob;
    if (!CryptoEngine::Instance().Encrypt(plain, cipherBlob)) return false;

    std::vector<uint8_t> header;
    header.reserve(6);
    WriteU16BE(header, MFilesConst::FRAME_MAGIC);
    WriteU32BE(header, static_cast<uint32_t>(cipherBlob.size()));

    MutexGuard lk(session.sendMutex);
    if (!session.alive || session.sock == INVALID_SOCKET) return false;
    if (!SendAllBytes(session.sock, header.data(), header.size())) return false;
    if (!SendAllBytes(session.sock, cipherBlob.data(), cipherBlob.size())) return false;
    session.lastSendMs = GetTickCount64();
    return true;
}

bool NetworkEngine::RecvEncryptedFrame(SOCKET s, std::vector<uint8_t>& outPlain) {
    uint8_t hdr[6] = { 0 };
    if (!RecvAllBytes(s, hdr, 6)) return false;
    uint16_t magic = ReadU16BE(hdr);
    uint32_t len   = ReadU32BE(hdr + 2);
    if (magic != MFilesConst::FRAME_MAGIC || len == 0 || len > MFilesConst::MAX_FRAME_SIZE) {
        return false;
    }
    std::vector<uint8_t> cipherBlob(len);
    if (!RecvAllBytes(s, cipherBlob.data(), len)) return false;
    return CryptoEngine::Instance().Decrypt(cipherBlob.data(), cipherBlob.size(), outPlain);
}

void NetworkEngine::HandleClientSocket(SOCKET s, std::string remoteIp, bool isOutbound, std::string expectedPairCode) {
    BOOL nodelay = TRUE;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));
    DWORD hsTimeoutMs = 4000;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&hsTimeoutMs), sizeof(hsTimeoutMs));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&hsTimeoutMs), sizeof(hsTimeoutMs));

    auto session = std::make_shared<PeerSession>();
    session->sock = s;
    session->lastSendMs = GetTickCount64();
    session->lastRecvMs = GetTickCount64();

    if (isOutbound) {
        bool isReconnect = false;

        // 仅当 IP 与已保存配对码均一致（或未指定新配对码）时才按已配对重连；若输入了新配对码则按首次配对处理
        for (const auto& sp : AppConfig::Instance().GetSavedPeers()) {
            if (sp.ip == remoteIp && (expectedPairCode.empty() || sp.pairCode == expectedPairCode)) {
                isReconnect = true;
                break;
            }
        }

        // 主动发起方发送 AuthReq
        std::vector<uint8_t> req;
        req.push_back(static_cast<uint8_t>(PacketCmd::AuthReq));
        req.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
        req.insert(req.end(), identity_.deviceId.begin(), identity_.deviceId.end());
        req.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
        req.insert(req.end(), identity_.deviceName.begin(), identity_.deviceName.end());
        WriteU16BE(req, listenPort_);
        req.push_back(static_cast<uint8_t>(expectedPairCode.size()));
        req.insert(req.end(), expectedPairCode.begin(), expectedPairCode.end());
        // 附带本机自身配对码，供对端保存
        req.push_back(static_cast<uint8_t>(identity_.pairCode.size()));
        req.insert(req.end(), identity_.pairCode.begin(), identity_.pairCode.end());
        req.push_back(isReconnect ? 0x01 : 0x00);

        if (!SendEncryptedFrame(*session, req)) {
            closesocket(s);
            return;
        }
        std::vector<uint8_t> ack;
        if (!RecvEncryptedFrame(s, ack) || ack.size() < 6 || ack[0] != static_cast<uint8_t>(PacketCmd::AuthAck)) {
            closesocket(s);
            AppendLog(L"握手失败：加密密钥不匹配");
            if (onAlert) onAlert(L"握手失败或加密密钥不匹配。");
            return;
        }
        uint8_t status = ack[1];
        size_t pos = 2;
        uint8_t idLen = ack[pos++];
        if (pos + idLen + 1 > ack.size()) { closesocket(s); return; }
        std::string peerId = TrimStr(std::string(reinterpret_cast<char*>(&ack[pos]), idLen)); pos += idLen;
        uint8_t nameLen = ack[pos++];
        if (pos + nameLen + 2 > ack.size()) { closesocket(s); return; }
        std::string peerName = TrimStr(std::string(reinterpret_cast<char*>(&ack[pos]), nameLen)); pos += nameLen;
        uint16_t peerPort = ReadU16BE(&ack[pos]); pos += 2;

        if (status == 0x02) {
            closesocket(s);
            AppConfig::Instance().RemoveSavedPeer(peerId);
            AppendLog(L"检测到设备 " + Utf8ToWide(peerName) + L" 已重置或解除配对，已自动清除本机配对记录");
            if (onPeersChanged) onPeersChanged();
            if (onDiscoveryChanged) onDiscoveryChanged();
            return;
        }
        if (status != 0) {
            closesocket(s);
            AppendLog(L"配对失败：6位配对码错误");
            if (onAlert) onAlert(L"配对码校验失败，请核对对方设备的6位配对码。");
            return;
        }

        std::string storedCode = expectedPairCode;
        if (storedCode.empty() && pos < ack.size()) {
            uint8_t ownLen = ack[pos++];
            if (pos + ownLen <= ack.size()) {
                storedCode = TrimStr(std::string(reinterpret_cast<char*>(&ack[pos]), ownLen));
            }
        }

        uint16_t effectivePort = (peerPort > 0) ? peerPort : MFilesConst::DEFAULT_PORT;
        AppConfig::Instance().ClearPeerUnpaired(peerId);
        session->info = { peerId, peerName, remoteIp, effectivePort, storedCode, true };
        AppConfig::Instance().UpsertSavedPeer(session->info);
        {
            MutexGuard dlk(discoveryMutex_);
            discovered_[session->info.deviceId] = {
                session->info.deviceId, session->info.name, remoteIp, effectivePort, GetTickCount64()
            };
        }
    } else {
        // 被动接收方等待 AuthReq
        std::vector<uint8_t> req;
        if (!RecvEncryptedFrame(s, req) || req.size() < 6 || req[0] != static_cast<uint8_t>(PacketCmd::AuthReq)) {
            closesocket(s);
            return;
        }
        size_t pos = 1;
        uint8_t idLen = req[pos++];
        if (pos + idLen + 1 > req.size()) { closesocket(s); return; }
        std::string peerId = TrimStr(std::string(reinterpret_cast<char*>(&req[pos]), idLen)); pos += idLen;
        uint8_t nameLen = req[pos++];
        if (pos + nameLen + 3 > req.size()) { closesocket(s); return; }
        std::string peerName = TrimStr(std::string(reinterpret_cast<char*>(&req[pos]), nameLen)); pos += nameLen;
        uint16_t peerPort = ReadU16BE(&req[pos]); pos += 2;
        uint8_t codeLen = req[pos++];
        if (pos + codeLen > req.size()) { closesocket(s); return; }
        std::string recvCode = TrimStr(std::string(reinterpret_cast<char*>(&req[pos]), codeLen)); pos += codeLen;

        std::string peerOwnCode;
        if (pos < req.size()) {
            uint8_t ownLen = req[pos++];
            if (pos + ownLen <= req.size()) {
                peerOwnCode = TrimStr(std::string(reinterpret_cast<char*>(&req[pos]), ownLen));
                pos += ownLen;
            }
        }
        // 0x00=首次配对, 0x01=普通重连, 0x02=离线解除配对同步探测
        uint8_t peerMode = (pos < req.size()) ? req[pos] : 0x01;

        auto buildAck = [&](uint8_t st) {
            std::vector<uint8_t> ack;
            ack.push_back(static_cast<uint8_t>(PacketCmd::AuthAck));
            ack.push_back(st);
            ack.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
            ack.insert(ack.end(), identity_.deviceId.begin(), identity_.deviceId.end());
            ack.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
            ack.insert(ack.end(), identity_.deviceName.begin(), identity_.deviceName.end());
            WriteU16BE(ack, listenPort_);
            ack.push_back(static_cast<uint8_t>(identity_.pairCode.size()));
            ack.insert(ack.end(), identity_.pairCode.begin(), identity_.pairCode.end());
            SendEncryptedFrame(*session, ack);
        };

        // 处理对方发来的离线解除配对同步探测
        if (peerMode == 0x02) {
            PeerInfo saved;
            bool alreadyPaired = AppConfig::Instance().FindSavedPeer(peerId, saved);
            if (alreadyPaired) {
                buildAck(0x00);
                std::vector<uint8_t> nextPkt;
                if (RecvEncryptedFrame(s, nextPkt) && !nextPkt.empty() &&
                    static_cast<PacketCmd>(nextPkt[0]) == PacketCmd::PeerUnpair) {
                    AppConfig::Instance().RemoveSavedPeer(peerId);
                    AppendLog(L"对方已解除配对：" + Utf8ToWide(peerName));
                    if (onPeersChanged) onPeersChanged();
                    if (onDiscoveryChanged) onDiscoveryChanged();
                }
            } else {
                // 本机早已解除该设备配对，静默返回 0x03 告知对方无需再推，不输出错误日志
                buildAck(0x03);
            }
            closesocket(s);
            return;
        }

        bool wasUnpaired = AppConfig::Instance().IsPeerUnpaired(peerId);
        PeerInfo saved;
        bool alreadyPaired = AppConfig::Instance().FindSavedPeer(peerId, saved);
        bool isPairedLocally = alreadyPaired && !wasUnpaired;
        uint8_t ackStatus = 0x00;
        if (peerMode == 0x01) {
            // 重连模式必须双方均保留有有效配对记录，否则拒绝连接并通知对端作废旧配对信息
            if (!isPairedLocally) {
                ackStatus = 0x02;
                if (wasUnpaired) AppConfig::Instance().ClearPeerUnpaired(peerId);
            }
        } else {
            // 首次配对模式（peerMode == 0x00）必须核验本机当前 6 位配对码
            if (recvCode != identity_.pairCode) {
                ackStatus = 0x01;
            } else if (wasUnpaired) {
                AppConfig::Instance().ClearPeerUnpaired(peerId);
            }
        }

        buildAck(ackStatus);

        if (ackStatus != 0x00) {
            closesocket(s);
            if (ackStatus == 0x01) {
                AppendLog(L"拒绝了来自 " + Utf8ToWide(remoteIp) + L" 的未授权连接（配对码错误）");
            } else if (ackStatus == 0x02) {
                AppendLog(L"拒绝了来自 " + Utf8ToWide(remoteIp) + L" 的重连请求（本机无有效配对记录）");
            }
            return;
        }
        PeerInfo saved;
        bool alreadyPaired = AppConfig::Instance().FindSavedPeer(peerId, saved);
        std::string storedCode = !peerOwnCode.empty() ? peerOwnCode : (alreadyPaired ? saved.pairCode : "");
        uint16_t effectivePort = (peerPort > 0) ? peerPort : MFilesConst::DEFAULT_PORT;
        session->info = { peerId, peerName, remoteIp, effectivePort, storedCode, true };
        AppConfig::Instance().UpsertSavedPeer(session->info);
        {
            MutexGuard dlk(discoveryMutex_);
            discovered_[session->info.deviceId] = {
                session->info.deviceId, session->info.name, remoteIp, effectivePort, GetTickCount64()
            };
        }
    }

    // 注册活跃会话（若同一 deviceId 已有旧连接则替换）
    {
        MutexGuard lk(sessionsMutex_);
        auto it = sessions_.find(session->info.deviceId);
        if (it != sessions_.end()) {
            it->second->alive = false;
            closesocket(it->second->sock);
            CloseSessionFile(*it->second, true);
        }
        sessions_[session->info.deviceId] = session;
    }
    DWORD zeroTimeout = 0;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&zeroTimeout), sizeof(zeroTimeout));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&zeroTimeout), sizeof(zeroTimeout));
    AppendLog(L"已连接设备：" + Utf8ToWide(session->info.name + " (" + remoteIp + ")"));
    if (onPeersChanged) onPeersChanged();
    if (onDiscoveryChanged) onDiscoveryChanged();
    if (onPeerConnected) onPeerConnected();

    bool peerGracefulDisconnect = false;
    bool peerUnpaired = false;

    // 主接收循环
    while (running_ && session->alive) {
        std::vector<uint8_t> pkt;
        if (!RecvEncryptedFrame(s, pkt)) break;
        session->lastRecvMs = GetTickCount64();
        if (pkt.empty()) continue;

        auto cmd = static_cast<PacketCmd>(pkt[0]);
        if (cmd == PacketCmd::Heartbeat) {
            continue;
        } else if (cmd == PacketCmd::PeerDisconnect) {
            peerGracefulDisconnect = true;
            break;
        } else if (cmd == PacketCmd::PeerUnpair) {
            peerUnpaired = true;
            AppConfig::Instance().RemoveSavedPeer(session->info.deviceId);
            break;
        } else if (cmd == PacketCmd::Clipboard) {
            if (pkt.size() >= 5) {
                uint32_t textLen = ReadU32BE(&pkt[1]);
                if (5 + textLen <= pkt.size()) {
                    std::string text(reinterpret_cast<char*>(&pkt[5]), textLen);
                    size_t charCount = CountUtf8Chars(text);
                    HistoryDatabase::Instance().RecordClipboard(
                        HistoryDatabase::DIRECTION_RECEIVE,
                        session->info.name,
                        session->info.ip,
                        text
                    );
                    AppendLog(L"已接收来自 " + Utf8ToWide(session->info.name) + L" 的剪贴板（" + std::to_wstring(charCount) + L" 字符）");
                    if (onClipboardReceived) onClipboardReceived(text);
                    if (onTrayNotify) {
                        onTrayNotify(L"收到剪贴板文本",
                            L"来自 " + Utf8ToWide(session->info.name) + L"（" + std::to_wstring(charCount) + L" 字符）");
                    }
                }
            }
        } else if (cmd == PacketCmd::TaskBegin) {
            if (pkt.size() >= 21) {
                uint64_t newTaskId = ReadU64BE(&pkt[1]);
                uint32_t fileCount = ReadU32BE(&pkt[9]);
                uint64_t totalBytes = ReadU64BE(&pkt[13]);
                {
                    MutexGuard rlk(g_recvFileMutex);
                    g_abortedRecvTaskIds.erase(session->info.deviceId);
                    CloseSessionFile(*session, true);
                    session->recvTaskId     = newTaskId;
                    session->recvFileCount  = fileCount;
                    session->recvTotalBytes = totalBytes;
                    session->recvDoneBytes  = 0;
                    session->recvFileIndex  = UINT32_MAX;
                    session->recvStartTick  = GetTickCount64();
                }

                AppendLog(L"正在接收 " + Utf8ToWide(session->info.ip) + L" 发送的 " +
                    std::to_wstring(fileCount) + L" 个文件 ...");

                MutexGuard plk(progressMutex_);
                progress_ = { true, false, session->info.name, "", 0, totalBytes, 0.0 };
                if (onProgressChanged) onProgressChanged();
            }
        } else if (cmd == PacketCmd::FileChunk) {
            if (pkt.size() >= 31) {
                uint64_t taskId    = ReadU64BE(&pkt[1]);
                uint32_t fileIndex = ReadU32BE(&pkt[9]);
                uint16_t nameLen   = ReadU16BE(&pkt[13]);
                if (15 + nameLen + 16 <= pkt.size()) {
                    std::string utf8Name(reinterpret_cast<char*>(&pkt[15]), nameLen);
                    size_t metaEnd = 15 + nameLen;
                    uint64_t offset = ReadU64BE(&pkt[metaEnd + 8]);
                    const uint8_t* chunkPtr = &pkt[metaEnd + 16];
                    size_t chunkLen = pkt.size() - (metaEnd + 16);

                    bool wroteChunk = false;
                    uint64_t curDone = 0;
                    uint64_t curTotal = 0;
                    uint64_t startTick = 0;
                    {
                        MutexGuard rlk(g_recvFileMutex);
                        auto ait = g_abortedRecvTaskIds.find(session->info.deviceId);
                        if ((ait != g_abortedRecvTaskIds.end() && ait->second == taskId) ||
                            session->recvTaskId == 0 || taskId != session->recvTaskId) {
                            continue;
                        }

                        if (fileIndex != session->recvFileIndex || session->hWriteFile == INVALID_HANDLE_VALUE) {
                            if (session->hWriteFile != INVALID_HANDLE_VALUE) {
                                CloseSessionFile(*session, false);
                                std::wstring prevSavedPath = session->currentWritePath;
                                session->currentWritePath.clear();
                                if (!prevSavedPath.empty()) {
                                    AppendLog(L"文件接收完成：" + prevSavedPath);
                                    WIN32_FILE_ATTRIBUTE_DATA fad{};
                                    uint64_t savedBytes = 0;
                                    if (GetFileAttributesExW(prevSavedPath.c_str(), GetFileExInfoStandard, &fad)) {
                                        savedBytes = (static_cast<uint64_t>(fad.nFileSizeHigh) << 32) | fad.nFileSizeLow;
                                    }
                                    HistoryDatabase::Instance().RecordFile(
                                        HistoryDatabase::DIRECTION_RECEIVE,
                                        session->info.name,
                                        session->info.ip,
                                        prevSavedPath,
                                        savedBytes
                                    );
                                }
                            }
                            session->recvFileIndex = fileIndex;
                            std::wstring wName = Utf8ToWide(utf8Name);
                            std::wstring finalPath = BuildUniqueSavePath(wName);
                            session->currentWritePath = finalPath + L".mfiles_part_tmp";
                            session->hWriteFile = CreateFileW(
                                session->currentWritePath.c_str(),
                                GENERIC_WRITE, FILE_SHARE_READ, nullptr,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
                        }
                        if (session->hWriteFile != INVALID_HANDLE_VALUE && chunkLen > 0) {
                            LARGE_INTEGER li{};
                            li.QuadPart = static_cast<LONGLONG>(offset);
                            SetFilePointerEx(session->hWriteFile, li, nullptr, FILE_BEGIN);
                            DWORD written = 0;
                            WriteFile(session->hWriteFile, chunkPtr, static_cast<DWORD>(chunkLen), &written, nullptr);
                        }
                        session->recvDoneBytes += chunkLen;
                        curDone = session->recvDoneBytes;
                        curTotal = session->recvTotalBytes;
                        startTick = session->recvStartTick;
                        wroteChunk = true;
                    }

                    if (wroteChunk) {
                        double elapsed = (GetTickCount64() - startTick) / 1000.0;
                        double speed = (elapsed > 0.05) ? (curDone / (1024.0 * 1024.0) / elapsed) : 0.0;

                        MutexGuard plk(progressMutex_);
                        progress_.active = true;
                        progress_.isSending = false;
                        progress_.peerName = session->info.name;
                        progress_.currentFile = utf8Name;
                        progress_.transferredBytes = curDone;
                        progress_.totalBytes = curTotal;
                        progress_.speedMBps = speed;
                        if (onProgressChanged) onProgressChanged();
                    }
                }
            }
        } else if (cmd == PacketCmd::TaskEnd) {
            uint64_t pktTaskId = (pkt.size() >= 9) ? ReadU64BE(&pkt[1]) : 0;
            std::wstring savedPath;
            uint32_t fileCount = 0;
            bool committed = false;
            {
                MutexGuard rlk(g_recvFileMutex);
                auto ait = g_abortedRecvTaskIds.find(session->info.deviceId);
                if ((ait != g_abortedRecvTaskIds.end() && ait->second == pktTaskId) ||
                    session->recvTaskId == 0) {
                    continue;
                }
                fileCount = session->recvFileCount;
                CloseSessionFile(*session, false);
                savedPath = session->currentWritePath;
                session->currentWritePath.clear();
                session->recvTaskId = 0;
                committed = true;
            }
            if (committed) {
                WIN32_FILE_ATTRIBUTE_DATA fad{};
                uint64_t savedBytes = 0;
                if (GetFileAttributesExW(savedPath.c_str(), GetFileExInfoStandard, &fad)) {
                    savedBytes = (static_cast<uint64_t>(fad.nFileSizeHigh) << 32) | fad.nFileSizeLow;
                }
                HistoryDatabase::Instance().RecordFile(
                    HistoryDatabase::DIRECTION_RECEIVE,
                    session->info.name,
                    session->info.ip,
                    savedPath,
                    savedBytes
                );

                uint64_t finalTotal = 0;
                {
                    MutexGuard plk(progressMutex_);
                    finalTotal = (std::max)(progress_.totalBytes, progress_.transferredBytes);
                    progress_.active = true;
                    progress_.isSending = false;
                    progress_.transferredBytes = finalTotal;
                    progress_.totalBytes = finalTotal;
                }
                AppendLog(L"文件接收完成：" + savedPath);
                if (onProgressChanged) onProgressChanged();
                if (onTrayNotify) {
                    size_t slash = savedPath.find_last_of(L"\\/");
                    std::wstring fileName = (slash != std::wstring::npos) ? savedPath.substr(slash + 1) : savedPath;
                    std::wstring detail = (fileCount > 1)
                        ? (L"已接收 " + std::to_wstring(fileCount) + L" 个文件，最后文件：" + fileName)
                        : (L"已保存文件：" + fileName);
                    onTrayNotify(L"文件接收完成（来自 " + Utf8ToWide(session->info.name) + L"）", detail);
                }
                Sleep(120);
                {
                    MutexGuard plk(progressMutex_);
                    if (!progress_.isSending && progress_.transferredBytes == finalTotal) {
                        progress_.active = false;
                    }
                }
                if (onProgressChanged) onProgressChanged();
            }
        } else if (cmd == PacketCmd::TaskAbort) {
            uint64_t pktTaskId = (pkt.size() >= 9) ? ReadU64BE(&pkt[1]) : 0;
            uint64_t curSendTask = activeTaskId_.load();
            if (curSendTask != 0 && (pktTaskId == curSendTask || pktTaskId == 0)) {
                bool allAborted = true;
                {
                    MutexGuard salk(g_sendAbortMutex);
                    g_abortedSendTargets.insert(session->info.deviceId);
                    for (const auto& tid : g_activeSendTargets) {
                        if (!g_abortedSendTargets.count(tid)) {
                            allAborted = false;
                            break;
                        }
                    }
                }
                if (allAborted) {
                    g_peerAbortedSend = true;
                    abortRequested_ = true;
                } else {
                    AppendLog(Utf8ToWide(session->info.name) + L" 中止了接收");
                }
            } else {
                bool shouldLog = false;
                {
                    MutexGuard rlk(g_recvFileMutex);
                    auto ait = g_abortedRecvTaskIds.find(session->info.deviceId);
                    if (ait == g_abortedRecvTaskIds.end() || ait->second != pktTaskId) {
                        if (pktTaskId != 0) {
                            g_abortedRecvTaskIds[session->info.deviceId] = pktTaskId;
                        }
                        CloseSessionFile(*session, true);
                        session->recvTaskId = 0;
                        shouldLog = true;
                    }
                }
                if (shouldLog) {
                    {
                        MutexGuard plk(progressMutex_);
                        progress_.active = false;
                    }
                    AppendLog(L"对方中止了文件传输");
                    if (onProgressChanged) onProgressChanged();
                }
            }
        }
    }

    bool hadIncompleteRecv = false;
    {
        MutexGuard rlk(g_recvFileMutex);
        hadIncompleteRecv = (session->recvTaskId != 0 || session->hWriteFile != INVALID_HANDLE_VALUE || !session->currentWritePath.empty());
        CloseSessionFile(*session, true);
        session->recvTaskId = 0;
        g_abortedRecvTaskIds.erase(session->info.deviceId);
    }
    if (hadIncompleteRecv) {
        {
            MutexGuard plk(progressMutex_);
            if (!progress_.isSending) {
                progress_.active = false;
            }
        }
        if (onProgressChanged) onProgressChanged();
    }

    bool wasActive = false;
    {
        MutexGuard lk(sessionsMutex_);
        auto it = sessions_.find(session->info.deviceId);
        if (it != sessions_.end() && it->second == session) {
            sessions_.erase(it);
            wasActive = true;
        }
    }
    {
        MutexGuard dlk(discoveryMutex_);
        if (peerGracefulDisconnect && !peerUnpaired) {
            discovered_[session->info.deviceId] = {
                session->info.deviceId, session->info.name, session->info.ip, session->info.port, GetTickCount64()
            };
        } else {
            discovered_.erase(session->info.deviceId);
        }
    }
    closesocket(s);
    if (wasActive) {
        if (peerUnpaired) {
            AppendLog(L"对方已解除配对：" + Utf8ToWide(session->info.name));
        } else {
            AppendLog((peerGracefulDisconnect ? L"对方已主动断开连接：" : L"设备连接已断开：") + Utf8ToWide(session->info.name));
        }
    }
    if (onPeersChanged) onPeersChanged();
    if (onDiscoveryChanged) onDiscoveryChanged();
}

void NetworkEngine::CloseSessionFile(PeerSession& session, bool deletePartial) {
    if (session.hWriteFile != INVALID_HANDLE_VALUE) {
        CloseHandle(session.hWriteFile);
        session.hWriteFile = INVALID_HANDLE_VALUE;
    }
    if (!session.currentWritePath.empty()) {
        if (deletePartial) {
            DeleteFileW(session.currentWritePath.c_str());
            session.currentWritePath.clear();
        } else {
            const std::wstring suffix = L".mfiles_part_tmp";
            if (session.currentWritePath.size() > suffix.size() &&
                session.currentWritePath.compare(session.currentWritePath.size() - suffix.size(), suffix.size(), suffix) == 0) {
                std::wstring finalPath = session.currentWritePath.substr(0, session.currentWritePath.size() - suffix.size());
                if (GetFileAttributesW(finalPath.c_str()) != INVALID_FILE_ATTRIBUTES) {
                    size_t slash = finalPath.find_last_of(L"\\/");
                    std::wstring base = (slash != std::wstring::npos) ? finalPath.substr(slash + 1) : finalPath;
                    finalPath = BuildUniqueSavePath(base);
                }
                MoveFileExW(session.currentWritePath.c_str(), finalPath.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
                session.currentWritePath = finalPath;
            }
        }
    }
    session.recvFileIndex = UINT32_MAX;
}

std::wstring NetworkEngine::BuildUniqueSavePath(const std::wstring& rawUtf16Name) {
    // 严格剔除目录穿越字符，仅保留纯文件名
    size_t slash = rawUtf16Name.find_last_of(L"\\/");
    std::wstring baseName = (slash != std::wstring::npos) ? rawUtf16Name.substr(slash + 1) : rawUtf16Name;
    if (baseName.empty() || baseName == L"." || baseName == L"..") {
        baseName = L"received_file.bin";
    }
    std::wstring saveDir = AppConfig::Instance().GetSaveDir();
    CreateDirectoryW(saveDir.c_str(), nullptr);

    std::wstring candidate = saveDir + L"\\" + baseName;
    if (GetFileAttributesW(candidate.c_str()) == INVALID_FILE_ATTRIBUTES) {
        return candidate;
    }
    size_t dot = baseName.find_last_of(L'.');
    std::wstring stem = (dot != std::wstring::npos) ? baseName.substr(0, dot) : baseName;
    std::wstring ext  = (dot != std::wstring::npos) ? baseName.substr(dot) : L"";
    for (int idx = 1; idx < 10000; ++idx) {
        candidate = saveDir + L"\\" + stem + L" (" + std::to_wstring(idx) + L")" + ext;
        if (GetFileAttributesW(candidate.c_str()) == INVALID_FILE_ATTRIBUTES) {
            return candidate;
        }
    }
    return candidate;
}

void NetworkEngine::HeartbeatLoop() {
    while (running_) {
        Sleep(2000);
        uint64_t now = GetTickCount64();
        std::vector<std::shared_ptr<PeerSession>> snapshot;
        {
            MutexGuard lk(sessionsMutex_);
            for (auto& kv : sessions_) snapshot.push_back(kv.second);
        }
        for (auto& sess : snapshot) {
            if (now - sess->lastRecvMs > static_cast<uint64_t>(MFilesConst::RECV_TIMEOUT_SEC) * 1000ULL) {
                {
                    MutexGuard lk(sessionsMutex_);
                    auto it = sessions_.find(sess->info.deviceId);
                    if (it != sessions_.end() && it->second == sess) {
                        sessions_.erase(it);
                    }
                }
                sess->alive = false;
                closesocket(sess->sock);
                CloseSessionFile(*sess, true);
                AppendLog(L"设备心跳超时已断开：" + Utf8ToWide(sess->info.name));
                if (onPeersChanged) onPeersChanged();
                if (onDiscoveryChanged) onDiscoveryChanged();
                continue;
            }
            if (now - sess->lastSendMs >= static_cast<uint64_t>(MFilesConst::HEARTBEAT_SEC) * 1000ULL) {
                std::vector<uint8_t> hb = { static_cast<uint8_t>(PacketCmd::Heartbeat) };
                SendEncryptedFrame(*sess, hb);
            }
        }

        // 仅当发现列表中有条目过期被移除时才通知 UI 刷新
        bool expiredAny = false;
        {
            MutexGuard dlk(discoveryMutex_);
            for (auto it = discovered_.begin(); it != discovered_.end(); ) {
                if (now - it->second.lastSeenTick >= 15000) {
                    it = discovered_.erase(it);
                    expiredAny = true;
                } else {
                    ++it;
                }
            }
        }
        if (expiredAny) {
            if (onDiscoveryChanged) onDiscoveryChanged();
            if (onPeersChanged) onPeersChanged();
        }
    }
}

std::vector<uint32_t> NetworkEngine::GetAllBroadcastAddrs() const {
    std::set<uint32_t> addrs;
    addrs.insert(INADDR_BROADCAST);
    ULONG outBufLen = 15000;
    std::vector<uint8_t> buffer(outBufLen);
    auto* pAddresses = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data());
    if (GetAdaptersAddresses(AF_INET, GAA_FLAG_INCLUDE_PREFIX, nullptr, pAddresses, &outBufLen) == NO_ERROR) {
        for (auto* curr = pAddresses; curr; curr = curr->Next) {
            if (curr->OperStatus != IfOperStatusUp || curr->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
            for (auto* ua = curr->FirstUnicastAddress; ua; ua = ua->Next) {
                auto* sa = reinterpret_cast<sockaddr_in*>(ua->Address.lpSockaddr);
                uint32_t ipHost = ntohl(sa->sin_addr.s_addr);
                uint8_t prefix = ua->OnLinkPrefixLength;
                if (prefix > 0 && prefix < 32) {
                    uint32_t mask = 0xFFFFFFFFu << (32 - prefix);
                    uint32_t bcastHost = ipHost | (~mask);
                    addrs.insert(htonl(bcastHost));
                }
            }
        }
    }
    return std::vector<uint32_t>(addrs.begin(), addrs.end());
}

void NetworkEngine::DiscoverySendLoop() {
    while (running_) {
        if (udpSock_ != INVALID_SOCKET) {
            std::vector<uint8_t> pkt = { 'M', 'F', 'D', 'P' };
            WriteU16BE(pkt, listenPort_);
            pkt.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
            pkt.insert(pkt.end(), identity_.deviceId.begin(), identity_.deviceId.end());
            pkt.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
            pkt.insert(pkt.end(), identity_.deviceName.begin(), identity_.deviceName.end());
            pkt.push_back(0x00); // 主动广播探测标记
            AppendPairedIdsExtension(pkt);

            std::set<uint32_t> targets;
            for (uint32_t bcastNet : GetAllBroadcastAddrs()) {
                targets.insert(bcastNet);
            }
            // 同时向已配对设备的历史 IP 发送单播探测
            for (const auto& p : AppConfig::Instance().GetSavedPeers()) {
                in_addr ia{};
                if (inet_pton(AF_INET, p.ip.c_str(), &ia) == 1) {
                    targets.insert(ia.s_addr);
                }
            }

            for (uint32_t ipNet : targets) {
                sockaddr_in dst{};
                dst.sin_family = AF_INET;
                dst.sin_port = htons(MFilesConst::DISCOVERY_UDP_PORT);
                dst.sin_addr.s_addr = ipNet;
                sendto(udpSock_, reinterpret_cast<const char*>(pkt.data()), static_cast<int>(pkt.size()), 0,
                    reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
            }
        }
        bool hasActiveSession = false;
        {
            MutexGuard lk(sessionsMutex_);
            hasActiveSession = !sessions_.empty();
        }
        Sleep(hasActiveSession ? 10000 : 4000);
    }
}

void NetworkEngine::DiscoveryRecvLoop() {
    uint8_t buf[1024];
    while (running_ && udpSock_ != INVALID_SOCKET) {
        sockaddr_in from{};
        int fromLen = sizeof(from);
        int n = recvfrom(udpSock_, reinterpret_cast<char*>(buf), sizeof(buf), 0,
            reinterpret_cast<sockaddr*>(&from), &fromLen);
        if (n < 7) continue;

        char ipStr[INET_ADDRSTRLEN] = { 0 };
        inet_ntop(AF_INET, &from.sin_addr, ipStr, sizeof(ipStr));
        uint16_t senderUdpPort = ntohs(from.sin_port);

        // 处理跨路由反向连接请求 MFCR
        if (buf[0] == 'M' && buf[1] == 'F' && buf[2] == 'C' && buf[3] == 'R') {
            uint16_t senderTcpPort = ReadU16BE(buf + 4);
            uint8_t idLen = buf[6];
            if (7 + idLen <= static_cast<size_t>(n)) {
                std::string reqDevId = TrimStr(std::string(reinterpret_cast<char*>(buf + 7), idLen));
                if (!reqDevId.empty() && reqDevId != identity_.deviceId && !AppConfig::Instance().IsPeerUnpaired(reqDevId)) {
                    PeerInfo saved;
                    if (AppConfig::Instance().FindSavedPeer(reqDevId, saved)) {
                        bool alreadyConn = false;
                        {
                            MutexGuard slk(sessionsMutex_);
                            auto sit = sessions_.find(reqDevId);
                            alreadyConn = (sit != sessions_.end() && sit->second && sit->second->alive);
                        }
                        if (!alreadyConn) {
                            uint16_t targetPort = (senderTcpPort > 0) ? senderTcpPort : ((saved.port > 0) ? saved.port : MFilesConst::DEFAULT_PORT);
                            ConnectToPeer(std::string(ipStr), targetPort, saved.pairCode, saved.deviceId);
                        }
                    }
                }
            }
            continue;
        }

        if (n < 8) continue;
        if (buf[0] != 'M' || buf[1] != 'F' || buf[2] != 'D' || buf[3] != 'P') continue;

        uint16_t port = ReadU16BE(buf + 4);
        size_t pos = 6;
        uint8_t idLen = buf[pos++];
        if (pos + idLen + 1 > static_cast<size_t>(n)) continue;
        std::string devId = TrimStr(std::string(reinterpret_cast<char*>(buf + pos), idLen)); pos += idLen;
        uint8_t nameLen = buf[pos++];
        if (pos + nameLen > static_cast<size_t>(n)) continue;
        std::string devName = TrimStr(std::string(reinterpret_cast<char*>(buf + pos), nameLen)); pos += nameLen;
        uint8_t isReply = (pos < static_cast<size_t>(n)) ? buf[pos] : 0x00;
        if (pos < static_cast<size_t>(n)) ++pos;

        bool remoteHasPairedList = false;
        std::set<std::string> remotePairedIds;
        if (pos + 2 <= static_cast<size_t>(n) && buf[pos] == 0x01) {
            ++pos;
            uint8_t count = buf[pos++];
            bool parsedAll = true;
            for (uint8_t i = 0; i < count; ++i) {
                if (pos >= static_cast<size_t>(n)) { parsedAll = false; break; }
                uint8_t itemLen = buf[pos++];
                if (pos + itemLen > static_cast<size_t>(n)) { parsedAll = false; break; }
                std::string pid = TrimStr(std::string(reinterpret_cast<char*>(&buf[pos]), itemLen));
                if (!pid.empty()) remotePairedIds.insert(pid);
                pos += itemLen;
            }
            if (parsedAll) {
                remoteHasPairedList = true;
            }
        }

        if (devId == identity_.deviceId) continue;

        {
            MutexGuard ulk(g_udpEndpointMutex);
            g_udpEndpoints[devId] = { std::string(ipStr), senderUdpPort, port, GetTickCount64() };
        }

        bool changed = false;
        {
            MutexGuard lk(discoveryMutex_);
            auto it = discovered_.find(devId);
            if (it == discovered_.end() ||
                it->second.ip != ipStr ||
                it->second.port != port ||
                it->second.name != devName) {
                changed = true;
            }
            discovered_[devId] = { devId, devName, ipStr, port, GetTickCount64() };
        }

        // 原路发回 from（保留 NAT 映射源端口），确保下层路由器设备也能收到在线应答
        if (isReply == 0x00 && udpSock_ != INVALID_SOCKET) {
            std::vector<uint8_t> reply = { 'M', 'F', 'D', 'P' };
            WriteU16BE(reply, listenPort_);
            reply.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
            reply.insert(reply.end(), identity_.deviceId.begin(), identity_.deviceId.end());
            reply.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
            reply.insert(reply.end(), identity_.deviceName.begin(), identity_.deviceName.end());
            reply.push_back(0x01);
            AppendPairedIdsExtension(reply);

            sockaddr_in dst = from;
            sendto(udpSock_, reinterpret_cast<const char*>(reply.data()), static_cast<int>(reply.size()), 0,
                reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
        }

        PeerInfo savedCheck;
        if (remoteHasPairedList &&
            AppConfig::Instance().FindSavedPeer(devId, savedCheck) &&
            remotePairedIds.count(identity_.deviceId) == 0) {
            std::shared_ptr<PeerSession> activeSess;
            {
                MutexGuard slk(sessionsMutex_);
                auto sit = sessions_.find(devId);
                if (sit != sessions_.end()) {
                    activeSess = sit->second;
                    sessions_.erase(sit);
                }
            }
            if (activeSess) {
                activeSess->alive = false;
                closesocket(activeSess->sock);
                CloseSessionFile(*activeSess, true);
            }
            AppConfig::Instance().RemoveSavedPeer(devId);
            AppendLog(L"检测到设备 " + Utf8ToWide(devName) + L" 已重置或解除配对，已自动清除本机配对记录");
            if (onPeersChanged) onPeersChanged();
            if (onDiscoveryChanged) onDiscoveryChanged();
            continue;
        }

        if (changed) {
            if (onDiscoveryChanged) onDiscoveryChanged();
            if (onPeersChanged) onPeersChanged();
        }

        // 若该设备在本地“已解除配对”名单中且刚重新上线，主动推送一次 0x0A 同步解除配对
        if (AppConfig::Instance().IsPeerUnpaired(devId)) {
            static std::mutex s_pushMtx;
            static std::map<std::string, uint64_t> s_lastPushTick;
            uint64_t nowTick = GetTickCount64();
            bool shouldPush = false;
            {
                MutexGuard plk(s_pushMtx);
                auto pit = s_lastPushTick.find(devId);
                if (pit == s_lastPushTick.end() || nowTick - pit->second > 10000) {
                    s_lastPushTick[devId] = nowTick;
                    shouldPush = true;
                }
            }
            if (shouldPush) {
                std::string targetIp(ipStr);
                uint16_t targetPort = (port > 0) ? port : MFilesConst::DEFAULT_PORT;
                std::thread([this, devId, targetIp, targetPort]() {
                    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
                    if (s == INVALID_SOCKET) return;
                    DWORD timeoutMs = 1500;
                    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));
                    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));
                    sockaddr_in addr{};
                    addr.sin_family = AF_INET;
                    addr.sin_port = htons(targetPort);
                    if (inet_pton(AF_INET, targetIp.c_str(), &addr.sin_addr) == 1 &&
                        connect(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) {
                        PeerSession tmp;
                        tmp.sock = s;
                        std::vector<uint8_t> req;
                        req.push_back(static_cast<uint8_t>(PacketCmd::AuthReq));
                        req.push_back(static_cast<uint8_t>(identity_.deviceId.size()));
                        req.insert(req.end(), identity_.deviceId.begin(), identity_.deviceId.end());
                        req.push_back(static_cast<uint8_t>(identity_.deviceName.size()));
                        req.insert(req.end(), identity_.deviceName.begin(), identity_.deviceName.end());
                        WriteU16BE(req, listenPort_);
                        req.push_back(0); // 空配对码（若对方仍保留本机配对则直接放行）
                        req.push_back(static_cast<uint8_t>(identity_.pairCode.size()));
                        req.insert(req.end(), identity_.pairCode.begin(), identity_.pairCode.end());
                        req.push_back(0x02); // 0x02 = 离线解除配对同步探测
                        std::vector<uint8_t> ack;
                        if (SendEncryptedFrame(tmp, req) && RecvEncryptedFrame(s, ack) &&
                            ack.size() >= 2 && ack[0] == static_cast<uint8_t>(PacketCmd::AuthAck)) {
                            uint8_t ackSt = ack[1];
                            if (ackSt == 0x00) {
                                std::vector<uint8_t> unpairPkt = { static_cast<uint8_t>(PacketCmd::PeerUnpair) };
                                if (SendEncryptedFrame(tmp, unpairPkt)) {
                                    Sleep(30);
                                    AppConfig::Instance().ClearPeerUnpaired(devId);
                                }
                            } else if (ackSt == 0x03) {
                                AppConfig::Instance().ClearPeerUnpaired(devId);
                            }
                        }
                    }
                    closesocket(s);
                }).detach();
            }
        }
    }
}

std::vector<PeerInfo> NetworkEngine::GetConnectedPeers() const {
    std::vector<PeerInfo> out;
    MutexGuard lk(sessionsMutex_);
    for (const auto& kv : sessions_) {
        if (kv.second->alive) out.push_back(kv.second->info);
    }
    return out;
}

std::vector<PeerDisplayItem> NetworkEngine::GetAllPeersMerged() const {
    uint64_t now = GetTickCount64();
    std::vector<PeerDisplayItem> out;
    std::set<std::string> seenIds;

    auto savedList = AppConfig::Instance().GetSavedPeers();
    MutexGuard slk(sessionsMutex_);
    MutexGuard dlk(discoveryMutex_);

    // 按保存顺序（最近连接排在首位）遍历已配对设备，仅按 deviceId 去重，保留所有已配对设备
    for (auto p : savedList) {
        p.deviceId = TrimStr(p.deviceId);
        if (p.deviceId.empty() || seenIds.count(p.deviceId)) continue;
        seenIds.insert(p.deviceId);

        PeerDisplayItem item;
        item.info = p;
        auto sit = sessions_.find(p.deviceId);
        if (sit != sessions_.end() && sit->second->alive) {
            item.info.connected = true;
            item.info.ip = sit->second->info.ip;
            item.info.port = sit->second->info.port;
            item.info.name = sit->second->info.name;
        } else {
            item.info.connected = false;
            auto dit = discovered_.find(p.deviceId);
            if (dit != discovered_.end() && (now - dit->second.lastSeenTick < 15000)) {
                item.onlineInLan = true;
                item.info.ip = dit->second.ip;
                item.info.port = dit->second.port;
                item.info.name = dit->second.name;
            }
        }
        out.push_back(std::move(item));
    }

    // 补充任何未在 savedList 中的活跃会话
    for (const auto& kv : sessions_) {
        if (!kv.second->alive) continue;
        std::string cid = TrimStr(kv.first);
        if (seenIds.count(cid)) continue;
        seenIds.insert(cid);
        PeerDisplayItem item;
        item.info = kv.second->info;
        item.info.connected = true;
        out.insert(out.begin(), std::move(item));
    }
    return out;
}

std::vector<DiscoveredDevice> NetworkEngine::GetDiscoveredDevices() const {
    std::vector<DiscoveredDevice> out;
    uint64_t now = GetTickCount64();
    std::set<std::string> pairedOrConnectedIds;
    for (const auto& p : AppConfig::Instance().GetSavedPeers()) {
        pairedOrConnectedIds.insert(TrimStr(p.deviceId));
    }
    {
        MutexGuard slk(sessionsMutex_);
        for (const auto& kv : sessions_) {
            if (kv.second->alive) pairedOrConnectedIds.insert(TrimStr(kv.first));
        }
    }

    MutexGuard dlk(discoveryMutex_);
    for (const auto& kv : discovered_) {
        if (now - kv.second.lastSeenTick < 15000) {
            // 已配对或已连接设备只显示在下方“已配对 / 在线设备”列表中，不再重复显示于此
            if (pairedOrConnectedIds.count(TrimStr(kv.first))) continue;
            out.push_back(kv.second);
        }
    }
    return out;
}

std::vector<std::string> NetworkEngine::GetLocalIPv4s() const {
    std::vector<std::string> ips;
    for (const auto& item : CollectRankedWinIPv4s()) {
        ips.push_back(item.ip);
    }
    return ips;
}

std::string NetworkEngine::GetPrimaryQrIPv4() const {
    auto ranked = CollectRankedWinIPv4s();
    for (const auto& item : ranked) {
        if (!item.isHotspot) {
            return item.ip;
        }
    }
    return ranked.empty() ? "127.0.0.1" : ranked.front().ip;
}

void NetworkEngine::SendClipboardToTargets(const std::string& text, const std::vector<std::string>& targetDeviceIds) {
    if (text.empty()) return;
    std::thread([this, text, targetDeviceIds]() {
        std::vector<uint8_t> pkt;
        pkt.reserve(5 + text.size());
        pkt.push_back(static_cast<uint8_t>(PacketCmd::Clipboard));
        WriteU32BE(pkt, static_cast<uint32_t>(text.size()));
        pkt.insert(pkt.end(), text.begin(), text.end());

        MutexGuard lk(sessionsMutex_);
        for (const auto& id : targetDeviceIds) {
            auto it = sessions_.find(id);
            if (it != sessions_.end() && it->second->alive) {
                if (SendEncryptedFrame(*it->second, pkt)) {
                    HistoryDatabase::Instance().RecordClipboard(
                        HistoryDatabase::DIRECTION_SEND,
                        it->second->info.name,
                        it->second->info.ip,
                        text
                    );
                    AppendLog(L"已发送剪贴板至 " + Utf8ToWide(it->second->info.name));
                }
            }
        }
    }).detach();
}

void NetworkEngine::SendFilesToTargets(const std::vector<std::wstring>& filePaths, const std::vector<std::string>& targetDeviceIds) {
    if (filePaths.empty() || targetDeviceIds.empty()) return;
    abortRequested_ = false;
    std::thread([this, filePaths, targetDeviceIds]() {
        std::vector<std::shared_ptr<PeerSession>> targets;
        {
            MutexGuard lk(sessionsMutex_);
            for (const auto& id : targetDeviceIds) {
                auto it = sessions_.find(id);
                if (it != sessions_.end() && it->second->alive) {
                    targets.push_back(it->second);
                }
            }
        }
        if (targets.empty()) return;

        uint64_t totalBytes = 0;
        for (const auto& path : filePaths) {
            WIN32_FILE_ATTRIBUTE_DATA fad{};
            if (GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &fad)) {
                LARGE_INTEGER li{};
                li.HighPart = fad.nFileSizeHigh;
                li.LowPart  = fad.nFileSizeLow;
                totalBytes += static_cast<uint64_t>(li.QuadPart);
            }
        }

        uint64_t taskId = GetTickCount64();
        activeTaskId_ = taskId;
        g_peerAbortedSend = false;
        {
            MutexGuard salk(g_sendAbortMutex);
            g_activeSendTargets.clear();
            g_abortedSendTargets.clear();
            for (const auto& t : targets) g_activeSendTargets.insert(t->info.deviceId);
        }
        std::string targetLabel = (targets.size() == 1) ? targets[0]->info.ip : (std::to_string(targets.size()) + " 台设备");
        AppendLog(L"开始向 " + Utf8ToWide(targetLabel) + L" 发送 " + std::to_wstring(filePaths.size()) + L" 个文件");

        {
            MutexGuard plk(progressMutex_);
            progress_ = { true, true, targetLabel, "", 0, totalBytes, 0.0 };
        }
        if (onProgressChanged) onProgressChanged();

        std::vector<uint8_t> beginPkt;
        beginPkt.push_back(static_cast<uint8_t>(PacketCmd::TaskBegin));
        WriteU64BE(beginPkt, taskId);
        WriteU32BE(beginPkt, static_cast<uint32_t>(filePaths.size()));
        WriteU64BE(beginPkt, totalBytes);
        bool anyBeginSent = false;
        for (auto& t : targets) {
            if (SendEncryptedFrame(*t, beginPkt)) anyBeginSent = true;
        }

        uint64_t sentBytes = 0;
        uint64_t startTick = GetTickCount64();
        std::vector<uint8_t> readBuf(MFilesConst::FILE_CHUNK_SIZE);
        bool sendFailed = !anyBeginSent;

        for (uint32_t idx = 0; idx < static_cast<uint32_t>(filePaths.size()); ++idx) {
            if (abortRequested_ || sendFailed) break;
            const auto& fullPath = filePaths[idx];
            size_t slash = fullPath.find_last_of(L"\\/");
            std::wstring wBaseName = (slash != std::wstring::npos) ? fullPath.substr(slash + 1) : fullPath;
            std::string utf8Name = WideToUtf8(wBaseName);

            HANDLE hFile = CreateFileW(fullPath.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
            if (hFile == INVALID_HANDLE_VALUE) {
                AppendLog(L"无法读取文件（已跳过）：" + wBaseName);
                continue;
            }

            LARGE_INTEGER fSize{};
            GetFileSizeEx(hFile, &fSize);
            uint64_t fileSize = static_cast<uint64_t>(fSize.QuadPart);
            uint64_t offset = 0;
            bool fileOk = true;
            std::vector<std::shared_ptr<PeerSession>> lastChunkTargets;

            do {
                if (abortRequested_) break;
                DWORD bytesRead = 0;
                if (!ReadFile(hFile, readBuf.data(), static_cast<DWORD>(readBuf.size()), &bytesRead, nullptr)) {
                    fileOk = false;
                    AppendLog(L"读取文件失败（已跳过）：" + wBaseName);
                    break;
                }
                std::vector<uint8_t> chunkPkt;
                chunkPkt.reserve(32 + utf8Name.size() + bytesRead);
                chunkPkt.push_back(static_cast<uint8_t>(PacketCmd::FileChunk));
                WriteU64BE(chunkPkt, taskId);
                WriteU32BE(chunkPkt, idx);
                WriteU16BE(chunkPkt, static_cast<uint16_t>(utf8Name.size()));
                chunkPkt.insert(chunkPkt.end(), utf8Name.begin(), utf8Name.end());
                WriteU64BE(chunkPkt, fileSize);
                WriteU64BE(chunkPkt, offset);
                if (bytesRead > 0) {
                    chunkPkt.insert(chunkPkt.end(), readBuf.begin(), readBuf.begin() + bytesRead);
                }

                bool anySent = false;
                lastChunkTargets.clear();
                for (auto& t : targets) {
                    bool skipTarget = false;
                    {
                        MutexGuard salk(g_sendAbortMutex);
                        skipTarget = (g_abortedSendTargets.count(t->info.deviceId) > 0);
                    }
                    if (!skipTarget && SendEncryptedFrame(*t, chunkPkt)) {
                        anySent = true;
                        lastChunkTargets.push_back(t);
                    }
                }
                if (!anySent) {
                    fileOk = false;
                    sendFailed = true;
                    break;
                }
                offset += bytesRead;
                sentBytes += bytesRead;

                double elapsed = (GetTickCount64() - startTick) / 1000.0;
                double speed = (elapsed > 0.05) ? (sentBytes / (1024.0 * 1024.0) / elapsed) : 0.0;
                if (!abortRequested_) {
                    MutexGuard plk(progressMutex_);
                    progress_.currentFile = utf8Name;
                    progress_.transferredBytes = sentBytes;
                    progress_.speedMBps = speed;
                }
                if (onProgressChanged && !abortRequested_) onProgressChanged();

                if (bytesRead == 0) break;
            } while (offset < fileSize);

            CloseHandle(hFile);
            if (fileOk && !abortRequested_ && !sendFailed) {
                AppendLog(L"已发送文件：" + wBaseName);
                for (auto& t : lastChunkTargets) {
                    bool skipTarget = false;
                    {
                        MutexGuard salk(g_sendAbortMutex);
                        skipTarget = (g_abortedSendTargets.count(t->info.deviceId) > 0);
                    }
                    if (!skipTarget) {
                        HistoryDatabase::Instance().RecordFile(
                            HistoryDatabase::DIRECTION_SEND,
                            t->info.name,
                            t->info.ip,
                            fullPath,
                            fileSize
                        );
                    }
                }
            }
        }

        if (!sendFailed) {
            std::vector<uint8_t> endPkt;
            endPkt.push_back(static_cast<uint8_t>(abortRequested_ ? PacketCmd::TaskAbort : PacketCmd::TaskEnd));
            WriteU64BE(endPkt, taskId);
            for (auto& t : targets) {
                bool skipTarget = false;
                {
                    MutexGuard salk(g_sendAbortMutex);
                    skipTarget = (g_abortedSendTargets.count(t->info.deviceId) > 0);
                }
                if (!skipTarget) SendEncryptedFrame(*t, endPkt);
            }
        }

        activeTaskId_ = 0;
        {
            MutexGuard salk(g_sendAbortMutex);
            g_activeSendTargets.clear();
            g_abortedSendTargets.clear();
        }

        if (!abortRequested_ && !sendFailed) {
            {
                MutexGuard plk(progressMutex_);
                progress_.active = true;
                progress_.transferredBytes = totalBytes;
                progress_.totalBytes = totalBytes;
            }
            AppendLog(L"文件发送完成");
            if (onProgressChanged) onProgressChanged();
            Sleep(120);
        } else if (abortRequested_) {
            AppendLog(g_peerAbortedSend.load() ? L"对方中止了文件传输" : L"已中止文件发送");
        } else {
            AppendLog(L"发送中断：目标设备已断开连接");
        }

        {
            MutexGuard plk(progressMutex_);
            progress_.active = false;
        }
        if (onProgressChanged) onProgressChanged();
    }).detach();
}

void NetworkEngine::AbortCurrentTransfer() {
    abortRequested_ = true;

    std::vector<std::pair<std::shared_ptr<PeerSession>, uint64_t>> recvToAbort;
    {
        MutexGuard slk(sessionsMutex_);
        MutexGuard rlk(g_recvFileMutex);
        for (auto& kv : sessions_) {
            auto& sess = kv.second;
            if (sess && sess->alive && (sess->recvTaskId != 0 || sess->hWriteFile != INVALID_HANDLE_VALUE)) {
                uint64_t tid = sess->recvTaskId;
                if (tid != 0) {
                    g_abortedRecvTaskIds[sess->info.deviceId] = tid;
                }
                CloseSessionFile(*sess, true);
                sess->recvTaskId = 0;
                recvToAbort.emplace_back(sess, tid);
            }
        }
    }

    if (!recvToAbort.empty()) {
        for (auto& item : recvToAbort) {
            std::vector<uint8_t> abortPkt;
            abortPkt.push_back(static_cast<uint8_t>(PacketCmd::TaskAbort));
            WriteU64BE(abortPkt, item.second);
            SendEncryptedFrame(*item.first, abortPkt);
        }
        AppendLog(L"已中止文件接收");
    }

    {
        MutexGuard plk(progressMutex_);
        progress_.active = false;
    }
    if (onProgressChanged) onProgressChanged();
}

ProgressSnapshot NetworkEngine::GetProgress() const {
    MutexGuard lk(progressMutex_);
    return progress_;
}
