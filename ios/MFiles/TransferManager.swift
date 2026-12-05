// TransferManager.swift
import Foundation
import Darwin
import UIKit
import AVFoundation
import CoreImage
import Network

struct PeerInfo: Identifiable, Codable, Hashable {
    var id: String { deviceId }
    let deviceId: String
    var name: String
    var ip: String
    var port: UInt16
    var pairCode: String
    var connected: Bool = false
    var onlineInLan: Bool = false
}

struct DiscoveredDevice: Identifiable, Hashable {
    var id: String { deviceId }
    let deviceId: String
    let name: String
    let ip: String
    let port: UInt16
}

final class TransferManager: ObservableObject {
    static let shared = TransferManager()

    let identity = DeviceIdentity.get()
    @Published var deviceName: String = ""
    @Published var savedPeers: [PeerInfo] = []
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var logs: [String] = []
    @Published var isTransferring = false
    @Published var isProgressFinishing = false
    @Published var progressLabel = ""
    @Published var progressValue: Double = 0.0
    private var progressGen: UInt64 = 0
    @Published var peerConnectedTick: Int = 0
    @Published var peerConnectFailedTick: Int = 0
    @Published var listenPort: UInt16 = Constants.DEFAULT_PORT
    @Published var isManualScanning: Bool = false
    private let listenPortKey = "listen_port"
    private let keepScreenOnKey = "mfiles_keep_screen_on"
    @Published var keepScreenOn: Bool = UserDefaults.standard.bool(forKey: "mfiles_keep_screen_on") {
        didSet {
            UserDefaults.standard.set(keepScreenOn, forKey: keepScreenOnKey)
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = self.keepScreenOn
            }
        }
    }
    private let keepAliveBgKey = "mfiles_keep_alive_bg_v1"
    @Published var keepAliveInBackground: Bool {
        didSet {
            UserDefaults.standard.set(keepAliveInBackground, forKey: keepAliveBgKey)
            if !keepAliveInBackground {
                log("已关闭后台保活")
                BackgroundAudioKeepAlive.shared.stop()
                if UIApplication.shared.applicationState == .background {
                    performBackgroundSuspend()
                }
            } else {
                log("已开启后台保活")
                if UIApplication.shared.applicationState == .background {
                    _ = BackgroundAudioKeepAlive.shared.start()
                }
            }
        }
    }
    private var isInBackgroundSuspended = false
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var bgSuspendWorkItem: DispatchWorkItem?
    private var heartbeatGen: Int = 0
    private let lifecycleLock = NSRecursiveLock()
    private var lastDiscoveryBroadcastTime: Date = .distantPast
    private var isScreenLocked = false
    private var isStartingTcp = false
    private var isStartingUdp = false
    private var resumeWorkItem: DispatchWorkItem?
    private var wakeResetWorkItem: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.mfiles.pathmonitor")
    private var lastKnownLocalIps: Set<String> = []
    @Published var localIpDisplay: String = ""
    @Published var cachedQrImage: UIImage?
    private var cachedQrKey: String = ""

    private final class Session {
        let fd: Int32
        let nwConn: NWConnection?
        var info: PeerInfo
        let connectedAt = Date()
        let sendLock = NSLock()
        let recvLock = NSLock()
        let nwRecvLock = NSLock()
        var nwRecvBuffer = Data()
        var abortedRecvTaskId: UInt64 = 0
        var alive = true
        var localGracefulDisconnect = false
        var superseded = false
        var lastSend = Date()
        var lastRecv = Date()
        var recvTaskId: UInt64 = 0
        var recvFileIdx: UInt32 = UInt32.max
        var fileHandle: FileHandle?
        var tempFileUrl: URL?
        var savedFileName = ""
        var recvTotal: UInt64 = 0
        var recvDone: UInt64 = 0

        init(fd: Int32, info: PeerInfo, nwConn: NWConnection? = nil) {
            self.fd = fd
            self.info = info
            self.nwConn = nwConn
        }
    }

    private struct DiscoveryEntry {
        var device: DiscoveredDevice
        var lastSeen: Date
        var udpPort: UInt16 = Constants.DISCOVERY_UDP_PORT
    }

    private var sessions: [String: Session] = [:]
    private let sessionsLock = NSLock()
    private var discoveryMap: [String: DiscoveryEntry] = [:]
    private let discoveryLock = NSLock()
    private var connectingEndpoints: Set<String> = []
    private var autoReconnectCooldownUntil: [String: Date] = [:]
    private var shortDisconnectStreak: [String: Int] = [:]
    private var pairedDeviceIdsSnapshot: Set<String> = []
    private var savedPeersSnapshot: [PeerInfo] = []

    private func getPairedDeviceIdsSnapshot() -> Set<String> {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return pairedDeviceIdsSnapshot
    }

    private func setPairedDeviceIdsSnapshot(_ ids: Set<String>) {
        sessionsLock.lock()
        pairedDeviceIdsSnapshot = ids
        sessionsLock.unlock()
    }

    private func getSavedPeersSnapshot() -> [PeerInfo] {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return savedPeersSnapshot
    }

    private func syncSavedPeersSnapshot(_ list: [PeerInfo]) {
        sessionsLock.lock()
        savedPeersSnapshot = list
        pairedDeviceIdsSnapshot = Set(list.map { $0.deviceId })
        sessionsLock.unlock()
    }

    private var listenFd: Int32 = -1
    private var udpFd: Int32 = -1
    private var running = false
    private var abortRequested = false
    private var activeSendTaskId: UInt64 = 0
    private var activeSendTargetIds: Set<String> = []
    private var abortedSendTargetIds: Set<String> = []
    private var peerAbortedSend = false
    private let sendAbortLock = NSLock()
    private var lastClipboardText = ""

    private let customDeviceNameKey = "mfiles_custom_device_name"
    private var lastCommittedDeviceName = ""
    private let savedPeersKey = "mfiles_saved_peers"
    private let lastActivePeerIdKey = "mfiles_last_active_peer_id"
    private let unpairedPeerIdsKey = "mfiles_unpaired_peer_ids"
    private var unpairedPeerIds: Set<String> = []
    private var lastUnpairPushTime: [String: Date] = [:]

    private init() {
        let savedPort = UserDefaults.standard.integer(forKey: listenPortKey)
        if savedPort >= 1024 && savedPort <= 65535 {
            self.listenPort = UInt16(savedPort)
        }
        if UserDefaults.standard.object(forKey: keepAliveBgKey) == nil {
            self.keepAliveInBackground = true
        } else {
            self.keepAliveInBackground = UserDefaults.standard.bool(forKey: keepAliveBgKey)
        }
        loadSavedPeers()
        let stored = UserDefaults.standard.string(forKey: customDeviceNameKey) ?? ""
        let trimmedStored = Self.sanitizeDeviceName(stored).trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = Self.sanitizeDeviceName(identity.deviceName.trimmingCharacters(in: .whitespacesAndNewlines))
        let initial = !trimmedStored.isEmpty ? trimmedStored : (!defaultName.isEmpty ? defaultName : "iPhone")
        self.deviceName = initial
        self.lastCommittedDeviceName = initial
        syncShareBridgeStateToAppGroup()
    }

    static func sanitizeDeviceName(_ raw: String) -> String {
        var filtered = ""
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) { continue }
            if scalar.value == 0x2028 || scalar.value == 0x2029 || scalar.value == 0xFFFC || scalar.value == 0xFFFD {
                continue
            }
            filtered.unicodeScalars.append(scalar)
        }
        return String(filtered.prefix(20))
    }

    func previewDeviceName(_ raw: String) {
        let cleaned = Self.sanitizeDeviceName(raw)
        if deviceName != cleaned {
            deviceName = cleaned
        }
    }

    func commitDeviceName() {
        let trimmed = Self.sanitizeDeviceName(deviceName).trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName: String
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: customDeviceNameKey)
            let sysDefault = Self.sanitizeDeviceName(identity.deviceName.trimmingCharacters(in: .whitespacesAndNewlines))
            finalName = !sysDefault.isEmpty ? sysDefault : "iPhone"
        } else {
            finalName = String(trimmed.prefix(20))
            UserDefaults.standard.set(finalName, forKey: customDeviceNameKey)
        }
        deviceName = finalName
        lastCommittedDeviceName = finalName
        syncShareBridgeStateToAppGroup()
        refreshLocalNetworkInfoIfNeeded()
        DispatchQueue.global(qos: .utility).async {
            self.sendDiscoveryBroadcastOnce()
        }
    }

    @discardableResult
    func updateListenPort(_ newPort: UInt16) -> Bool {
        guard newPort >= 1024 && newPort <= 65535 else { return false }
        let oldPort = listenPort
        listenPort = newPort
        UserDefaults.standard.set(Int(newPort), forKey: listenPortKey)
        if oldPort != newPort {
            restartTcpListener()
            refreshLocalNetworkInfoIfNeeded()
            DispatchQueue.global(qos: .utility).async {
                self.sendDiscoveryBroadcastOnce()
            }
        }
        return true
    }

    private func restartTcpListener() {
        lifecycleLock.lock()
        if listenFd >= 0 {
            let fdToClose = listenFd
            listenFd = -1
            Darwin.close(fdToClose)
        }
        isStartingTcp = false
        let shouldStart = running && !isInBackgroundSuspended
        lifecycleLock.unlock()

        log("监听端口已更改为 \(listenPort)")
        if shouldStart {
            startTcpServer()
        }
    }

    func log(_ msg: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(msg)"
        DispatchQueue.main.async {
            // 新日志始终插入第 1 行
            self.logs.insert(line, at: 0)
            if self.logs.count > 1000 { self.logs.removeLast() }
        }
    }

    private func triggerHaptic() {
        DispatchQueue.main.async {
            let generator = UIImpactFeedbackGenerator(style: .heavy)
            generator.prepare()
            if #available(iOS 13.0, *) {
                generator.impactOccurred(intensity: 1.0)
            } else {
                generator.impactOccurred()
            }
        }
    }

    private func closeSessionTransport(_ session: Session) {
        session.alive = false
        if let conn = session.nwConn {
            conn.cancel()
        }
        if session.fd >= 0 {
            Darwin.close(session.fd)
        }
    }

    func start() {
        guard !running else { return }
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = self.keepScreenOn
        }
        running = true
        HistoryDatabase.shared.initializeInBackground()
        lastKnownLocalIps = Set(getLocalIPAddresses())
        startTcpServer()
        startUdpDiscovery()
        startHeartbeatTimer()
        startNetworkPathMonitor()

        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isScreenLocked = true
            self.resumeWorkItem?.cancel()
            self.resumeWorkItem = nil
            // 无 Wi-Fi 连接（仅数据流量或完全断网）时，锁屏立即停止后台活动
            if !self.hasActiveLanInterface() && !self.isTransferring {
                BackgroundAudioKeepAlive.shared.stop()
                self.performBackgroundSuspend()
                return
            }
            if self.keepAliveInBackground && (BackgroundAudioKeepAlive.shared.isRunning || BackgroundAudioKeepAlive.shared.start()) {
                return
            }
            if !self.isTransferring {
                self.performBackgroundSuspend()
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isScreenLocked = false
            self.scheduleResumeFromInactive()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.onAppEnteredBackground()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleResumeFromInactive()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleResumeFromInactive()
        }

        DispatchQueue.global(qos: .background).async {
            StorageManager.shared.cleanupExpiredShareInbox()
            StorageManager.shared.cleanupTemporaryDirectory(olderThanSeconds: 0)
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            if let items = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) {
                for item in items where item.pathExtension == "mfiles_part_tmp" {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
        refreshLocalNetworkInfoIfNeeded()
        log("\(Constants.APP_NAME) \(Constants.APP_VERSION) 服务已启动，配对码：\(identity.pairCode)")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.4) {
            self.reconnectLastPeerIfNeeded()
        }
    }

    private func startNetworkPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let currentIps = self.getLocalIPAddresses()
            let currentSet = Set(currentIps)
            let prevSet = self.lastKnownLocalIps
            self.lastKnownLocalIps = currentSet

            self.refreshLocalNetworkInfoIfNeeded()

            let isBackgroundOrLocked = self.isScreenLocked || (UIApplication.shared.applicationState == .background)

            if path.status != .satisfied || currentSet.isEmpty {
                self.dropAllSessionsForNetworkLoss()
                if isBackgroundOrLocked && !self.isTransferring {
                    BackgroundAudioKeepAlive.shared.stop()
                    self.performBackgroundSuspend()
                }
                return
            }

            if self.isInBackgroundSuspended {
                if !isBackgroundOrLocked || self.keepAliveInBackground {
                    self.scheduleResumeFromInactive()
                }
                return
            }

            if !prevSet.isEmpty && prevSet != currentSet {
                self.dropSessionsNotMatchingLocalSubnets(currentIps)
                if !self.isInBackgroundSuspended {
                    self.reconnectLastPeerIfNeeded()
                }
            } else if prevSet.isEmpty && !currentSet.isEmpty {
                if !self.isInBackgroundSuspended {
                    self.reconnectLastPeerIfNeeded()
                }
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathMonitorQueue)
    }

    private func stopNetworkPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func dropAllSessionsForNetworkLoss() {
        sessionsLock.lock()
        let activeList = Array(sessions.values)
        sessions.removeAll()
        sessionsLock.unlock()

        discoveryLock.lock()
        let hadDiscovered = !discoveryMap.isEmpty
        discoveryMap.removeAll()
        discoveryLock.unlock()

        if !activeList.isEmpty {
            for s in activeList {
                try? s.fileHandle?.close()
                closeSessionTransport(s)
                log("设备 \(s.info.name) 已断开（本地网络已断开）")
            }
        }
        if !activeList.isEmpty || hadDiscovered {
            refreshDeviceListsUI()
        }
    }

    private func dropSessionsNotMatchingLocalSubnets(_ localIps: [String]) {
        sessionsLock.lock()
        let snapshot = Array(sessions.values)
        sessionsLock.unlock()
        for s in snapshot {
            let parts = s.info.ip.split(separator: ".")
            if parts.count == 4 {
                let prefix = "\(parts[0]).\(parts[1]).\(parts[2])."
                let reachable = localIps.contains { $0.hasPrefix(prefix) }
                if !reachable {
                    dropDeadSession(s.info.deviceId, reason: "网络接口已切换")
                }
            }
        }
    }

    private func startTcpServer() {
        lifecycleLock.lock()
        if listenFd >= 0 || isStartingTcp {
            lifecycleLock.unlock()
            return
        }
        isStartingTcp = true
        let bindPort = listenPort
        lifecycleLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                self.lifecycleLock.lock()
                self.isStartingTcp = false
                self.lifecycleLock.unlock()
                return
            }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = bindPort.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY.bigEndian

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                self.lifecycleLock.lock()
                self.isStartingTcp = false
                self.lifecycleLock.unlock()
                self.log("TCP 端口 \(bindPort) 绑定失败")
                return
            }
            self.lifecycleLock.lock()
            self.listenFd = fd
            self.isStartingTcp = false
            self.lifecycleLock.unlock()

            while self.running && self.listenFd == fd {
                var cAddr = sockaddr_in()
                var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &cAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &cLen)
                    }
                }
                if cfd < 0 { break }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &cAddr.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let ipStr = String(cString: ipBuf)
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleSocket(fd: cfd, nwConn: nil, remoteIp: ipStr, isOutbound: false, expectedCode: "", isFreshPair: false)
                }
            }
        }
    }

    private func getDiscoveryTargetAddresses() -> [in_addr] {
        var seenNetOrder = Set<UInt32>()
        var addrs: [in_addr] = []

        func appendUnique(_ addr: in_addr) {
            if addr.s_addr != 0 && seenNetOrder.insert(addr.s_addr).inserted {
                addrs.append(addr)
            }
        }

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = Int32(ptr.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, (flags & IFF_BROADCAST) != 0,
                      ptr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET),
                      let dst = ptr.pointee.ifa_dstaddr else { continue }
                let ifName = String(cString: ptr.pointee.ifa_name).lowercased()
                if ifName.hasPrefix("pdp_ip") || ifName.hasPrefix("utun") ||
                   ifName.hasPrefix("ipsec") || ifName.hasPrefix("ppp") ||
                   ifName.hasPrefix("awdl") || ifName.hasPrefix("llw") {
                    continue
                }
                let sin = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                appendUnique(sin.sin_addr)
            }
            freeifaddrs(ifaddr)
        }
        var globalBcast = in_addr()
        globalBcast.s_addr = INADDR_BROADCAST
        appendUnique(globalBcast)

        // 同时向已配对设备的历史 IP 发送单播探测，确保跨路由或关闭广播转发的对端能立即收到上线包
        for p in getSavedPeersSnapshot() {
            var ia = in_addr()
            if !p.ip.isEmpty, inet_pton(AF_INET, p.ip, &ia) == 1 {
                appendUnique(ia)
            }
        }
        return addrs
    }

    private func sendDiscoveryBroadcastOnce() {
        guard udpFd >= 0 else { return }
        let localPort = self.listenPort
        var pkt = Data("MFDP".utf8)
        pkt.append(UInt8((localPort >> 8) & 0xFF))
        pkt.append(UInt8(localPort & 0xFF))
        let idB = Data(self.identity.deviceId.utf8)
        let nmB = Data(self.deviceName.utf8)
        pkt.append(UInt8(idB.count)); pkt.append(idB)
        pkt.append(UInt8(nmB.count)); pkt.append(nmB)
        pkt.append(0x00)
        appendPairedIdsExtension(to: &pkt)

        let primaryLanIp = getPrimaryQrIPv4Address()
        var lanIfIdx: UInt32 = (primaryLanIp != "127.0.0.1") ? findInterfaceIndexForIp(primaryLanIp) : 0
        if lanIfIdx > 0 {
            _ = setsockopt(udpFd, IPPROTO_IP, IP_BOUND_IF, &lanIfIdx, socklen_t(MemoryLayout<UInt32>.size))
        }
        defer {
            if lanIfIdx > 0 {
                var zeroIf: UInt32 = 0
                _ = setsockopt(udpFd, IPPROTO_IP, IP_BOUND_IF, &zeroIf, socklen_t(MemoryLayout<UInt32>.size))
            }
        }

        for bAddr in self.getDiscoveryTargetAddresses() {
            var bcast = sockaddr_in()
            bcast.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bcast.sin_family = sa_family_t(AF_INET)
            bcast.sin_port = Constants.DISCOVERY_UDP_PORT.bigEndian
            bcast.sin_addr = bAddr
            pkt.withUnsafeBytes { raw in
                withUnsafePointer(to: &bcast) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(self.udpFd, raw.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        // 若已配对设备缓存有跨路由 NAT 映射端口，额外向该端口补发单播探测
        let peersSnapshot = getSavedPeersSnapshot()
        discoveryLock.lock()
        var extraTargets: [(String, UInt16)] = []
        for p in peersSnapshot where !p.ip.isEmpty {
            if let entry = discoveryMap[p.deviceId], entry.udpPort > 0, entry.udpPort != Constants.DISCOVERY_UDP_PORT {
                extraTargets.append((p.ip, entry.udpPort))
            }
        }
        discoveryLock.unlock()

        for (ip, uPort) in extraTargets {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = uPort.bigEndian
            guard inet_pton(AF_INET, ip, &dst.sin_addr) == 1 else { continue }
            pkt.withUnsafeBytes { raw in
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(self.udpFd, raw.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private func appendPairedIdsExtension(to pkt: inout Data) {
        let ids = Array(getPairedDeviceIdsSnapshot().prefix(20))
        pkt.append(0x01)
        pkt.append(UInt8(ids.count))
        for pid in ids {
            let b = Data(pid.utf8)
            let len = min(b.count, 255)
            pkt.append(UInt8(len))
            pkt.append(b.prefix(len))
        }
    }

    private func invalidateStalePairingFromRemote(deviceId: String, deviceName: String) {
        sessionsLock.lock()
        let wasPaired = pairedDeviceIdsSnapshot.remove(deviceId) != nil
        autoReconnectCooldownUntil.removeValue(forKey: deviceId)
        shortDisconnectStreak.removeValue(forKey: deviceId)
        let activeSess = sessions.removeValue(forKey: deviceId)
        sessionsLock.unlock()

        if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == deviceId {
            UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
        }
        if let s = activeSess {
            try? s.fileHandle?.close()
            closeSessionTransport(s)
        }
        if wasPaired {
            DispatchQueue.main.async {
                self.savedPeers.removeAll { $0.deviceId == deviceId }
                self.persistSavedPeers(self.savedPeers)
                self.refreshDeviceListsUI()
            }
            log("检测到设备 \(deviceName) 已重置或解除配对，已自动清除本机配对记录")
        }
    }

    private func sendMfcrReverseConnect(ip: String, udpPort: UInt16) {
        guard udpFd >= 0, !ip.isEmpty, udpPort > 0 else { return }
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = udpPort.bigEndian
        guard inet_pton(AF_INET, ip, &dst.sin_addr) == 1 else { return }

        let localPort = self.listenPort
        var pkt = Data("MFCR".utf8)
        pkt.append(UInt8((localPort >> 8) & 0xFF))
        pkt.append(UInt8(localPort & 0xFF))
        let idB = Data(identity.deviceId.utf8)
        pkt.append(UInt8(idB.count))
        pkt.append(idB)

        pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(self.udpFd, raw.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func refreshDeviceListsUI() {
        sessionsLock.lock()
        let activeSessions = sessions.filter { $0.value.alive }
        let activeIds = Set(activeSessions.keys)
        sessionsLock.unlock()

        discoveryLock.lock()
        let onlineMap = discoveryMap.mapValues { $0.device }
        discoveryLock.unlock()

        DispatchQueue.main.async {
            let savedIds = Set(self.savedPeers.map { $0.deviceId })

            // 1. “同层局域网设备”严格只显示未配对的新设备
            let unpaired = onlineMap.values
                .filter { !savedIds.contains($0.deviceId) && !activeIds.contains($0.deviceId) }
                .sorted { $0.deviceId < $1.deviceId }
            if self.discoveredDevices != unpaired {
                self.discoveredDevices = unpaired
            }

            // 2. 更新 “已配对 / 在线设备” 的三态（已连接 / 在线 / 离线）
            var didChange = false
            for i in self.savedPeers.indices {
                let id = self.savedPeers[i].deviceId
                let oldPeer = self.savedPeers[i]
                if let sess = activeSessions[id] {
                    self.savedPeers[i].connected = true
                    self.savedPeers[i].onlineInLan = true
                    self.savedPeers[i].ip = sess.info.ip
                    self.savedPeers[i].name = sess.info.name
                } else if let lan = onlineMap[id] {
                    self.savedPeers[i].connected = false
                    self.savedPeers[i].onlineInLan = true
                    self.savedPeers[i].ip = lan.ip
                    self.savedPeers[i].name = lan.name
                } else {
                    self.savedPeers[i].connected = false
                    self.savedPeers[i].onlineInLan = false
                }
                if self.savedPeers[i] != oldPeer {
                    didChange = true
                }
            }
            if didChange {
                self.syncShareBridgeStateToAppGroup(peersOverride: self.savedPeers)
            }
        }
    }

    private func startUdpDiscovery() {
        lifecycleLock.lock()
        if udpFd >= 0 || isStartingUdp {
            lifecycleLock.unlock()
            return
        }
        isStartingUdp = true
        lifecycleLock.unlock()

        DispatchQueue.global(qos: .utility).async { [self] in
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                self.lifecycleLock.lock()
                self.isStartingUdp = false
                self.lifecycleLock.unlock()
                return
            }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = Constants.DISCOVERY_UDP_PORT.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY.bigEndian

            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            self.lifecycleLock.lock()
            self.udpFd = fd
            self.isStartingUdp = false
            self.lifecycleLock.unlock()

            var buf = [UInt8](repeating: 0, count: 1024)
            while self.running && self.udpFd == fd {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, buf.count, 0, $0, &fromLen)
                    }
                }
                if n < 0 {
                    if !self.running || self.udpFd != fd || errno == EBADF || errno == ENOTSOCK {
                        break
                    }
                    continue
                }
                guard n >= 7 else { continue }

                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let ipStr = String(cString: ipBuf)
                let senderUdpPort = UInt16(bigEndian: from.sin_port)

                // 处理跨路由反向连接请求 MFCR
                if buf[0] == 0x4D, buf[1] == 0x46, buf[2] == 0x43, buf[3] == 0x52 {
                    let senderTcpPort = (UInt16(buf[4]) << 8) | UInt16(buf[5])
                    let reqIdLen = Int(buf[6])
                    if 7 + reqIdLen <= n {
                        let reqDevId = (String(bytes: buf[7..<(7 + reqIdLen)], encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !reqDevId.isEmpty && reqDevId != self.identity.deviceId && !self.unpairedPeerIds.contains(reqDevId) {
                            var matchedPeer: PeerInfo?
                            if Thread.isMainThread {
                                matchedPeer = self.savedPeers.first(where: { $0.deviceId == reqDevId })
                            } else {
                                DispatchQueue.main.sync {
                                    matchedPeer = self.savedPeers.first(where: { $0.deviceId == reqDevId })
                                }
                            }
                            if let saved = matchedPeer {
                                self.sessionsLock.lock()
                                let alreadyConn = (self.sessions[reqDevId]?.alive == true)
                                self.sessionsLock.unlock()
                                if !alreadyConn {
                                    let targetPort = senderTcpPort > 0 ? senderTcpPort : (saved.port > 0 ? saved.port : Constants.DEFAULT_PORT)
                                    self.connectToPeer(ip: ipStr, port: targetPort, pairCode: saved.pairCode, isAutoReconnect: true, isFreshPair: false)
                                }
                            }
                        }
                    }
                    continue
                }

                guard n >= 8, buf[0] == 0x4D, buf[1] == 0x46, buf[2] == 0x44, buf[3] == 0x50 else { continue }
                let port = (UInt16(buf[4]) << 8) | UInt16(buf[5])
                var pos = 6
                let idLen = Int(buf[pos]); pos += 1
                guard pos + idLen + 1 <= n else { continue }
                let devId = String(bytes: buf[pos..<(pos + idLen)], encoding: .utf8) ?? ""; pos += idLen
                let nmLen = Int(buf[pos]); pos += 1
                guard pos + nmLen <= n else { continue }
                let devName = String(bytes: buf[pos..<(pos + nmLen)], encoding: .utf8) ?? ""; pos += nmLen
                let isReply: UInt8 = (pos < n) ? buf[pos] : 0x00
                if pos < n { pos += 1 }

                var remoteHasPairedList = false
                var remotePairedIds = Set<String>()
                if pos + 2 <= n && buf[pos] == 0x01 {
                    pos += 1
                    let count = Int(buf[pos]); pos += 1
                    var parsedAll = true
                    for _ in 0..<count {
                        guard pos < n else { parsedAll = false; break }
                        let itemLen = Int(buf[pos]); pos += 1
                        guard pos + itemLen <= n else { parsedAll = false; break }
                        if let pid = String(bytes: buf[pos..<(pos + itemLen)], encoding: .utf8), !pid.isEmpty {
                            remotePairedIds.insert(pid)
                        }
                        pos += itemLen
                    }
                    if parsedAll {
                        remoteHasPairedList = true
                    }
                }

                guard devId != self.identity.deviceId else { continue }

                let dev = DiscoveredDevice(deviceId: devId, name: devName, ip: ipStr, port: port)
                self.discoveryLock.lock()
                self.discoveryMap[devId] = DiscoveryEntry(device: dev, lastSeen: Date(), udpPort: senderUdpPort)
                self.discoveryLock.unlock()

                if remoteHasPairedList &&
                    self.getPairedDeviceIdsSnapshot().contains(devId) &&
                    !remotePairedIds.contains(self.identity.deviceId) {
                    self.invalidateStalePairingFromRemote(deviceId: devId, deviceName: devName)
                } else {
                    self.refreshDeviceListsUI()
                    if !self.isScreenLocked && UserDefaults.standard.string(forKey: self.lastActivePeerIdKey) == devId {
                        self.reconnectLastPeerIfNeeded()
                    }
                }

                // 上线自动补发解除配对通知
                if self.unpairedPeerIds.contains(devId) {
                    let now = Date()
                    let last = self.lastUnpairPushTime[devId] ?? .distantPast
                    if now.timeIntervalSince(last) > 10.0 {
                        self.lastUnpairPushTime[devId] = now
                        DispatchQueue.global(qos: .utility).async {
                            let targetPort = port > 0 ? port : Constants.DEFAULT_PORT
                            let nwAttempt = self.connectWithNetworkFramework(ip: ipStr, port: targetPort, timeoutSec: 2)
                            var bsdFd: Int32 = -1
                            if nwAttempt.conn == nil {
                                bsdFd = self.connectWithTimeout(ip: ipStr, port: targetPort, timeoutSec: 2).fd
                            }
                            if nwAttempt.conn != nil || bsdFd >= 0 {
                                let tmp = Session(fd: bsdFd, info: PeerInfo(deviceId: devId, name: devName, ip: ipStr, port: targetPort, pairCode: ""), nwConn: nwAttempt.conn)
                                let localPort = self.listenPort
                                let idB = Data(self.identity.deviceId.utf8)
                                let nmB = Data(self.deviceName.utf8)
                                let ownB = Data(self.identity.pairCode.utf8)
                                var req = Data([0x01, UInt8(idB.count)])
                                req.append(idB)
                                req.append(UInt8(nmB.count)); req.append(nmB)
                                req.append(UInt8((localPort >> 8) & 0xFF))
                                req.append(UInt8(localPort & 0xFF))
                                req.append(0)
                                req.append(UInt8(ownB.count)); req.append(ownB)
                                req.append(0x02) // 0x02 = 离线解除配对同步探测
                                if self.sendFrame(session: tmp, plain: req),
                                   let ack = self.recvFrame(session: tmp), ack.count >= 2, ack[0] == 0x02 {
                                    let st = ack[1]
                                    if st == 0x00 {
                                        if self.sendFrame(session: tmp, plain: Data([0x0A])) {
                                            usleep(30_000)
                                            self.clearPeerUnpaired(devId)
                                        }
                                    } else if st == 0x03 {
                                        self.clearPeerUnpaired(devId)
                                    }
                                }
                                self.closeSessionTransport(tmp)
                            }
                        }
                    }
                }

                // 原路发回 from（保留 NAT 映射源端口），穿透跨路由 NAT 映射
                if isReply == 0x00 {
                    let localPort = self.listenPort
                    var reply = Data("MFDP".utf8)
                    reply.append(UInt8((localPort >> 8) & 0xFF))
                    reply.append(UInt8(localPort & 0xFF))
                    let idB = Data(self.identity.deviceId.utf8)
                    let nmB = Data(self.deviceName.utf8)
                    reply.append(UInt8(idB.count)); reply.append(idB)
                    reply.append(UInt8(nmB.count)); reply.append(nmB)
                    reply.append(0x01)
                    self.appendPairedIdsExtension(to: &reply)

                    var dst = from
                    reply.withUnsafeBytes { raw in
                        withUnsafePointer(to: &dst) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                _ = sendto(fd, raw.baseAddress, reply.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
    }

    private func startHeartbeatTimer() {
        heartbeatGen += 1
        let myGen = heartbeatGen
        DispatchQueue.global(qos: .utility).async { [self] in
            while self.running && self.heartbeatGen == myGen && !self.isInBackgroundSuspended {
                Thread.sleep(forTimeInterval: 2.0)
                if !self.running || self.heartbeatGen != myGen || self.isInBackgroundSuspended { break }

                let now = Date()
                self.sessionsLock.lock()
                let list = Array(self.sessions.values)
                let activeIds = Set(self.sessions.filter { $0.value.alive }.keys)
                self.sessionsLock.unlock()

                let discoveryInterval: TimeInterval = list.isEmpty ? 4.0 : 10.0
                if self.udpFd >= 0 && now.timeIntervalSince(self.lastDiscoveryBroadcastTime) >= discoveryInterval {
                    self.lastDiscoveryBroadcastTime = now
                    self.sendDiscoveryBroadcastOnce()
                }

                // 清理超时发现设备（活跃 TCP 连接中的设备不过期）
                var expiredAny = false
                self.discoveryLock.lock()
                for (k, v) in self.discoveryMap where !activeIds.contains(k) && now.timeIntervalSince(v.lastSeen) > 15.0 {
                    self.discoveryMap.removeValue(forKey: k)
                    expiredAny = true
                }
                self.discoveryLock.unlock()
                if expiredAny {
                    self.refreshDeviceListsUI()
                }

                for s in list {
                    if now.timeIntervalSince(s.lastRecv) > Constants.RECV_TIMEOUT_SEC {
                        self.dropDeadSession(s.info.deviceId, reason: "心跳超时")
                    } else if now.timeIntervalSince(s.lastSend) >= Constants.HEARTBEAT_SEC {
                        _ = self.sendFrame(session: s, plain: Data([0x08]))
                    }
                }
            }
        }
    }

    private func isPrivateLanIp(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let h = UInt32(bigEndian: addr.s_addr)
        return (h & 0xFF000000) == 0x0A000000 ||
               (h & 0xFFF00000) == 0xAC100000 ||
               (h & 0xFFFF0000) == 0xC0A80000 ||
               (h & 0xFFFF0000) == 0xA9FE0000
    }

    /// 使用 Apple Network.framework 建立出站 TCP 连接（兼容 iOS 14.3 本地网络 NECP 策略）
    private func connectWithNetworkFramework(ip: String, port: UInt16, timeoutSec: Int = 3) -> (conn: NWConnection?, errDesc: String) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return (nil, "端口无效")
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = timeoutSec

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        if isPrivateLanIp(ip) {
            params.prohibitedInterfaceTypes = [.cellular]
        }
        params.includePeerToPeer = true

        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        let queue = DispatchQueue(label: "com.mfiles.nwconn.\(UUID().uuidString)")
        let sem = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var finished = false
        var connected = false
        var lastErr = "连接超时"

        conn.stateUpdateHandler = { state in
            stateLock.lock()
            let alreadyFinished = finished
            switch state {
            case .ready:
                if !alreadyFinished {
                    finished = true
                    connected = true
                    stateLock.unlock()
                    sem.signal()
                    return
                }
            case .failed(let err):
                if !alreadyFinished {
                    finished = true
                    lastErr = err.localizedDescription
                    stateLock.unlock()
                    sem.signal()
                    return
                } else {
                    stateLock.unlock()
                    conn.cancel()
                    return
                }
            case .waiting(let err):
                if !alreadyFinished {
                    lastErr = err.localizedDescription
                    if #available(iOS 14.2, *) {
                        if conn.currentPath?.unsatisfiedReason == .localNetworkDenied {
                            finished = true
                            lastErr = "未授权本地网络权限，请在系统“设置 → 隐私 → 本地网络”中开启“传送门”"
                            stateLock.unlock()
                            sem.signal()
                            return
                        }
                    }
                }
            case .cancelled:
                if !alreadyFinished {
                    finished = true
                    stateLock.unlock()
                    sem.signal()
                    return
                }
            default:
                break
            }
            stateLock.unlock()
        }

        conn.start(queue: queue)
        let waitRes = sem.wait(timeout: .now() + .seconds(timeoutSec))
        stateLock.lock()
        let isOk = connected
        let errText = lastErr
        if !finished {
            finished = true
        }
        stateLock.unlock()

        if waitRes == .timedOut || !isOk {
            conn.cancel()
            return (nil, errText)
        }
        return (conn, "")
    }

    private func findInterfaceIndexForIp(_ ip: String) -> UInt32 {
        var targetAddr = in_addr()
        guard inet_pton(AF_INET, ip, &targetAddr) == 1 else {
            return if_nametoindex("en0")
        }
        let targetNet = UInt32(bigEndian: targetAddr.s_addr)

        var matchedIdx: UInt32 = 0
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = Int32(ptr.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                      ptr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET),
                      let maskPtr = ptr.pointee.ifa_netmask else { continue }
                let localSin = ptr.pointee.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let maskSin = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let localIp = UInt32(bigEndian: localSin.sin_addr.s_addr)
                let mask = UInt32(bigEndian: maskSin.sin_addr.s_addr)
                if mask != 0 && (targetNet & mask) == (localIp & mask) {
                    let idx = if_nametoindex(ptr.pointee.ifa_name)
                    if idx > 0 {
                        matchedIdx = idx
                        break
                    }
                }
            }
            freeifaddrs(ifaddr)
        }
        return matchedIdx > 0 ? matchedIdx : if_nametoindex("en0")
    }

    /// 带超时的 TCP 连接（兼容 iOS 14+ 本地网络路由与同网段物理网卡绑定重试）
    private func connectWithTimeout(ip: String, port: UInt16, timeoutSec: Int = 2, bindWifiIfIndex: UInt32 = 0) -> (fd: Int32, err: Int32) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return (-1, errno) }

        if bindWifiIfIndex > 0 {
            var ifIdx = bindWifiIfIndex
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return (-1, EINVAL)
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let connectErr = errno

        if res != 0 {
            if connectErr != EINPROGRESS {
                Darwin.close(fd)
                return (-1, connectErr)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let sel = Darwin.poll(&pfd, 1, Int32(timeoutSec * 1000))
            if sel <= 0 {
                let pollErr = (sel == 0) ? ETIMEDOUT : errno
                Darwin.close(fd)
                return (-1, pollErr)
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
            if soError != 0 {
                Darwin.close(fd)
                return (-1, soError)
            }
        }

        _ = fcntl(fd, F_SETFL, flags)
        return (fd, 0)
    }

    func connectToPeer(ip: String, port: UInt16, pairCode: String, isAutoReconnect: Bool = false, isFreshPair: Bool = false) {
        let rawInput = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInput.isEmpty else { return }
        var cleanIp = rawInput
        var resolvedPort = port
        if let colonIdx = rawInput.firstIndex(of: ":") {
            cleanIp = String(rawInput[..<colonIdx])
            if let p = UInt16(rawInput[rawInput.index(after: colonIdx)...]), p > 0 {
                resolvedPort = p
            }
        }
        guard !cleanIp.isEmpty else { return }
        let endpointKey = "\(cleanIp):\(resolvedPort)"

        if isAutoReconnect && isScreenLocked {
            return
        }

        let matchedPeerIds = savedPeers.filter { $0.ip == cleanIp }.map { $0.deviceId }
        if !isFreshPair && matchedPeerIds.isEmpty {
            log("拒绝连接：未在已配对设备列表中找到 \(cleanIp)")
            return
        }
        sessionsLock.lock()
        if !isAutoReconnect || isFreshPair {
            for pid in matchedPeerIds {
                autoReconnectCooldownUntil.removeValue(forKey: pid)
                shortDisconnectStreak[pid] = 0
            }
        } else {
            let now = Date()
            if matchedPeerIds.contains(where: { (autoReconnectCooldownUntil[$0] ?? .distantPast) > now }) {
                sessionsLock.unlock()
                return
            }
            if sessions.values.contains(where: { $0.alive && $0.info.ip == cleanIp }) {
                sessionsLock.unlock()
                return
            }
        }
        if connectingEndpoints.contains(endpointKey) {
            sessionsLock.unlock()
            return
        }
        connectingEndpoints.insert(endpointKey)
        sessionsLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                self.sessionsLock.lock()
                self.connectingEndpoints.remove(endpointKey)
                self.sessionsLock.unlock()
            }

            if isAutoReconnect {
                self.sessionsLock.lock()
                let alreadyUp = self.sessions.values.contains(where: { $0.alive && $0.info.ip == cleanIp })
                self.sessionsLock.unlock()
                if alreadyUp { return }
                self.log("正在自动重连上次设备 \(cleanIp) ...")
            } else {
                self.log("正在连接 \(cleanIp) ...")
            }

            self.discoveryLock.lock()
            let discMatch = self.discoveryMap.values.first(where: { $0.device.ip == cleanIp })
            self.discoveryLock.unlock()

            if let dm = discMatch, dm.udpPort != 0, dm.udpPort != Constants.DISCOVERY_UDP_PORT {
                self.sendMfcrReverseConnect(ip: cleanIp, udpPort: dm.udpPort)
            }

            // 1. 优先使用 Network.framework 建立连接
            let nwAttempt = self.connectWithNetworkFramework(ip: cleanIp, port: resolvedPort, timeoutSec: 3)
            if let conn = nwAttempt.conn {
                self.handleSocket(fd: -1, nwConn: conn, remoteIp: cleanIp, isOutbound: true, expectedCode: pairCode, isFreshPair: isFreshPair)
                return
            }

            // 2. 自动回退至同网段绑定 BSD Socket 重试
            let ifIdx = self.findInterfaceIndexForIp(cleanIp)
            let bsdAttempt = self.connectWithTimeout(ip: cleanIp, port: resolvedPort, timeoutSec: 2, bindWifiIfIndex: ifIdx)
            if bsdAttempt.fd >= 0 {
                self.handleSocket(fd: bsdAttempt.fd, nwConn: nil, remoteIp: cleanIp, isOutbound: true, expectedCode: pairCode, isFreshPair: isFreshPair)
                return
            }

            // 3. 若对方位于下层路由器后方，发送 MFCR 反向回连请求并等待入站 TCP
            if let dm = discMatch, dm.udpPort != 0 {
                self.sendMfcrReverseConnect(ip: cleanIp, udpPort: dm.udpPort)
                for _ in 0..<20 {
                    usleep(100_000)
                    self.sessionsLock.lock()
                    let connectedNow = self.sessions.values.contains(where: { $0.alive && $0.info.ip == cleanIp })
                    self.sessionsLock.unlock()
                    if connectedNow {
                        return
                    }
                }
            }

            let errReason = nwAttempt.errDesc.isEmpty ? String(cString: strerror(bsdAttempt.err)) : nwAttempt.errDesc
            self.log(isAutoReconnect
                ? "自动重连失败（目标可能离线），可随时手动点击连接"
                : "无法连接 \(cleanIp)（\(errReason)）")
            DispatchQueue.main.async {
                self.peerConnectFailedTick += 1
            }
            self.refreshDeviceListsUI()
        }
    }

    /// 内部被动断线清理（保留 lastActivePeerId，以便切回前台时自动重连）
    private func dropDeadSession(_ deviceId: String, reason: String) {
        sessionsLock.lock()
        let removed = sessions.removeValue(forKey: deviceId)
        sessionsLock.unlock()
        discoveryLock.lock()
        discoveryMap.removeValue(forKey: deviceId)
        discoveryLock.unlock()
        if let s = removed {
            try? s.fileHandle?.close()
            closeSessionTransport(s)
            log("设备 \(s.info.name) 已断开（\(reason)）")
        }
        refreshDeviceListsUI()
    }

    /// 用户主动点击「断开」：断开连接并清除自动重连记录，同时保持设备为 [在线]
    func disconnectPeer(_ deviceId: String) {
        if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == deviceId {
            UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
        }
        sessionsLock.lock()
        let removed = sessions.removeValue(forKey: deviceId)
        if let s = removed {
            s.localGracefulDisconnect = true
        }
        sessionsLock.unlock()

        if let s = removed {
            discoveryLock.lock()
            let prevUdpPort = discoveryMap[deviceId]?.udpPort ?? Constants.DISCOVERY_UDP_PORT
            discoveryMap[deviceId] = DiscoveryEntry(
                device: DiscoveredDevice(deviceId: deviceId, name: s.info.name, ip: s.info.ip, port: s.info.port),
                lastSeen: Date(),
                udpPort: prevUdpPort
            )
            discoveryLock.unlock()

            // 主动断开前发送 0x09 通知对端，让对端也清除自动重连标记
            _ = sendFrame(session: s, plain: Data([0x09]))
            usleep(30_000)

            try? s.fileHandle?.close()
            closeSessionTransport(s)

            triggerHaptic()
            log("已主动断开设备：\(s.info.name)")
        }
        refreshDeviceListsUI()
    }

    func scheduleResumeFromInactive() {
        BackgroundAudioKeepAlive.shared.stop()
        lifecycleLock.lock()
        bgSuspendWorkItem?.cancel()
        bgSuspendWorkItem = nil
        endBgTaskIfNeeded()
        resumeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onAppBecameActive()
        }
        resumeWorkItem = work
        lifecycleLock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// App 冷启动或从后台/解锁切回前台时调用：清理死连接并自动重连上次连接过的设备
    func onAppBecameActive() {
        BackgroundAudioKeepAlive.shared.stop()
        lifecycleLock.lock()
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        bgSuspendWorkItem?.cancel()
        bgSuspendWorkItem = nil
        endBgTaskIfNeeded()

        UIApplication.shared.isIdleTimerDisabled = keepScreenOn
        if isInBackgroundSuspended {
            isInBackgroundSuspended = false
            if listenFd < 0 {
                startTcpServer()
            }
            if udpFd < 0 {
                startUdpDiscovery()
            }
            if pathMonitor == nil {
                startNetworkPathMonitor()
            }
            startHeartbeatTimer()
        }
        lifecycleLock.unlock()

        refreshLocalNetworkInfoIfNeeded()
        // 主动发一轮探测广播；若上次设备在线，收到其 UDP 回复后会自动触发重连；若不在线则不会盲目发起 TCP 重连
        DispatchQueue.global(qos: .utility).async {
            self.lastDiscoveryBroadcastTime = Date()
            self.sendDiscoveryBroadcastOnce()
        }
        reconnectLastPeerIfNeeded()
    }

    func onAppEnteredBackground() {
        // 进入后台且空闲时自动清理超过 5 分钟的 tmp 文件
        if !isTransferring {
            DispatchQueue.global(qos: .utility).async {
                StorageManager.shared.cleanupTemporaryDirectory(olderThanSeconds: 300)
                StorageManager.shared.cleanupExpiredShareInbox()
            }
        }
        lifecycleLock.lock()
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        bgSuspendWorkItem?.cancel()
        bgSuspendWorkItem = nil
        lifecycleLock.unlock()

        // 无 Wi-Fi（纯蜂窝流量或完全断网）时停止后台活动，省电防强杀
        if keepAliveInBackground && hasActiveLanInterface() && BackgroundAudioKeepAlive.shared.start() {
            return
        }

        // 未开启后台保活或音频会话未激活时，走原有安全挂起流程防止被系统强杀
        BackgroundAudioKeepAlive.shared.stop()
        lifecycleLock.lock()
        if isInBackgroundSuspended {
            lifecycleLock.unlock()
            return
        }
        if bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "MFilesSuspend") { [weak self] in
                self?.performBackgroundSuspend()
            }
        }
        let work = DispatchWorkItem { [weak self] in
            self?.performBackgroundSuspend()
        }
        bgSuspendWorkItem = work
        lifecycleLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func endBgTaskIfNeeded() {
        if bgTask != .invalid {
            let id = bgTask
            bgTask = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    func performBackgroundSuspend() {
        lifecycleLock.lock()
        bgSuspendWorkItem?.cancel()
        bgSuspendWorkItem = nil
        if isInBackgroundSuspended {
            endBgTaskIfNeeded()
            lifecycleLock.unlock()
            return
        }
        isInBackgroundSuspended = true
        heartbeatGen += 1
        stopNetworkPathMonitor()

        sessionsLock.lock()
        let activeList = Array(sessions.values)
        sessions.removeAll()
        sessionsLock.unlock()
        for s in activeList {
            try? s.fileHandle?.close()
            closeSessionTransport(s)
        }

        if listenFd >= 0 {
            let fdToClose = listenFd
            listenFd = -1
            Darwin.close(fdToClose)
        }
        if udpFd >= 0 {
            let fdToClose = udpFd
            udpFd = -1
            Darwin.close(fdToClose)
        }
        endBgTaskIfNeeded()
        lifecycleLock.unlock()

        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        URLCache.shared.removeAllCachedResponses()
        refreshDeviceListsUI()
    }

    func wakeScreenOnceOnReceive() {
        DispatchQueue.main.async {
            guard !self.keepScreenOn else { return }
            self.wakeResetWorkItem?.cancel()
            UIApplication.shared.isIdleTimerDisabled = true
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, !self.keepScreenOn else { return }
                UIApplication.shared.isIdleTimerDisabled = false
            }
            self.wakeResetWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
        }
    }

    func reconnectLastPeerIfNeeded() {
        guard !isScreenLocked, !isInBackgroundSuspended else { return }
        guard let lastId = UserDefaults.standard.string(forKey: lastActivePeerIdKey),
              !lastId.isEmpty else { return }

        sessionsLock.lock()
        let alreadyConnected = (sessions[lastId]?.alive == true)
        let cooldownUntil = autoReconnectCooldownUntil[lastId] ?? .distantPast
        sessionsLock.unlock()
        if alreadyConnected || Date() < cooldownUntil { return }

        guard let peer = savedPeers.first(where: { $0.deviceId == lastId }) else { return }

        discoveryLock.lock()
        let liveDisc = discoveryMap[lastId].flatMap { Date().timeIntervalSince($0.lastSeen) < 15.0 ? $0 : nil }
        discoveryLock.unlock()

        // 如果上次设备当前不在线，则不重试重连以节省资源
        guard liveDisc != nil || peer.onlineInLan else { return }

        let targetIp = liveDisc?.device.ip ?? peer.ip
        let targetPort = (liveDisc?.device.port ?? peer.port) > 0 ? (liveDisc?.device.port ?? peer.port) : Constants.DEFAULT_PORT
        guard !targetIp.isEmpty else { return }

        // 双端同时发现彼此上线时错开 350ms 发起出站连接，避免同时双向拨号覆盖会话
        if identity.deviceId > lastId {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self, !self.isScreenLocked, !self.isInBackgroundSuspended else { return }
                self.sessionsLock.lock()
                let up = (self.sessions[lastId]?.alive == true)
                let cd = self.autoReconnectCooldownUntil[lastId] ?? .distantPast
                self.sessionsLock.unlock()
                guard !up, Date() >= cd else { return }
                self.connectToPeer(ip: targetIp, port: targetPort, pairCode: peer.pairCode, isAutoReconnect: true, isFreshPair: false)
            }
            return
        }

        connectToPeer(ip: targetIp, port: targetPort, pairCode: peer.pairCode, isAutoReconnect: true, isFreshPair: false)
    }

    /// 主页顶部下拉刷新，主动扫描一次同层局域网设备并重置后台定时扫描计时器
    func triggerManualLanScan(completion: (() -> Void)? = nil) {
        if isManualScanning {
            DispatchQueue.main.async { completion?() }
            return
        }
        if isInBackgroundSuspended && UIApplication.shared.applicationState == .active {
            onAppBecameActive()
        }
        refreshLocalNetworkInfoIfNeeded()
        guard hasActiveLanInterface() else {
            dropAllSessionsForNetworkLoss()
            DispatchQueue.main.async { completion?() }
            return
        }

        if Thread.isMainThread {
            self.isManualScanning = true
        } else {
            DispatchQueue.main.sync {
                self.isManualScanning = true
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                DispatchQueue.main.async {
                    self?.isManualScanning = false
                    completion?()
                }
            }
            guard let self = self else { return }

            if self.udpFd < 0 && self.running && !self.isInBackgroundSuspended {
                self.startUdpDiscovery()
                Thread.sleep(forTimeInterval: 0.1)
            }

            let scanStart = Date()
            self.lastDiscoveryBroadcastTime = scanStart

            // 1. 向活跃 TCP 会话发送即时心跳，并连续发送两轮 UDP 探测包（含已配对设备单播）
            self.sessionsLock.lock()
            let activeSnapshot = Array(self.sessions.values)
            self.sessionsLock.unlock()
            for s in activeSnapshot where s.alive {
                if !self.sendFrame(session: s, plain: Data([0x08])) {
                    self.dropDeadSession(s.info.deviceId, reason: "连接已断开")
                }
            }

            self.sendDiscoveryBroadcastOnce()
            Thread.sleep(forTimeInterval: 0.18)
            self.sendDiscoveryBroadcastOnce()

            // 等待局域网设备应答
            Thread.sleep(forTimeInterval: 0.45)

            // 2. 清理本次扫描期间未返回任何应答的旧在线缓存（同步刷新未配对设备与 [在线] 已配对设备状态）
            self.discoveryLock.lock()
            for (devId, entry) in self.discoveryMap where entry.lastSeen < scanStart {
                self.discoveryMap.removeValue(forKey: devId)
            }
            let respondedIds = Set(self.discoveryMap.filter { $0.value.lastSeen >= scanStart }.keys)
            self.discoveryLock.unlock()

            // 3. 仅对建连超过 4 秒且本次扫描期间无任何 UDP/TCP 响应的会话执行快速 TCP 连通性校验，避免干扰刚上线的对端
            let now = Date()
            self.sessionsLock.lock()
            let remainingSessions = Array(self.sessions.values)
            let activeDialing = self.connectingEndpoints
            self.sessionsLock.unlock()
            var aliveSessionIds = Set<String>()
            for s in remainingSessions where s.alive {
                if self.isTransferring {
                    aliveSessionIds.insert(s.info.deviceId)
                    continue
                }
                if s.lastRecv >= scanStart ||
                    respondedIds.contains(s.info.deviceId) ||
                    now.timeIntervalSince(s.connectedAt) < 4.0 ||
                    activeDialing.contains(where: { $0.hasPrefix("\(s.info.ip):") }) {
                    aliveSessionIds.insert(s.info.deviceId)
                    continue
                }
                let probePort = s.info.port > 0 ? s.info.port : Constants.DEFAULT_PORT
                let ifIdx = self.findInterfaceIndexForIp(s.info.ip)
                let probe = self.connectWithTimeout(ip: s.info.ip, port: probePort, timeoutSec: 1, bindWifiIfIndex: ifIdx)
                if probe.fd >= 0 {
                    Darwin.close(probe.fd)
                    aliveSessionIds.insert(s.info.deviceId)
                } else {
                    self.dropDeadSession(s.info.deviceId, reason: "设备已离线")
                }
            }

            // 4. 对未连接且未在本次扫描中回复 UDP 的已配对设备并行执行快速 TCP 端口探测（兼容防火墙屏蔽 UDP 场景）
            let unconnectedSavedPeers = self.getSavedPeersSnapshot().filter { peer in
                !peer.ip.isEmpty &&
                !aliveSessionIds.contains(peer.deviceId) &&
                !respondedIds.contains(peer.deviceId)
            }
            if !unconnectedSavedPeers.isEmpty {
                let probeGroup = DispatchGroup()
                for peer in unconnectedSavedPeers {
                    probeGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { probeGroup.leave() }
                        let probePort = peer.port > 0 ? peer.port : Constants.DEFAULT_PORT
                        let ifIdx = self.findInterfaceIndexForIp(peer.ip)
                        let probe = self.connectWithTimeout(ip: peer.ip, port: probePort, timeoutSec: 1, bindWifiIfIndex: ifIdx)
                        if probe.fd >= 0 {
                            Darwin.close(probe.fd)
                            self.discoveryLock.lock()
                            let prevUdpPort = self.discoveryMap[peer.deviceId]?.udpPort ?? Constants.DISCOVERY_UDP_PORT
                            self.discoveryMap[peer.deviceId] = DiscoveryEntry(
                                device: DiscoveredDevice(deviceId: peer.deviceId, name: peer.name, ip: peer.ip, port: probePort),
                                lastSeen: Date(),
                                udpPort: prevUdpPort
                            )
                            self.discoveryLock.unlock()
                        } else {
                            self.discoveryLock.lock()
                            self.discoveryMap.removeValue(forKey: peer.deviceId)
                            self.discoveryLock.unlock()
                        }
                    }
                }
                _ = probeGroup.wait(timeout: .now() + 1.2)
            }

            self.lastDiscoveryBroadcastTime = Date()
            self.refreshDeviceListsUI()
        }
    }

    private func sendAll(fd: Int32, data: Data) -> Bool {
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func recvAll(fd: Int32, count: Int) -> Data? {
        guard fd >= 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = Darwin.recv(fd, &buf[got], count - got, 0)
            if n <= 0 { return nil }
            got += n
        }
        return Data(buf)
    }

    private func sendAll(session: Session, data: Data) -> Bool {
        if let conn = session.nwConn {
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            conn.send(content: data, completion: .contentProcessed { error in
                ok = (error == nil)
                sem.signal()
            })
            sem.wait()
            return ok
        }
        return sendAll(fd: session.fd, data: data)
    }

    private func recvAll(session: Session, count: Int) -> Data? {
        if let conn = session.nwConn {
            while true {
                session.nwRecvLock.lock()
                if session.nwRecvBuffer.count >= count {
                    let out = Data(session.nwRecvBuffer.prefix(count))
                    session.nwRecvBuffer.removeFirst(count)
                    session.nwRecvLock.unlock()
                    return out
                }
                let needed = count - session.nwRecvBuffer.count
                session.nwRecvLock.unlock()

                let sem = DispatchSemaphore(value: 0)
                var gotData: Data?
                var failed = false
                conn.receive(minimumIncompleteLength: 1, maximumLength: max(needed, 65536)) { content, _, isComplete, error in
                    if let c = content, !c.isEmpty {
                        gotData = c
                    } else if error != nil || isComplete {
                        failed = true
                    }
                    sem.signal()
                }
                sem.wait()
                if failed { return nil }
                if let chunk = gotData {
                    session.nwRecvLock.lock()
                    session.nwRecvBuffer.append(chunk)
                    session.nwRecvLock.unlock()
                } else {
                    return nil
                }
            }
        }
        return recvAll(fd: session.fd, count: count)
    }

    private func sendFrame(session: Session, plain: Data) -> Bool {
        guard let blob = CryptoManager.encrypt(plain) else { return false }
        var hdr = Data()
        hdr.append(UInt8((Constants.FRAME_MAGIC >> 8) & 0xFF))
        hdr.append(UInt8(Constants.FRAME_MAGIC & 0xFF))
        let len = UInt32(blob.count)
        hdr.append(UInt8((len >> 24) & 0xFF))
        hdr.append(UInt8((len >> 16) & 0xFF))
        hdr.append(UInt8((len >> 8) & 0xFF))
        hdr.append(UInt8(len & 0xFF))

        session.sendLock.lock()
        defer { session.sendLock.unlock() }
        guard session.alive else { return false }
        let ok = sendAll(session: session, data: hdr) && sendAll(session: session, data: blob)
        if ok { session.lastSend = Date() }
        return ok
    }

    private func recvFrame(session: Session) -> Data? {
        guard let hdr = recvAll(session: session, count: 6) else { return nil }
        let magic = (UInt16(hdr[0]) << 8) | UInt16(hdr[1])
        let len = (UInt32(hdr[2]) << 24) | (UInt32(hdr[3]) << 16) | (UInt32(hdr[4]) << 8) | UInt32(hdr[5])
        guard magic == Constants.FRAME_MAGIC, len > 0, len <= Constants.MAX_FRAME_SIZE,
              let blob = recvAll(session: session, count: Int(len)) else { return nil }
        return CryptoManager.decrypt(blob)
    }

    private func resolveSavedFileFullPath(savedName: String, locationLabel: String) -> String {
        let docsUrl = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let docsFile = docsUrl.appendingPathComponent(savedName)
        if FileManager.default.fileExists(atPath: docsFile.path) {
            return docsFile.path
        }
        return "\(locationLabel)/\(savedName)"
    }

    private func handleSocket(fd: Int32, nwConn: NWConnection? = nil, remoteIp: String, isOutbound: Bool, expectedCode: String, isFreshPair: Bool = false) {
        if fd >= 0 {
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        }
        let session = Session(fd: fd, info: PeerInfo(deviceId: "", name: "", ip: remoteIp, port: 0, pairCode: ""), nwConn: nwConn)

        if isOutbound {
            let isReconnect = !isFreshPair && savedPeers.contains(where: { $0.ip == remoteIp })
            let localPort = self.listenPort
            let idB = Data(identity.deviceId.utf8)
            let nmB = Data(deviceName.utf8)
            let cdB = Data(expectedCode.utf8)
            let ownB = Data(identity.pairCode.utf8)
            var req = Data([0x01, UInt8(idB.count)])
            req.append(idB)
            req.append(UInt8(nmB.count)); req.append(nmB)
            req.append(UInt8((localPort >> 8) & 0xFF))
            req.append(UInt8(localPort & 0xFF))
            req.append(UInt8(cdB.count)); req.append(cdB)
            req.append(UInt8(ownB.count)); req.append(ownB)
            req.append(isReconnect ? 0x01 : 0x00)

            guard sendFrame(session: session, plain: req),
                  let ack = recvFrame(session: session), ack.count >= 6, ack[0] == 0x02 else {
                closeSessionTransport(session)
                log("握手失败：密钥不匹配")
                DispatchQueue.main.async {
                    self.peerConnectFailedTick += 1
                }
                return
            }
            let status = ack[1]
            var pos = 2
            let idLen = Int(ack[pos]); pos += 1
            let pId = String(data: ack.subdata(in: pos..<(pos + idLen)), encoding: .utf8) ?? ""; pos += idLen
            let nmLen = Int(ack[pos]); pos += 1
            let pNm = String(data: ack.subdata(in: pos..<(pos + nmLen)), encoding: .utf8) ?? ""; pos += nmLen
            let pPort = (UInt16(ack[pos]) << 8) | UInt16(ack[pos + 1]); pos += 2

            if status == 0x02 {
                closeSessionTransport(session)
                invalidateStalePairingFromRemote(deviceId: pId, deviceName: pNm)
                return
            }
            guard status == 0x00 else {
                closeSessionTransport(session)
                log("配对失败：6位配对码错误")
                DispatchQueue.main.async {
                    self.peerConnectFailedTick += 1
                }
                return
            }

            var storedCode = expectedCode
            if storedCode.isEmpty && pos < ack.count {
                let ownLen = Int(ack[pos]); pos += 1
                if pos + ownLen <= ack.count {
                    storedCode = String(data: ack.subdata(in: pos..<(pos + ownLen)), encoding: .utf8) ?? ""
                }
            }

            clearPeerUnpaired(pId)
            session.info = PeerInfo(deviceId: pId, name: pNm, ip: remoteIp, port: pPort, pairCode: storedCode, connected: true, onlineInLan: true)
        } else {
            guard let req = recvFrame(session: session), req.count >= 6, req[0] == 0x01 else {
                closeSessionTransport(session)
                return
            }
            var pos = 1
            let idLen = Int(req[pos]); pos += 1
            let pId = String(data: req.subdata(in: pos..<(pos + idLen)), encoding: .utf8) ?? ""; pos += idLen
            let nmLen = Int(req[pos]); pos += 1
            let pNm = String(data: req.subdata(in: pos..<(pos + nmLen)), encoding: .utf8) ?? ""; pos += nmLen
            let pPort = (UInt16(req[pos]) << 8) | UInt16(req[pos + 1]); pos += 2
            let cdLen = Int(req[pos]); pos += 1
            let recvCode = String(data: req.subdata(in: pos..<(pos + cdLen)), encoding: .utf8) ?? ""; pos += cdLen
            var peerOwnCode = ""
            if pos < req.count {
                let ownLen = Int(req[pos]); pos += 1
                if pos + ownLen <= req.count {
                    peerOwnCode = String(data: req.subdata(in: pos..<(pos + ownLen)), encoding: .utf8) ?? ""
                    pos += ownLen
                }
            }
            let peerMode: UInt8 = (pos < req.count) ? req[pos] : 0x01

            func sendAck(_ st: UInt8) {
                let localPort = self.listenPort
                let idB = Data(identity.deviceId.utf8)
                let nmB = Data(deviceName.utf8)
                let ownB = Data(identity.pairCode.utf8)
                var ack = Data([0x02, st, UInt8(idB.count)])
                ack.append(idB)
                ack.append(UInt8(nmB.count)); ack.append(nmB)
                ack.append(UInt8((localPort >> 8) & 0xFF))
                ack.append(UInt8(localPort & 0xFF))
                ack.append(UInt8(ownB.count)); ack.append(ownB)
                _ = sendFrame(session: session, plain: ack)
            }

            if peerMode == 0x02 {
                let saved = savedPeers.first { $0.deviceId == pId }
                if saved != nil {
                    sendAck(0x00)
                    if let nextPkt = recvFrame(session: session), !nextPkt.isEmpty, nextPkt[0] == 0x0A {
                        if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == pId {
                            UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
                        }
                        DispatchQueue.main.async {
                            self.savedPeers.removeAll { $0.deviceId == pId }
                            self.persistSavedPeers(self.savedPeers)
                            self.refreshDeviceListsUI()
                        }
                        log("对方已解除配对：\(pNm)")
                    }
                } else {
                    sendAck(0x03)
                }
                closeSessionTransport(session)
                return
            }

            let wasUnpaired = unpairedPeerIds.contains(pId)
            let isPairedLocally = getPairedDeviceIdsSnapshot().contains(pId) && !wasUnpaired
            var ackStatus: UInt8 = 0x00
            if peerMode == 0x01 {
                // 重连模式必须双方均保留有有效配对记录，否则拒绝连接并通知对端作废旧配对信息
                if !isPairedLocally {
                    ackStatus = 0x02
                    if wasUnpaired { clearPeerUnpaired(pId) }
                }
            } else {
                // 首次配对模式（peerMode == 0x00）必须核验本机当前 6 位配对码
                if recvCode != identity.pairCode {
                    ackStatus = 0x01
                } else if wasUnpaired {
                    clearPeerUnpaired(pId)
                }
            }

            sendAck(ackStatus)

            guard ackStatus == 0x00 else {
                closeSessionTransport(session)
                if ackStatus == 0x01 {
                    log("拒绝了来自 \(remoteIp) 的未授权连接（配对码错误）")
                } else if ackStatus == 0x02 {
                    log("拒绝了来自 \(remoteIp) 的重连请求（本机无有效配对记录）")
                }
                return
            }
            let saved = savedPeers.first { $0.deviceId == pId }
            let storedCode = !peerOwnCode.isEmpty ? peerOwnCode : (saved?.pairCode ?? "")
            session.info = PeerInfo(deviceId: pId, name: pNm, ip: remoteIp, port: pPort, pairCode: storedCode, connected: true, onlineInLan: true)
        }

        // 记录最近成功连接的设备 ID，用于后台切回前台时自动重连
        UserDefaults.standard.set(session.info.deviceId, forKey: lastActivePeerIdKey)
        let handshakeDoneAt = Date()
        session.lastRecv = handshakeDoneAt
        session.lastSend = handshakeDoneAt

        sessionsLock.lock()
        if let old = sessions[session.info.deviceId] {
            old.superseded = true
            closeSessionTransport(old)
        }
        sessions[session.info.deviceId] = session
        sessionsLock.unlock()

        discoveryLock.lock()
        let prevUdpPort = discoveryMap[session.info.deviceId]?.udpPort ?? Constants.DISCOVERY_UDP_PORT
        discoveryMap[session.info.deviceId] = DiscoveryEntry(
            device: DiscoveredDevice(deviceId: session.info.deviceId, name: session.info.name, ip: remoteIp, port: session.info.port),
            lastSeen: Date(),
            udpPort: prevUdpPort
        )
        discoveryLock.unlock()

        upsertSavedPeerTop(session.info)
        DispatchQueue.main.async {
            self.peerConnectedTick += 1
        }
        triggerHaptic()
        log("已连接设备：\(session.info.name) (\(remoteIp))")

        var peerGracefulDisconnect = false
        var peerUnpaired = false

        while running && session.alive {
            guard let pkt = recvFrame(session: session) else { break }
            let nowDate = Date()
            session.lastRecv = nowDate
            discoveryLock.lock()
            let curUdpPort = discoveryMap[session.info.deviceId]?.udpPort ?? Constants.DISCOVERY_UDP_PORT
            discoveryMap[session.info.deviceId] = DiscoveryEntry(
                device: DiscoveredDevice(deviceId: session.info.deviceId, name: session.info.name, ip: session.info.ip, port: session.info.port),
                lastSeen: nowDate,
                udpPort: curUdpPort
            )
            discoveryLock.unlock()
            guard !pkt.isEmpty else { continue }
            let cmd = pkt[0]

            if cmd == 0x08 {
                continue
            } else if cmd == 0x09 {
                // 对方主动点击了“断开”，清除本机的自动重连标记
                peerGracefulDisconnect = true
                if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == session.info.deviceId {
                    UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
                }
                break
            } else if cmd == 0x0A {
                peerUnpaired = true
                if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == session.info.deviceId {
                    UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
                }
                DispatchQueue.main.async {
                    self.savedPeers.removeAll { $0.deviceId == session.info.deviceId }
                    self.persistSavedPeers(self.savedPeers)
                    self.refreshDeviceListsUI()
                }
                break
            } else if cmd == 0x03, pkt.count >= 5 {
                let len = Int((UInt32(pkt[1]) << 24) | (UInt32(pkt[2]) << 16) | (UInt32(pkt[3]) << 8) | UInt32(pkt[4]))
                if 5 + len <= pkt.count, let text = String(data: pkt.subdata(in: 5..<(5 + len)), encoding: .utf8) {
                    DispatchQueue.main.async {
                        self.lastClipboardText = text
                        UIPasteboard.general.string = text
                    }
                    HistoryDatabase.shared.recordClipboard(
                        direction: .receive,
                        peerName: session.info.name,
                        peerIp: session.info.ip,
                        text: text
                    )
                    triggerHaptic()
                    wakeScreenOnceOnReceive()
                    log("已接收来自 \(session.info.name) 的剪贴板（\(text.count) 字符）")
                }
            } else if cmd == 0x04, pkt.count >= 21 {
                session.recvLock.lock()
                session.abortedRecvTaskId = 0
                try? session.fileHandle?.close()
                session.fileHandle = nil
                if let oldTmp = session.tempFileUrl {
                    try? FileManager.default.removeItem(at: oldTmp)
                    session.tempFileUrl = nil
                }
                session.savedFileName = ""
                session.recvTaskId = readU64BE(pkt, 1)
                let fileCount = readU32BE(pkt, 9)
                session.recvTotal = readU64BE(pkt, 13)
                session.recvDone = 0
                session.recvFileIdx = UInt32.max
                session.recvLock.unlock()
                wakeScreenOnceOnReceive()
                log("正在接收 \(session.info.ip) 发送的 \(fileCount) 个文件 ...")
            } else if cmd == 0x05, pkt.count >= 31 {
                let taskId = readU64BE(pkt, 1)
                let fileIdx = UInt32(readU32BE(pkt, 9))
                let nameLen = Int((UInt16(pkt[13]) << 8) | UInt16(pkt[14]))
                guard 15 + nameLen + 16 <= pkt.count else { continue }
                let rawName = String(data: pkt.subdata(in: 15..<(15 + nameLen)), encoding: .utf8) ?? "received.bin"
                let baseName = (rawName as NSString).lastPathComponent
                let chunk = pkt.subdata(in: (15 + nameLen + 16)..<pkt.count)

                session.recvLock.lock()
                if (taskId != 0 && taskId == session.abortedRecvTaskId) ||
                    session.recvTaskId == 0 || taskId != session.recvTaskId {
                    session.recvLock.unlock()
                    continue
                }
                if fileIdx != session.recvFileIdx || session.fileHandle == nil {
                    if let oldFh = session.fileHandle {
                        try? oldFh.synchronize()
                        try? oldFh.close()
                        session.fileHandle = nil
                        if let tmpUrl = session.tempFileUrl {
                            let orig = session.savedFileName.isEmpty ? "received.bin" : session.savedFileName
                            let savedSz = (try? FileManager.default.attributesOfItem(atPath: tmpUrl.path)[.size] as? UInt64) ?? 0
                            if let saved = StorageManager.shared.commitReceivedFile(
                                fromTempUrl: tmpUrl,
                                originalName: orig,
                                onLog: { [weak self] msg in self?.log(msg) }
                            ) {
                                let fullPath = self.resolveSavedFileFullPath(savedName: saved.savedName, locationLabel: saved.locationLabel)
                                HistoryDatabase.shared.recordFile(
                                    direction: .receive,
                                    peerName: session.info.name,
                                    peerIp: session.info.ip,
                                    filePath: fullPath,
                                    byteSize: savedSz
                                )
                                log("文件已保存至「文件」（\(saved.locationLabel)）：\(saved.savedName)")
                            }
                            session.tempFileUrl = nil
                        }
                    }
                    session.recvFileIdx = fileIdx
                    session.savedFileName = baseName
                    let tmpUrl = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(UUID().uuidString).mfiles_part_tmp")
                    try? FileManager.default.removeItem(at: tmpUrl)
                    session.tempFileUrl = tmpUrl
                    FileManager.default.createFile(atPath: tmpUrl.path, contents: nil)
                    session.fileHandle = try? FileHandle(forWritingTo: tmpUrl)
                }
                if !chunk.isEmpty {
                    session.fileHandle?.write(chunk)
                }
                session.recvDone += UInt64(chunk.count)
                let pct = session.recvTotal > 0 ? Double(session.recvDone) / Double(session.recvTotal) : 1.0
                let curName = session.savedFileName
                session.recvLock.unlock()

                DispatchQueue.main.async {
                    self.progressGen &+= 1
                    self.isProgressFinishing = false
                    self.isTransferring = true
                    self.progressLabel = "正在接收：\(curName)"
                    self.progressValue = pct
                }
            } else if cmd == 0x06 {
                let pktTaskId = pkt.count >= 9 ? readU64BE(pkt, 1) : 0
                session.recvLock.lock()
                if (pktTaskId != 0 && pktTaskId == session.abortedRecvTaskId) || session.recvTaskId == 0 {
                    session.recvLock.unlock()
                    continue
                }
                try? session.fileHandle?.synchronize()
                try? session.fileHandle?.close()
                session.fileHandle = nil
                let fallbackName = session.savedFileName
                session.savedFileName = ""
                session.recvFileIdx = UInt32.max
                session.recvTaskId = 0
                var committedInfo: (savedName: String, locationLabel: String)?
                var committedSize: UInt64 = 0
                if let tmpUrl = session.tempFileUrl {
                    let orig = fallbackName.isEmpty ? "received.bin" : fallbackName
                    committedSize = (try? FileManager.default.attributesOfItem(atPath: tmpUrl.path)[.size] as? UInt64) ?? 0
                    committedInfo = StorageManager.shared.commitReceivedFile(
                        fromTempUrl: tmpUrl,
                        originalName: orig,
                        onLog: { [weak self] msg in self?.log(msg) }
                    )
                    session.tempFileUrl = nil
                }
                session.recvLock.unlock()
                finishTransferProgressWithFullBar()
                triggerHaptic()
                wakeScreenOnceOnReceive()
                if let info = committedInfo {
                    let fullPath = self.resolveSavedFileFullPath(savedName: info.savedName, locationLabel: info.locationLabel)
                    HistoryDatabase.shared.recordFile(
                        direction: .receive,
                        peerName: session.info.name,
                        peerIp: session.info.ip,
                        filePath: fullPath,
                        byteSize: committedSize
                    )
                    log("文件已保存至「文件」（\(info.locationLabel)）：\(info.savedName)")
                }
            } else if cmd == 0x07 {
                let pktTaskId = pkt.count >= 9 ? readU64BE(pkt, 1) : 0
                sendAbortLock.lock()
                let curSendId = activeSendTaskId
                let isOurSend = (curSendId != 0 && (pktTaskId == curSendId || pktTaskId == 0))
                var allTargetsAborted = false
                if isOurSend {
                    abortedSendTargetIds.insert(session.info.deviceId)
                    allTargetsAborted = activeSendTargetIds.isSubset(of: abortedSendTargetIds)
                    if allTargetsAborted {
                        peerAbortedSend = true
                    }
                }
                sendAbortLock.unlock()

                if isOurSend {
                    if allTargetsAborted {
                        abortRequested = true
                    } else {
                        log("\(session.info.name) 中止了接收")
                    }
                } else {
                    session.recvLock.lock()
                    let alreadyAborted = (pktTaskId != 0 && pktTaskId == session.abortedRecvTaskId)
                    if !alreadyAborted {
                        if pktTaskId != 0 {
                            session.abortedRecvTaskId = pktTaskId
                        }
                        try? session.fileHandle?.close()
                        session.fileHandle = nil
                        if let tmpUrl = session.tempFileUrl {
                            try? FileManager.default.removeItem(at: tmpUrl)
                            session.tempFileUrl = nil
                        }
                        session.savedFileName = ""
                        session.recvFileIdx = UInt32.max
                        session.recvTaskId = 0
                    }
                    session.recvLock.unlock()
                    if !alreadyAborted {
                        DispatchQueue.main.async {
                            self.progressGen &+= 1
                            self.isProgressFinishing = false
                            self.isTransferring = false
                            if UIApplication.shared.applicationState == .background {
                                self.performBackgroundSuspend()
                            }
                        }
                        log("对方中止了文件传输")
                    }
                }
            }
        }

        var wasActive = false
        sessionsLock.lock()
        if sessions[session.info.deviceId] === session {
            sessions.removeValue(forKey: session.info.deviceId)
            wasActive = true
        }
        let isLocalGraceful = session.localGracefulDisconnect
        let isSuperseded = session.superseded
        sessionsLock.unlock()
   
        session.recvLock.lock()
        let hadIncompleteRecv = (session.recvTaskId != 0 || session.fileHandle != nil || session.tempFileUrl != nil)
        try? session.fileHandle?.close()
        session.fileHandle = nil
        if let leftoverTmp = session.tempFileUrl {
            try? FileManager.default.removeItem(at: leftoverTmp)
            session.tempFileUrl = nil
        }
        session.recvTaskId = 0
        session.recvLock.unlock()
   
        if hadIncompleteRecv {
            DispatchQueue.main.async {
                self.progressGen &+= 1
                self.isProgressFinishing = false
                self.isTransferring = false
                if UIApplication.shared.applicationState == .background {
                    self.performBackgroundSuspend()
                }
            }
        }
   
        closeSessionTransport(session)
        if isSuperseded {
            return
        }

        // 若非主动断开且连接建立后不足 10 秒即被动断开（例如对端 iOS 锁屏挂起），启用指数退避冷却防止循环闪断
        let devId = session.info.deviceId
        if !devId.isEmpty {
            let aliveDuration = Date().timeIntervalSince(session.connectedAt)
            sessionsLock.lock()
            if isLocalGraceful || peerGracefulDisconnect || peerUnpaired || aliveDuration >= 10.0 {
                shortDisconnectStreak[devId] = 0
                autoReconnectCooldownUntil.removeValue(forKey: devId)
            } else if wasActive {
                let streak = min((shortDisconnectStreak[devId] ?? 0) + 1, 4)
                shortDisconnectStreak[devId] = streak
                let backoffSec = min(60.0, 15.0 * Double(streak))
                autoReconnectCooldownUntil[devId] = Date().addingTimeInterval(backoffSec)
            }
            sessionsLock.unlock()
        }
   
        discoveryLock.lock()
        let isGraceful = (peerGracefulDisconnect || isLocalGraceful) && !peerUnpaired
        if isGraceful {
            let lastUdpPort = discoveryMap[session.info.deviceId]?.udpPort ?? Constants.DISCOVERY_UDP_PORT
            discoveryMap[session.info.deviceId] = DiscoveryEntry(
                device: DiscoveredDevice(deviceId: session.info.deviceId, name: session.info.name, ip: session.info.ip, port: session.info.port),
                lastSeen: Date(),
                udpPort: lastUdpPort
            )
        } else {
            discoveryMap.removeValue(forKey: session.info.deviceId)
        }
        discoveryLock.unlock()
   
        if wasActive && !isLocalGraceful {
            if peerUnpaired {
                log("对方已解除配对：\(session.info.name)")
            } else {
                log("\(peerGracefulDisconnect ? "对方已主动断开连接" : "设备已断开")：\(session.info.name)")
            }
        }
        refreshDeviceListsUI()
    }

    private func uniqueSaveUrl(baseName: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        var clean = baseName.isEmpty ? "received.bin" : baseName
        // iOS 「文件」 会自动隐藏以 "." 开头的文件导致无法查看或删除，自动转为 "_." 前缀
        if clean.hasPrefix(".") {
            let trimmed = String(clean.drop(while: { $0 == "." }))
            clean = trimmed.isEmpty ? "dotfile.bin" : "_.\(trimmed)"
            log("已自动将隐藏文件“\(baseName)”重命名为“\(clean)”以便在「文件」中查看")
        }
        var url = docs.appendingPathComponent(clean)
        var idx = 1
        while FileManager.default.fileExists(atPath: url.path) {
            let stem = (clean as NSString).deletingPathExtension
            let ext = (clean as NSString).pathExtension
            let next = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            url = docs.appendingPathComponent(next)
            idx += 1
        }
        return url
    }

    func connectedPeers() -> [PeerInfo] {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return sessions.values.filter { $0.alive }.map { $0.info }
    }

    func sendClipboard(text: String, targetIds: [String]) {
        guard !text.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let bytes = Data(text.utf8)
            var pkt = Data([0x03])
            let len = UInt32(bytes.count)
            pkt.append(UInt8((len >> 24) & 0xFF)); pkt.append(UInt8((len >> 16) & 0xFF))
            pkt.append(UInt8((len >> 8) & 0xFF)); pkt.append(UInt8(len & 0xFF))
            pkt.append(bytes)

            self.sessionsLock.lock()
            let targets = targetIds.compactMap { self.sessions[$0] }
            self.sessionsLock.unlock()
            var anySent = false
            for t in targets {
                if self.sendFrame(session: t, plain: pkt) {
                    anySent = true
                    HistoryDatabase.shared.recordClipboard(
                        direction: .send,
                        peerName: t.info.name,
                        peerIp: t.info.ip,
                        text: text
                    )
                    self.log("已发送剪贴板至 \(t.info.name)")
                }
            }
            if anySent {
                self.triggerHaptic()
            }
        }
    }

    func sendFiles(urls: [URL], targetIds: [String]) {
        guard !urls.isEmpty, !targetIds.isEmpty else { return }
        abortRequested = false
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                StorageManager.shared.cleanupTempFileUrls(urls)
            }
            self.sessionsLock.lock()
            let targets = targetIds.compactMap { self.sessions[$0] }.filter { $0.alive }
            self.sessionsLock.unlock()
            guard !targets.isEmpty else { return }

            var totalBytes: UInt64 = 0
            for u in urls {
                let sz = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? UInt64) ?? 0
                totalBytes += sz
            }
            let taskId = UInt64(Date().timeIntervalSince1970 * 1000)

            self.sendAbortLock.lock()
            self.activeSendTaskId = taskId
            self.activeSendTargetIds = Set(targets.map { $0.info.deviceId })
            self.abortedSendTargetIds.removeAll()
            self.peerAbortedSend = false
            self.sendAbortLock.unlock()

            let targetLabel = targets.count == 1 ? targets[0].info.ip : "\(targets.count) 台设备"
            self.log("开始向 \(targetLabel) 发送 \(urls.count) 个文件")

            var beginPkt = Data([0x04])
            self.appendU64BE(&beginPkt, taskId)
            self.appendU32BE(&beginPkt, UInt32(urls.count))
            self.appendU64BE(&beginPkt, totalBytes)
            var anyBeginSent = false
            for t in targets {
                if self.sendFrame(session: t, plain: beginPkt) {
                    anyBeginSent = true
                }
            }

            var sentBytes: UInt64 = 0
            var sendFailed = !anyBeginSent
            for (idx, u) in urls.enumerated() {
                if self.abortRequested || sendFailed { break }
                guard let fh = try? FileHandle(forReadingFrom: u) else {
                    self.log("无法读取文件（已跳过）：\(u.lastPathComponent)")
                    continue
                }
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? UInt64) ?? 0
                let nameBytes = Data(u.lastPathComponent.utf8)
                var offset: UInt64 = 0
                var fileOk = true

                while !self.abortRequested {
                    let chunk: Data
                    do {
                        chunk = (try fh.read(upToCount: Constants.FILE_CHUNK_SIZE)) ?? Data()
                    } catch {
                        fileOk = false
                        self.log("读取文件失败（已跳过）：\(u.lastPathComponent)")
                        break
                    }

                    var pkt = Data([0x05])
                    self.appendU64BE(&pkt, taskId)
                    self.appendU32BE(&pkt, UInt32(idx))
                    pkt.append(UInt8((nameBytes.count >> 8) & 0xFF))
                    pkt.append(UInt8(nameBytes.count & 0xFF))
                    pkt.append(nameBytes)
                    self.appendU64BE(&pkt, fileSize)
                    self.appendU64BE(&pkt, offset)
                    pkt.append(chunk)

                    var anySent = false
                    for t in targets {
                        self.sendAbortLock.lock()
                        let skipped = self.abortedSendTargetIds.contains(t.info.deviceId)
                        self.sendAbortLock.unlock()
                        if !skipped && self.sendFrame(session: t, plain: pkt) { anySent = true }
                    }
                    if !anySent {
                        fileOk = false
                        sendFailed = true
                        break
                    }
                    offset += UInt64(chunk.count)
                    sentBytes += UInt64(chunk.count)

                    let pct = totalBytes > 0 ? Double(sentBytes) / Double(totalBytes) : 1.0
                    DispatchQueue.main.async {
                        guard !self.abortRequested else { return }
                        self.progressGen &+= 1
                        self.isProgressFinishing = false
                        self.isTransferring = true
                        self.progressLabel = "正在发送：\(u.lastPathComponent)"
                        self.progressValue = pct
                    }
                    if chunk.isEmpty { break }
                }
                try? fh.close()
                if fileOk && !self.abortRequested && !sendFailed {
                    for t in targets {
                        self.sendAbortLock.lock()
                        let skipped = self.abortedSendTargetIds.contains(t.info.deviceId)
                        self.sendAbortLock.unlock()
                        if !skipped {
                            HistoryDatabase.shared.recordFile(
                                direction: .send,
                                peerName: t.info.name,
                                peerIp: t.info.ip,
                                filePath: u.path,
                                byteSize: fileSize
                            )
                        }
                    }
                    self.log("已发送文件：\(u.lastPathComponent)")
                }
            }

            if !sendFailed {
                var endPkt = Data([self.abortRequested ? 0x07 : 0x06])
                self.appendU64BE(&endPkt, taskId)
                for t in targets {
                    self.sendAbortLock.lock()
                    let skipped = self.abortedSendTargetIds.contains(t.info.deviceId)
                    self.sendAbortLock.unlock()
                    if !skipped {
                        _ = self.sendFrame(session: t, plain: endPkt)
                    }
                }
            }

            self.sendAbortLock.lock()
            let wasPeerAborted = self.peerAbortedSend
            self.activeSendTaskId = 0
            self.activeSendTargetIds.removeAll()
            self.abortedSendTargetIds.removeAll()
            self.sendAbortLock.unlock()

            if !self.abortRequested && !sendFailed {
                self.finishTransferProgressWithFullBar()
            } else {
                DispatchQueue.main.async {
                    self.progressGen &+= 1
                    self.isProgressFinishing = false
                    self.isTransferring = false
                    if UIApplication.shared.applicationState == .background {
                        self.performBackgroundSuspend()
                    }
                }
            }

            if !self.abortRequested && !sendFailed {
                self.triggerHaptic()
            }
            if self.abortRequested {
                self.log(wasPeerAborted ? "对方中止了文件传输" : "已中止发送")
            } else if sendFailed {
                self.log("发送中断：目标设备已断开连接")
            } else {
                self.log("文件发送完成（共 \(urls.count) 个）")
            }
        }
    }

    private func finishTransferProgressWithFullBar() {
        DispatchQueue.main.async {
            self.progressGen &+= 1
            let gen = self.progressGen
            self.isTransferring = true
            self.isProgressFinishing = true
            self.progressValue = 1.0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard self.progressGen == gen else { return }
                self.isProgressFinishing = false
                self.isTransferring = false
                if UIApplication.shared.applicationState == .background {
                    self.performBackgroundSuspend()
                }
            }
        }
    }

    func abortTransfer() {
        abortRequested = true

        sessionsLock.lock()
        let allSessions = Array(sessions.values)
        sessionsLock.unlock()

        var abortedRecvs: [(Session, UInt64)] = []
        for s in allSessions {
            s.recvLock.lock()
            if s.recvTaskId != 0 || s.fileHandle != nil || s.tempFileUrl != nil {
                let tid = s.recvTaskId
                if tid != 0 {
                    s.abortedRecvTaskId = tid
                }
                s.recvTaskId = 0
                try? s.fileHandle?.close()
                s.fileHandle = nil
                if let tmpUrl = s.tempFileUrl {
                    try? FileManager.default.removeItem(at: tmpUrl)
                    s.tempFileUrl = nil
                }
                s.savedFileName = ""
                s.recvFileIdx = UInt32.max
                abortedRecvs.append((s, tid))
            }
            s.recvLock.unlock()
        }

        if !abortedRecvs.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                for (s, tid) in abortedRecvs {
                    var pkt = Data([0x07])
                    self.appendU64BE(&pkt, tid)
                    _ = self.sendFrame(session: s, plain: pkt)
                }
            }
            log("已中止文件接收")
        }

        DispatchQueue.main.async {
            self.progressGen &+= 1
            self.isProgressFinishing = false
            self.isTransferring = false
            if UIApplication.shared.applicationState == .background {
                self.performBackgroundSuspend()
            }
        }
    }

    private struct RankedIPv4Endpoint {
        let ip: String
        let priority: Int
        let isHotspot: Bool
    }

    private func collectRankedIPv4Endpoints() -> [RankedIPv4Endpoint] {
        var bestByIp: [String: RankedIPv4Endpoint] = [:]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = Int32(ptr.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                      let sa = ptr.pointee.ifa_addr,
                      sa.pointee.sa_family == UInt8(AF_INET) else { continue }

                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    sa,
                    socklen_t(sa.pointee.sa_len),
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                guard res == 0 else { continue }
                let ipStr = String(cString: host)
                if ipStr.isEmpty || ipStr.hasPrefix("127.") || ipStr.hasPrefix("169.254.") { continue }

                let ifName = String(cString: ptr.pointee.ifa_name).lowercased()
                // 跳过 AWDL / 点对点 / VPN 隧道接口
                if ifName.hasPrefix("awdl") || ifName.hasPrefix("llw") || ifName.hasPrefix("p2p") ||
                   ifName.hasPrefix("utun") || ifName.hasPrefix("ipsec") || ifName.hasPrefix("ppp") {
                    continue
                }

                // Darwin/XNU 个人热点固定使用 bridge*（如 bridge100）虚拟网桥
                let hotspot = ifName.hasPrefix("bridge")
                let priority: Int
                if hotspot {
                    priority = 10
                } else if ifName == "en0" {
                    priority = 0 // Wi-Fi 主网卡最高优先级
                } else if ifName.hasPrefix("en") {
                    priority = 1 // 有线以太网 / 外接网卡
                } else if ifName.hasPrefix("pdp_ip") {
                    priority = 2 // 蜂窝移动数据次之
                } else {
                    priority = 3
                }

                let candidate = RankedIPv4Endpoint(ip: ipStr, priority: priority, isHotspot: hotspot)
                if let existing = bestByIp[ipStr] {
                    if candidate.priority < existing.priority {
                        bestByIp[ipStr] = candidate
                    }
                } else {
                    bestByIp[ipStr] = candidate
                }
            }
            freeifaddrs(ifaddr)
        }

        return bestByIp.values.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.ip < $1.ip
        }
    }

    func getLocalIPAddresses() -> [String] {
        return collectRankedIPv4Endpoints().map { $0.ip }
    }

    func getPrimaryQrIPv4Address() -> String {
        return collectRankedIPv4Endpoints().first(where: { !$0.isHotspot })?.ip ?? "127.0.0.1"
    }

    /// 检测当前是否存在可用的本地局域网/Wi-Fi IPv4 接口（纯数据流量或断网时返回 false）
    func hasActiveLanInterface() -> Bool {
        return collectRankedIPv4Endpoints().contains { $0.priority <= 1 || $0.isHotspot }
    }

    func refreshLocalNetworkInfoIfNeeded() {
        let ips = getLocalIPAddresses()
        let joined = ips.isEmpty ? "未连接 Wi-Fi" : ips.joined(separator: " / ")
        let primaryIp = getPrimaryQrIPv4Address()
        let currentName = deviceName
        let port = listenPort
        let key = "\(primaryIp):\(port):\(currentName)"

        DispatchQueue.main.async {
            if self.localIpDisplay != joined {
                self.localIpDisplay = joined
            }
            if self.cachedQrKey != key || self.cachedQrImage == nil {
                self.cachedQrKey = key
                self.cachedQrImage = self.generateEncryptedQrImage(ip: primaryIp, port: port, name: currentName)
            }
        }
    }

    private func generateEncryptedQrImage(ip: String, port: UInt16, name: String) -> UIImage? {
        var shortName = name
        while shortName.utf8.count > 16 {
            shortName.removeLast()
        }

        var plain = Data("MFQR".utf8)
        var addr4 = in_addr()
        if inet_pton(AF_INET, ip, &addr4) == 1 {
            plain.append(0x02)
            withUnsafeBytes(of: &addr4.s_addr) { plain.append(contentsOf: $0) }
        } else {
            plain.append(0x01)
            let ipB = Data(ip.utf8)
            plain.append(UInt8(ipB.count)); plain.append(ipB)
        }
        let cdB = Data(identity.pairCode.utf8)
        let nmB = Data(shortName.utf8)
        plain.append(UInt8((port >> 8) & 0xFF))
        plain.append(UInt8(port & 0xFF))
        plain.append(UInt8(cdB.count)); plain.append(cdB)
        plain.append(UInt8(nmB.count)); plain.append(nmB)

        guard let cipher = CryptoManager.encrypt(plain) else { return nil }
        let payload = "MF2:" + cipher.base64EncodedString()

        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let size: CGFloat = 320
        let scale = size / output.extent.size.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ctx = CIContext(options: [.useSoftwareRenderer: true])
        guard let cgImg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        let baseQr = UIImage(cgImage: cgImg)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return renderer.image { _ in
            baseQr.draw(in: CGRect(x: 0, y: 0, width: size, height: size))
            if let appIcon = loadAppIconImage() {
                let iconSize = size * 0.18
                let pad: CGFloat = 4
                let box = CGRect(
                    x: (size - iconSize - pad * 2) / 2,
                    y: (size - iconSize - pad * 2) / 2,
                    width: iconSize + pad * 2,
                    height: iconSize + pad * 2
                )
                UIColor.white.setFill()
                UIBezierPath(roundedRect: box, cornerRadius: 6).fill()
                appIcon.draw(in: box.insetBy(dx: pad, dy: pad))
            }
        }
    }
   
    private func loadAppIconImage() -> UIImage? {
        if let customLogo = UIImage(named: "QrLogo") {
            return customLogo
        }
        var rawIcon: UIImage?
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last {
            rawIcon = UIImage(named: last)
        }
        if rawIcon == nil {
            rawIcon = UIImage(named: "AppIcon")
        }
        guard let icon = rawIcon else { return nil }
        let renderer = UIGraphicsImageRenderer(size: icon.size)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: icon.size)
            UIBezierPath(roundedRect: rect, cornerRadius: icon.size.width * 0.225).addClip()
            icon.draw(in: rect)
        }
    }
   
    func decodeEncryptedQrPayload(_ raw: String) -> (ip: String, port: UInt16, pairCode: String, name: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let b64: String
        if trimmed.hasPrefix("MF2:") {
            b64 = String(trimmed.dropFirst(4))
        } else if trimmed.hasPrefix("MFILES1:") {
            b64 = String(trimmed.dropFirst(8))
        } else {
            return nil
        }

        guard let cipher = Data(base64Encoded: b64),
              let plain = CryptoManager.decrypt(cipher),
              plain.count >= 12,
              plain[0] == 0x4D, plain[1] == 0x46, plain[2] == 0x51, plain[3] == 0x52 else {
            return nil
        }

        let ver = plain[4]
        var pos = 5
        var ip = ""
        if ver == 0x02 {
            guard pos + 4 <= plain.count else { return nil }
            var addr4 = in_addr()
            _ = withUnsafeMutableBytes(of: &addr4.s_addr) { dst in
                plain.copyBytes(to: dst, from: pos..<(pos + 4))
            }
            pos += 4
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &addr4, &buf, socklen_t(INET_ADDRSTRLEN))
            ip = String(cString: buf)
        } else if ver == 0x01 {
            let ipLen = Int(plain[pos]); pos += 1
            guard pos + ipLen <= plain.count else { return nil }
            ip = String(data: plain.subdata(in: pos..<(pos + ipLen)), encoding: .utf8) ?? ""; pos += ipLen
        } else {
            return nil
        }

        guard pos + 3 <= plain.count else { return nil }
        let port = (UInt16(plain[pos]) << 8) | UInt16(plain[pos + 1]); pos += 2
        let cdLen = Int(plain[pos]); pos += 1
        guard pos + cdLen <= plain.count else { return nil }
        let code = String(data: plain.subdata(in: pos..<(pos + cdLen)), encoding: .utf8) ?? ""; pos += cdLen
        var name = ""
        if pos < plain.count {
            let nmLen = Int(plain[pos]); pos += 1
            if pos + nmLen <= plain.count {
                name = String(data: plain.subdata(in: pos..<(pos + nmLen)), encoding: .utf8) ?? ""
            }
        }
        return ip.isEmpty ? nil : (ip, port, code, name)
    }

    private func loadSavedPeers() {
        if let data = UserDefaults.standard.data(forKey: savedPeersKey),
           var list = try? JSONDecoder().decode([PeerInfo].self, from: data) {
            if list.count > Constants.MAX_SAVED_PEERS {
                list = Array(list.prefix(Constants.MAX_SAVED_PEERS))
            }
            // 冷启动时所有设备初始连接状态必须强制置为 false
            for i in list.indices {
                list[i].connected = false
                list[i].onlineInLan = false
            }
            savedPeers = list
            syncSavedPeersSnapshot(list)
        }
        if let arr = UserDefaults.standard.array(forKey: unpairedPeerIdsKey) as? [String] {
            unpairedPeerIds = Set(arr)
        }
    }

    private struct ShareBridgeState: Codable {
        let deviceId: String
        let deviceName: String
        let pairCode: String
        let pskSecret: String
        let savedPeers: [PeerInfo]
    }

    private func syncShareBridgeStateToAppGroup(peersOverride: [PeerInfo]? = nil) {
        guard let groupUrl = AppGroupLocator.sharedContainerURL() else { return }
        let list = (peersOverride ?? savedPeers).map {
            PeerInfo(
                deviceId: $0.deviceId,
                name: $0.name,
                ip: $0.ip,
                port: $0.port,
                pairCode: $0.pairCode,
                connected: $0.connected,
                onlineInLan: $0.onlineInLan
            )
        }
        let state = ShareBridgeState(
            deviceId: identity.deviceId,
            deviceName: deviceName,
            pairCode: identity.pairCode,
            pskSecret: Constants.PSK_SECRET,
            savedPeers: list
        )
        if let data = try? JSONEncoder().encode(state) {
            let stateUrl = groupUrl.appendingPathComponent("share_bridge_state.json")
            try? data.write(to: stateUrl, options: .atomic)
        }
    }

    private func persistSavedPeers(_ list: [PeerInfo]) {
        syncSavedPeersSnapshot(list)
        // 写入磁盘时始终把 connected 存为 false，避免下次冷启动读出假连接状态
        let sanitized = list.map {
            PeerInfo(deviceId: $0.deviceId, name: $0.name, ip: $0.ip, port: $0.port, pairCode: $0.pairCode, connected: false, onlineInLan: false)
        }
        if let data = try? JSONEncoder().encode(sanitized) {
            UserDefaults.standard.set(data, forKey: savedPeersKey)
        }
        syncShareBridgeStateToAppGroup(peersOverride: sanitized)
    }

    private func markPeerUnpaired(_ deviceId: String) {
        guard !deviceId.isEmpty else { return }
        unpairedPeerIds.insert(deviceId)
        UserDefaults.standard.set(Array(unpairedPeerIds), forKey: unpairedPeerIdsKey)
    }

    private func clearPeerUnpaired(_ deviceId: String) {
        if unpairedPeerIds.remove(deviceId) != nil {
            UserDefaults.standard.set(Array(unpairedPeerIds), forKey: unpairedPeerIdsKey)
        }
    }

    private func upsertSavedPeerTop(_ peer: PeerInfo) {
        DispatchQueue.main.async {
            var updated = peer
            if let existing = self.savedPeers.first(where: { $0.deviceId == peer.deviceId }),
               updated.pairCode.isEmpty && !existing.pairCode.isEmpty {
                updated.pairCode = existing.pairCode
            }
            self.savedPeers.removeAll { $0.deviceId == peer.deviceId }
            // 最近连接的设备插入首位
            self.savedPeers.insert(updated, at: 0)
            if self.savedPeers.count > Constants.MAX_SAVED_PEERS {
                self.savedPeers.removeLast(self.savedPeers.count - Constants.MAX_SAVED_PEERS)
            }
            self.persistSavedPeers(self.savedPeers)
            self.refreshDeviceListsUI()
            self.savedPeers.insert(updated, at: 0)
            if self.savedPeers.count > Constants.MAX_SAVED_PEERS {
                self.savedPeers.removeLast(self.savedPeers.count - Constants.MAX_SAVED_PEERS)
            }
            self.persistSavedPeers(self.savedPeers)
            self.refreshDeviceListsUI()
        }
    }

    func forgetPeer(_ deviceId: String) {
        markPeerUnpaired(deviceId)
        var nextIds = getPairedDeviceIdsSnapshot()
        nextIds.remove(deviceId)
        setPairedDeviceIdsSnapshot(nextIds)
        if UserDefaults.standard.string(forKey: lastActivePeerIdKey) == deviceId {
            UserDefaults.standard.removeObject(forKey: lastActivePeerIdKey)
        }
        let savedCopy = savedPeers.first { $0.deviceId == deviceId }
   
        sessionsLock.lock()
        let activeSess = sessions.removeValue(forKey: deviceId)
        sessionsLock.unlock()
   
        DispatchQueue.main.async {
            self.savedPeers.removeAll { $0.deviceId == deviceId }
            self.persistSavedPeers(self.savedPeers)
            self.refreshDeviceListsUI()
        }
   
        if let s = activeSess {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = self.sendFrame(session: s, plain: Data([0x0A]))
                usleep(30_000)
                try? s.fileHandle?.close()
                self.closeSessionTransport(s)
                self.log("已解除与 \(s.info.name) 的配对")
            }
        } else if let target = savedCopy, !target.ip.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                let port = target.port > 0 ? target.port : Constants.DEFAULT_PORT
                let nwAttempt = self.connectWithNetworkFramework(ip: target.ip, port: port, timeoutSec: 2)
                var bsdFd: Int32 = -1
                if nwAttempt.conn == nil {
                    bsdFd = self.connectWithTimeout(ip: target.ip, port: port, timeoutSec: 2).fd
                }
                if nwAttempt.conn != nil || bsdFd >= 0 {
                    let tmp = Session(fd: bsdFd, info: target, nwConn: nwAttempt.conn)
                    let localPort = self.listenPort
                    let idB = Data(self.identity.deviceId.utf8)
                    let nmB = Data(self.deviceName.utf8)
                    let cdB = Data(target.pairCode.utf8)
                    let ownB = Data(self.identity.pairCode.utf8)
                    var req = Data([0x01, UInt8(idB.count)])
                    req.append(idB)
                    req.append(UInt8(nmB.count)); req.append(nmB)
                    req.append(UInt8((localPort >> 8) & 0xFF))
                    req.append(UInt8(localPort & 0xFF))
                    req.append(UInt8(cdB.count)); req.append(cdB)
                    req.append(UInt8(ownB.count)); req.append(ownB)
                    if self.sendFrame(session: tmp, plain: req), self.recvFrame(session: tmp) != nil {
                        _ = self.sendFrame(session: tmp, plain: Data([0x0A]))
                        usleep(30_000)
                    }
                    self.closeSessionTransport(tmp)
                }
                self.log("已删除配对记录：\(target.name)")
            }
        }
    }

    func movePeerUp(_ deviceId: String) {
        DispatchQueue.main.async {
            guard let idx = self.savedPeers.firstIndex(where: { $0.deviceId == deviceId }), idx > 0 else {
                return
            }
            self.savedPeers.swapAt(idx, idx - 1)
            self.persistSavedPeers(self.savedPeers)
            self.refreshDeviceListsUI()
        }
    }

    func movePeerDown(_ deviceId: String) {
        DispatchQueue.main.async {
            guard let idx = self.savedPeers.firstIndex(where: { $0.deviceId == deviceId }),
                  idx < self.savedPeers.count - 1 else {
                return
            }
            self.savedPeers.swapAt(idx, idx + 1)
            self.persistSavedPeers(self.savedPeers)
            self.refreshDeviceListsUI()
        }
    }

    private func appendU64BE(_ d: inout Data, _ v: UInt64) {
        for i in stride(from: 56, through: 0, by: -8) { d.append(UInt8((v >> i) & 0xFF)) }
    }
    private func appendU32BE(_ d: inout Data, _ v: UInt32) {
        for i in stride(from: 24, through: 0, by: -8) { d.append(UInt8((v >> i) & 0xFF)) }
    }
    private func readU64BE(_ d: Data, _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[off + i]) }
        return v
    }
    private func readU32BE(_ d: Data, _ off: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(d[off + i]) }
        return v
    }
}

final class BackgroundAudioKeepAlive {
    static let shared = BackgroundAudioKeepAlive()

    private var player: AVAudioPlayer?
    private let lock = NSLock()
    private(set) var isRunning = false

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    @discardableResult
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if isRunning, let p = player, p.isPlaying {
            return true
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let wavData = Self.makeSilentWavData()
            let audioPlayer = try AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue)
            audioPlayer.numberOfLoops = -1
            audioPlayer.volume = 0.0
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                return false
            }
            self.player = audioPlayer
            self.isRunning = true
            return true
        } catch {
            self.player = nil
            self.isRunning = false
            return false
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }

        player?.stop()
        player = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }
        if type == .ended {
            if UIApplication.shared.applicationState == .background && TransferManager.shared.keepAliveInBackground {
                _ = start()
            }
        }
    }

    /// 生成 1 秒 8kHz 单声道 16-bit 零振幅静音 WAV 数据（16,044 字节）
    private static func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = byteRate
        let riffChunkSize: UInt32 = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendU32LE(&data, riffChunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendU32LE(&data, 16)
        appendU16LE(&data, 1) // PCM
        appendU16LE(&data, numChannels)
        appendU32LE(&data, sampleRate)
        appendU32LE(&data, byteRate)
        appendU16LE(&data, blockAlign)
        appendU16LE(&data, bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendU32LE(&data, dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    private static func appendU16LE(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32LE(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }
}
