// ShareViewController.swift
import UIKit
import UniformTypeIdentifiers
import MachO
import CryptoKit
import Network
import Darwin

@objc private protocol URLOpeningApplication {
    @objc(openURL:options:completionHandler:)
    func open(_ url: URL, options: [UIApplication.OpenExternalURLOptionsKey: Any], completionHandler completion: ((Bool) -> Void)?)
}

private enum ShareAppGroupLocator {
    static let defaultGroupId = "group.com.mfiles.transfer"

    static func sharedContainerURL() -> URL? {
        for groupId in candidateGroupIds() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
                return url
            }
        }
        return nil
    }

    static func hasEmbeddedGroupEntitlement() -> Bool {
        if let sigGroups = extractGroupsFromCodeSignature(), !sigGroups.isEmpty {
            return true
        }
        if let secGroups = extractGroupsFromTextSection(), !secGroups.isEmpty {
            return true
        }
        return false
    }

    private static func candidateGroupIds() -> [String] {
        var ids: [String] = []
        if let sigGroups = extractGroupsFromCodeSignature() {
            for g in sigGroups where !ids.contains(g) { ids.append(g) }
        }
        if let secGroups = extractGroupsFromTextSection() {
            for g in secGroups where !ids.contains(g) { ids.append(g) }
        }
        if let provGroups = extractGroupsFromProvisioningProfile() {
            for g in provGroups where !ids.contains(g) { ids.append(g) }
        }
        if !ids.contains(defaultGroupId) {
            ids.append(defaultGroupId)
        }
        return ids
    }

    private static func extractGroupsFromCodeSignature() -> [String]? {
        guard let execUrl = Bundle.main.executableURL,
              let fileData = try? Data(contentsOf: execUrl, options: .mappedIfSafe),
              fileData.count >= 32 else {
            return nil
        }
        guard readUInt32LE(fileData, at: 0) == 0xfeedfacf else { return nil }
        let ncmds = Int(readUInt32LE(fileData, at: 16))
        var offset = 32

        for _ in 0..<ncmds {
            guard offset + 8 <= fileData.count else { break }
            let cmd = readUInt32LE(fileData, at: offset)
            let cmdSize = Int(readUInt32LE(fileData, at: offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= fileData.count else { break }

            if cmd == 0x1d && cmdSize >= 16 {
                let dataOff = Int(readUInt32LE(fileData, at: offset + 8))
                let dataSize = Int(readUInt32LE(fileData, at: offset + 12))
                guard dataOff >= 0, dataSize >= 12, dataOff + dataSize <= fileData.count else { break }
                let sigBlob = fileData.subdata(in: dataOff..<(dataOff + dataSize))

                guard readUInt32BE(sigBlob, at: 0) == 0xfade0cc0 else { break }
                let count = Int(readUInt32BE(sigBlob, at: 8))
                guard count > 0, count <= 32, 12 + count * 8 <= sigBlob.count else { break }

                for i in 0..<count {
                    let slotOffset = Int(readUInt32BE(sigBlob, at: 12 + i * 8 + 4))
                    guard slotOffset >= 0, slotOffset + 8 <= sigBlob.count else { continue }
                    let blobMagic = readUInt32BE(sigBlob, at: slotOffset)
                    let blobLen = Int(readUInt32BE(sigBlob, at: slotOffset + 4))
                    if blobMagic == 0xfade7171 && blobLen > 8 && slotOffset + blobLen <= sigBlob.count {
                        let xmlData = sigBlob.subdata(in: (slotOffset + 8)..<(slotOffset + blobLen))
                        if let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
                           let groups = plist["com.apple.security.application-groups"] as? [String],
                           !groups.isEmpty {
                            return groups
                        }
                    }
                }
                break
            }
            offset += cmdSize
        }
        return nil
    }

    private static func extractGroupsFromTextSection() -> [String]? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let sectionPtr = getsectiondata(header64, "__TEXT", "__entitlements", &size), size > 0 else {
            return nil
        }
        let data = Data(bytes: sectionPtr, count: Int(size))
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let groups = plist["com.apple.security.application-groups"] as? [String],
              !groups.isEmpty else {
            return nil
        }
        return groups
    }

    private static func extractGroupsFromProvisioningProfile() -> [String]? {
        let hostBundleUrl = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let candidateUrls = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            hostBundleUrl.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }

        var results: [String] = []
        for provUrl in candidateUrls {
            guard let raw = try? Data(contentsOf: provUrl),
                  let content = String(data: raw, encoding: .isoLatin1),
                  let startRange = content.range(of: "<plist"),
                  let endRange = content.range(of: "</plist>") else {
                continue
            }
            let xmlString = String(content[startRange.lowerBound..<endRange.upperBound])
            guard let xmlData = xmlString.data(using: .utf8),
                  let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any] else {
                continue
            }
            if let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                for g in groups where !results.contains(g) { results.append(g) }
            }
            if let teamIds = plist["TeamIdentifier"] as? [String], let teamId = teamIds.first, !teamId.isEmpty {
                let suffixed = "\(defaultGroupId).\(teamId)"
                if !results.contains(suffixed) { results.append(suffixed) }
            }
        }
        return results.isEmpty ? nil : results
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }
}

private struct SharedPeerItem: Codable, Hashable {
    let deviceId: String
    var name: String
    var ip: String
    var port: UInt16
    var pairCode: String
    var connected: Bool?
    var onlineInLan: Bool?
}

private struct ShareBridgeState: Codable {
    let deviceId: String
    let deviceName: String
    let pairCode: String
    let pskSecret: String
    let savedPeers: [SharedPeerItem]
}

private struct BatchManifest: Codable {
    struct Entry: Codable {
        let stagedName: String
        let originalName: String
    }
    let items: [Entry]
}

private enum ShareCrypto {
    static func symmetricKey(psk: String) -> SymmetricKey {
        let digest = SHA256.hash(data: Data(psk.utf8))
        return SymmetricKey(data: digest)
    }

    /// 预分配连续缓冲区，将 6 字节帧头 + Nonce + 密文 + Tag 一次性封装，减少拷贝与系统调用次数
    static func encryptFrame(_ plain: Data, magic: UInt16, key: SymmetricKey) -> Data? {
        do {
            let nonce = AES.GCM.Nonce()
            let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
            let payloadLen = UInt32(12 + sealed.ciphertext.count + 16)
            var out = Data()
            out.reserveCapacity(6 + Int(payloadLen))
            out.append(UInt8((magic >> 8) & 0xFF))
            out.append(UInt8(magic & 0xFF))
            out.append(UInt8((payloadLen >> 24) & 0xFF))
            out.append(UInt8((payloadLen >> 16) & 0xFF))
            out.append(UInt8((payloadLen >> 8) & 0xFF))
            out.append(UInt8(payloadLen & 0xFF))
            out.append(contentsOf: nonce)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        } catch {
            return nil
        }
    }

    static func decrypt(_ blob: Data, key: SymmetricKey) -> Data? {
        guard blob.count >= 29 else { return nil }
        do {
            let nonceData = blob.prefix(12)
            let tagData = blob.suffix(16)
            let cipherData = blob.dropFirst(12).dropLast(16)
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherData, tag: tagData)
            return try AES.GCM.open(box, using: key)
        } catch {
            return nil
        }
    }
}

final class ShareViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let frameMagic: UInt16 = 0x4D46
    private let maxFrameSize: UInt32 = 64 * 1024 * 1024
    // 512KB 分块配合 autoreleasepool：内存峰值低于 20MB（远低于扩展 120MB 上限），同时减少一半加密与发送次数
    private let fileChunkSize: Int = 512 * 1024
    private let defaultTcpPort: UInt16 = 9527
    private let discoveryUdpPort: UInt16 = 9528

    private var groupUrl: URL?
    private var stagingDir: URL?
    private var batchId: String = UUID().uuidString
    private var stagedEntries: [BatchManifest.Entry] = []
    private var bridgeState: ShareBridgeState?
    private var peers: [SharedPeerItem] = []
    private var onlinePeerIds: Set<String> = []
    private var defaultSaveLabel: String = "我的iPhone/传送门"

    private var isPreparing = true
    private var isBusy = false {
        didSet {
            let busy = isBusy
            closeButton.isEnabled = !busy
            closeButton.alpha = busy ? 0.4 : 1.0
            if #available(iOS 13.0, *) {
                isModalInPresentation = busy
                navigationController?.isModalInPresentation = busy
                parent?.isModalInPresentation = busy
            }
        }
    }
    private var isFinished = false
    private var isSendAborted = false
    private var didStartPreparing = false
    private var udpFd: Int32 = -1
    private var activeNwConn: NWConnection?
    private var activeBsdFd: Int32 = -1
    private let transportLock = NSLock()
    private var activeTempBookmarks: [URL] = []
    private let textNameLock = NSLock()
    private var usedTextFileNames: Set<String> = []

    // UI 元素
    private let headerSpinner = UIActivityIndicatorView(style: .medium)
    private let subtitleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let statusBanner = UIView()
    private let statusSpinner = UIActivityIndicatorView(style: .medium)
    private let statusLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let abortTransferButton = UIButton(type: .system)
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private var tableTopToHeaderConstraint: NSLayoutConstraint?
    private var tableTopToBannerConstraint: NSLayoutConstraint?

    override func viewDidLoad() {
        super.viewDidLoad()
        loadBridgeConfiguration()
        setupUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationController?.delegate = self
        navigationController?.presentationController?.delegate = self
        parent?.presentationController?.delegate = self
        guard !didStartPreparing else { return }
        didStartPreparing = true
        startLanDiscovery()
        prepareIncomingAttachments()
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
        return !isBusy
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        stopLanDiscovery()
        cancelActiveTransferTransport()
        cleanupStagingDirectory()
        cleanupExtensionTempDirectory()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            cleanupStagingDirectory()
            cleanupExtensionTempDirectory()
        }
    }

    private func cleanupStagingDirectory() {
        if let sDir = stagingDir {
            stagingDir = nil
            try? FileManager.default.removeItem(at: sDir)
        }
    }

    private func cleanupExtensionTempDirectory() {
        let tmpDir = FileManager.default.temporaryDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
            for item in items {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    private func setBusyState(_ busy: Bool) {
        isBusy = busy
    }

    deinit {
        stopLanDiscovery()
        cancelActiveTransferTransport()
        cleanupStagingDirectory()
        cleanupExtensionTempDirectory()
        releaseTempBookmarks()
    }

    // MARK: - 读取主程序配置

    private func loadBridgeConfiguration() {
        guard let gUrl = ShareAppGroupLocator.sharedContainerURL() else { return }
        self.groupUrl = gUrl

        if let labelData = try? String(contentsOf: gUrl.appendingPathComponent("default_save_label.txt"), encoding: .utf8) {
            let trimmed = labelData.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                self.defaultSaveLabel = trimmed
            }
        }

        let stateUrl = gUrl.appendingPathComponent("share_bridge_state.json")
        if let data = try? Data(contentsOf: stateUrl),
           let state = try? JSONDecoder().decode(ShareBridgeState.self, from: data) {
            self.bridgeState = state
            self.peers = state.savedPeers
        }
    }

    // MARK: - 构建全铺满保存与发送选择面板

    private func setupUI() {
        // 铺满系统表单容器，完全遮盖底层半透明底框
        view.backgroundColor = .systemGroupedBackground

        // 顶部标题栏
        let headerView = UIView()
        headerView.backgroundColor = .secondarySystemGroupedBackground
        headerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerView)

        let titleLabel = UILabel()
        titleLabel.text = "传送门"
        titleLabel.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .label

        headerSpinner.hidesWhenStopped = true
        headerSpinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        headerSpinner.startAnimating()

        subtitleLabel.text = "正在读取分享内容..."
        subtitleLabel.font = UIFont.systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingMiddle

        let subtitleRow = UIStackView(arrangedSubviews: [headerSpinner, subtitleLabel])
        subtitleRow.axis = .horizontal
        subtitleRow.alignment = .center
        subtitleRow.spacing = 4
        subtitleRow.heightAnchor.constraint(equalToConstant: 18).isActive = true

        let titleStack = UIStackView(arrangedSubviews: [titleLabel, subtitleRow])
        titleStack.axis = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.translatesAutoresizingMaskIntoConstraints = false

        closeButton.setTitle("关闭", for: .normal)
        closeButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.addTarget(self, action: #selector(handleManualClose), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        headerView.addSubview(titleStack)
        headerView.addSubview(closeButton)

        let headerSep = UIView()
        headerSep.backgroundColor = .separator
        headerSep.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(headerSep)

        // 状态与进度提示区（初始隐藏，仅在保存/发送/报错时显示，避免列表跳动）
        statusBanner.backgroundColor = .secondarySystemGroupedBackground
        statusBanner.layer.cornerRadius = 10
        statusBanner.isHidden = true
        statusBanner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusBanner)

        statusSpinner.hidesWhenStopped = true
        statusSpinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = .label
        statusLabel.numberOfLines = 3
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        progressView.isHidden = true
        progressView.translatesAutoresizingMaskIntoConstraints = false

        abortTransferButton.setTitle("中止传送", for: .normal)
        abortTransferButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        abortTransferButton.setTitleColor(.systemRed, for: .normal)
        abortTransferButton.backgroundColor = UIColor.systemRed.withAlphaComponent(0.14)
        abortTransferButton.layer.cornerRadius = 8
        abortTransferButton.isHidden = true
        abortTransferButton.addTarget(self, action: #selector(handleAbortSend), for: .touchUpInside)
        abortTransferButton.translatesAutoresizingMaskIntoConstraints = false
        abortTransferButton.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let statusRow = UIStackView(arrangedSubviews: [statusSpinner, statusLabel])
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 8
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        let statusStack = UIStackView(arrangedSubviews: [statusRow, progressView, abortTransferButton])
        statusStack.axis = .vertical
        statusStack.spacing = 8
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusBanner.addSubview(statusStack)

        // 选项列表（铺满下半部分直至屏幕底部）
        tableView.dataSource = self
        tableView.delegate = self
        tableView.backgroundColor = .clear
        tableView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tableView)

        let topToHeader = tableView.topAnchor.constraint(equalTo: headerView.bottomAnchor)
        let topToBanner = tableView.topAnchor.constraint(equalTo: statusBanner.bottomAnchor, constant: 4)
        self.tableTopToHeaderConstraint = topToHeader
        self.tableTopToBannerConstraint = topToBanner

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: view.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            titleStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 14),
            titleStack.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 16),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -12),
            titleStack.bottomAnchor.constraint(equalTo: headerView.bottomAnchor, constant: -12),

            closeButton.centerYAnchor.constraint(equalTo: titleStack.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -16),

            headerSep.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            headerSep.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            headerSep.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
            headerSep.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            statusBanner.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 10),
            statusBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),

            statusStack.topAnchor.constraint(equalTo: statusBanner.topAnchor, constant: 10),
            statusStack.bottomAnchor.constraint(equalTo: statusBanner.bottomAnchor, constant: -10),
            statusStack.leadingAnchor.constraint(equalTo: statusBanner.leadingAnchor, constant: 12),
            statusStack.trailingAnchor.constraint(equalTo: statusBanner.trailingAnchor, constant: -12),

            topToHeader,
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private enum BannerStyle {
        case loading
        case error
        case success
    }

    private func showStatus(text: String, style: BannerStyle, progress: Float?, showAbort: Bool = false) {
        statusBanner.isHidden = false
        tableTopToHeaderConstraint?.isActive = false
        tableTopToBannerConstraint?.isActive = true
        statusLabel.text = text
        switch style {
        case .loading:
            statusBanner.backgroundColor = .secondarySystemGroupedBackground
            statusLabel.textColor = .label
            statusSpinner.startAnimating()
        case .error:
            statusBanner.backgroundColor = UIColor.systemRed.withAlphaComponent(0.14)
            statusLabel.textColor = .systemRed
            statusSpinner.stopAnimating()
        case .success:
            statusBanner.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.15)
            statusLabel.textColor = .systemGreen
            statusSpinner.stopAnimating()
        }
        if let p = progress {
            progressView.isHidden = false
            progressView.progress = p
        } else {
            progressView.isHidden = true
        }
        abortTransferButton.isHidden = !showAbort
        abortTransferButton.isEnabled = showAbort
    }

    private func hideStatus() {
        statusBanner.isHidden = true
        tableTopToBannerConstraint?.isActive = false
        tableTopToHeaderConstraint?.isActive = true
        statusSpinner.stopAnimating()
        progressView.isHidden = true
        abortTransferButton.isHidden = true
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if section == 0 { return 1 }
        return max(peers.count, 1)
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if section == 0 { return nil }
        return "发送至已配对设备"
    }

    private static let connectedHighlightUIColor = UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.28, green: 0.76, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.0, green: 0.44, blue: 0.85, alpha: 1.0)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        cell.detailTextLabel?.font = UIFont.systemFont(ofSize: 12)
        cell.detailTextLabel?.textColor = .secondaryLabel

        if indexPath.section == 0 {
            cell.textLabel?.text = "保存到传送门"
            cell.textLabel?.textColor = .systemBlue
            cell.detailTextLabel?.text = "目标目录：\(defaultSaveLabel)"
            if #available(iOS 13.0, *) {
                cell.imageView?.image = UIImage(systemName: "folder.fill")
                cell.imageView?.tintColor = .systemBlue
            }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = (isPreparing || isBusy) ? .none : .default
            return cell
        }

        if peers.isEmpty {
            cell.textLabel?.text = "暂无已配对设备"
            cell.textLabel?.textColor = .secondaryLabel
            cell.detailTextLabel?.text = nil
            cell.selectionStyle = .none
            cell.accessoryType = .none
            return cell
        }

        let peer = peers[indexPath.row]
        let isConnected = (peer.connected == true)
        let isOnline = isConnected || onlinePeerIds.contains(peer.deviceId) || (peer.onlineInLan == true)
        cell.textLabel?.text = peer.name
        cell.textLabel?.font = UIFont.systemFont(ofSize: 15, weight: isConnected ? .semibold : .medium)
        cell.textLabel?.textColor = isConnected ? Self.connectedHighlightUIColor : .label
        cell.detailTextLabel?.text = "\(peer.ip):\(peer.port > 0 ? peer.port : defaultTcpPort)"
        if #available(iOS 13.0, *) {
            cell.imageView?.image = UIImage(systemName: "desktopcomputer")
            cell.imageView?.tintColor = isOnline ? .systemGreen : .secondaryLabel
        }
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = (isPreparing || isBusy) ? .none : .default
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isPreparing, !isBusy, !isFinished else { return }

        if indexPath.section == 0 {
            handleSaveToLocal()
            return
        }

        guard !peers.isEmpty, indexPath.row < peers.count else { return }
        let targetPeer = peers[indexPath.row]
        handleSendToPeer(targetPeer)
    }

    // MARK: - 动作 1：保存到传送门

    private func handleSaveToLocal() {
        guard let gUrl = groupUrl, let sDir = stagingDir, !stagedEntries.isEmpty else {
            showStatus(text: "保存失败：分享缓存不可用", style: .error, progress: nil, showAbort: false)
            return
        }
        setBusyState(true)
        tableView.reloadData()
        showStatus(text: "正在保存到传送门...", style: .loading, progress: nil, showAbort: false)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var remainingEntries: [BatchManifest.Entry] = []
            var savedCount = 0
            var lastLabel = self.defaultSaveLabel

            for entry in self.stagedEntries {
                let stagedFileUrl = sDir.appendingPathComponent(entry.stagedName)
                guard FileManager.default.fileExists(atPath: stagedFileUrl.path) else { continue }
                if let saved = self.tryDirectSaveToDefaultFolder(
                    fromTempUrl: stagedFileUrl,
                    originalName: entry.originalName,
                    groupUrl: gUrl
                ) {
                    savedCount += 1
                    lastLabel = saved.locationLabel
                    self.recordShareLog(
                        "已从系统分享保存至「文件」（\(saved.locationLabel)）：\(saved.savedName)",
                        groupUrl: gUrl
                    )
                } else {
                    remainingEntries.append(entry)
                }
            }

            if remainingEntries.isEmpty {
                try? FileManager.default.removeItem(at: sDir)
                self.stagingDir = nil
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.isFinished = true
                    self.showStatus(text: "已保存 \(savedCount) 个文件至 \(lastLabel)", style: .success, progress: nil, showAbort: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                        self.completeExtension()
                    }
                }
                return
            }

            // 若受限于严格容器沙盒无法直接跨目录写入，则移入 ShareInbox 并立即唤起主程序入库
            let manifest = BatchManifest(items: remainingEntries)
            if let data = try? JSONEncoder().encode(manifest) {
                try? data.write(to: sDir.appendingPathComponent("manifest.json"), options: .atomic)
            }
            let inboxDir = gUrl.appendingPathComponent("ShareInbox", isDirectory: true)
            let readyDir = inboxDir.appendingPathComponent(self.batchId, isDirectory: true)
            do {
                try FileManager.default.moveItem(at: sDir, to: readyDir)
                self.stagingDir = nil
            } catch {
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(text: "保存失败：无法写入共享队列", style: .error, progress: nil, showAbort: false)
                }
                return
            }

            DispatchQueue.main.async {
                self.setBusyState(false)
                self.isFinished = true
                self.showStatus(text: "正在打开传送门完成保存...", style: .loading, progress: nil, showAbort: false)
                self.openHostApp {
                    self.completeExtension()
                }
            }
        }
    }

    // MARK: - 动作 2：连接并发送至已配对设备（内核 Socket 零卡顿高速直传）

    private func handleSendToPeer(_ peer: SharedPeerItem) {
        guard let sDir = stagingDir, !stagedEntries.isEmpty else {
            showStatus(text: "发送失败：未找到待发送文件", style: .error, progress: nil, showAbort: false)
            return
        }
        guard let bridge = bridgeState else {
            showStatus(text: "发送失败：请先打开一次「传送门」主程序初始化设备信息", style: .error, progress: nil, showAbort: false)
            return
        }

        let targetIp = peer.ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPort = peer.port > 0 ? peer.port : defaultTcpPort
        guard !targetIp.isEmpty else {
            showStatus(text: "连接失败：目标设备 IP 地址无效，请重新选择", style: .error, progress: nil, showAbort: false)
            return
        }

        setBusyState(true)
        isSendAborted = false
        tableView.reloadData()
        showStatus(text: "正在连接 \(peer.name) (\(targetIp))...", style: .loading, progress: nil, showAbort: true)

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self = self else { return }

            // 防止扩展进程在密集加密与磁盘读取期间被 iOS 降频限速
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "MFiles Share Extension High-Speed Transfer"
            )
            defer {
                ProcessInfo.processInfo.endActivity(activity)
            }

            let psk = bridge.pskSecret.isEmpty
                ? ((Bundle.main.object(forInfoDictionaryKey: "MFILES_PSK_SECRET") as? String) ?? "ChuanSongMen-Public-Release-Key-2026")
                : bridge.pskSecret
            let cryptoKey = ShareCrypto.symmetricKey(psk: psk)

            // 1. 建立 TCP 连接：私网 IP 优先使用内核 BSD Socket（零 AWDL 探测卡顿、全速吞吐），失败再回退 NWConnection
            var nwConn: NWConnection?
            var bsdFd: Int32 = -1
            var connectErrMsg = "连接超时或目标离线"

            if self.isPrivateLanIp(targetIp) {
                let bsdRes = self.connectWithBsdTimeout(ip: targetIp, port: targetPort, timeoutSec: 2)
                if bsdRes.fd >= 0 {
                    bsdFd = bsdRes.fd
                    self.transportLock.lock()
                    self.activeBsdFd = bsdRes.fd
                    self.transportLock.unlock()
                } else {
                    if bsdRes.err != 0 {
                        connectErrMsg = String(cString: strerror(bsdRes.err))
                    }
                    if !self.isSendAborted {
                        let nwRes = self.connectWithNetworkFramework(ip: targetIp, port: targetPort, timeoutSec: 3)
                        if let c = nwRes.conn {
                            nwConn = c
                            self.transportLock.lock()
                            self.activeNwConn = c
                            self.transportLock.unlock()
                        } else if !nwRes.errDesc.isEmpty {
                            connectErrMsg = nwRes.errDesc
                        }
                    }
                }
            } else {
                let nwRes = self.connectWithNetworkFramework(ip: targetIp, port: targetPort, timeoutSec: 3)
                if let c = nwRes.conn {
                    nwConn = c
                    self.transportLock.lock()
                    self.activeNwConn = c
                    self.transportLock.unlock()
                } else {
                    if !nwRes.errDesc.isEmpty { connectErrMsg = nwRes.errDesc }
                    let bsdRes = self.connectWithBsdTimeout(ip: targetIp, port: targetPort, timeoutSec: 2)
                    if bsdRes.fd >= 0 {
                        bsdFd = bsdRes.fd
                        self.transportLock.lock()
                        self.activeBsdFd = bsdRes.fd
                        self.transportLock.unlock()
                    }
                }
            }

            let cleanupTransport = {
                self.transportLock.lock()
                self.activeNwConn = nil
                self.activeBsdFd = -1
                self.transportLock.unlock()
                if let c = nwConn { c.cancel() }
                if bsdFd >= 0 {
                    Darwin.shutdown(bsdFd, SHUT_RDWR)
                    Darwin.close(bsdFd)
                }
            }

            if self.isSendAborted {
                cleanupTransport()
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(text: "已中止连接，可重新选择目标", style: .error, progress: nil, showAbort: false)
                }
                return
            }

            guard nwConn != nil || bsdFd >= 0 else {
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(
                        text: "连接失败：无法连接 \(peer.name)（\(connectErrMsg)），请重新选择",
                        style: .error,
                        progress: nil,
                        showAbort: false
                    )
                }
                return
            }

            var nwRecvBuf = Data()

            // 2. 加密握手（0x01 请求 -> 0x02 应答）
            let idB = Data(bridge.deviceId.utf8)
            let nmB = Data(bridge.deviceName.utf8)
            let cdB = Data(peer.pairCode.utf8)
            let ownB = Data(bridge.pairCode.utf8)
            var req = Data([0x01, UInt8(idB.count)])
            req.append(idB)
            req.append(UInt8(nmB.count)); req.append(nmB)
            req.append(UInt8((self.defaultTcpPort >> 8) & 0xFF))
            req.append(UInt8(self.defaultTcpPort & 0xFF))
            req.append(UInt8(cdB.count)); req.append(cdB)
            req.append(UInt8(ownB.count)); req.append(ownB)
            req.append(0x01)

            guard self.sendEncryptedFrame(plain: req, key: cryptoKey, nwConn: nwConn, fd: bsdFd),
                  let ack = self.recvEncryptedFrame(key: cryptoKey, nwConn: nwConn, fd: bsdFd, recvBuf: &nwRecvBuf),
                  ack.count >= 6, ack[0] == 0x02 else {
                cleanupTransport()
                let aborted = self.isSendAborted
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(
                        text: aborted ? "已中止传送，可重新选择目标" : "握手失败：与 \(peer.name) 通信异常或密钥不匹配，请重新选择",
                        style: .error,
                        progress: nil,
                        showAbort: false
                    )
                }
                return
            }

            let status = ack[1]
            guard status == 0x00 else {
                cleanupTransport()
                let reason = (status == 0x02) ? "对方已解除配对" : "配对码验证失败"
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(
                        text: "连接被拒绝：\(reason)，请重新选择",
                        style: .error,
                        progress: nil,
                        showAbort: false
                    )
                }
                return
            }

            // 3. 握手成功，流式分块发送所有文件（每块包裹 autoreleasepool 防止扩展内存溢出）
            var filesToSend: [(url: URL, name: String, size: UInt64)] = []
            var totalBytes: UInt64 = 0
            for entry in self.stagedEntries {
                let fUrl = sDir.appendingPathComponent(entry.stagedName)
                guard FileManager.default.fileExists(atPath: fUrl.path) else { continue }
                let sz = (try? FileManager.default.attributesOfItem(atPath: fUrl.path)[.size] as? UInt64) ?? 0
                filesToSend.append((fUrl, entry.originalName, sz))
                totalBytes += sz
            }

            let taskId = UInt64(Date().timeIntervalSince1970 * 1000)
            var beginPkt = Data([0x04])
            self.appendU64BE(&beginPkt, taskId)
            self.appendU32BE(&beginPkt, UInt32(filesToSend.count))
            self.appendU64BE(&beginPkt, totalBytes)

            guard self.sendEncryptedFrame(plain: beginPkt, key: cryptoKey, nwConn: nwConn, fd: bsdFd) else {
                cleanupTransport()
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(text: "发送失败：连接已断开，请重新选择", style: .error, progress: nil, showAbort: false)
                }
                return
            }

            var sentBytes: UInt64 = 0
            var sendSuccess = true
            var lastUiTick: TimeInterval = 0

            for (idx, item) in filesToSend.enumerated() {
                if self.isSendAborted {
                    sendSuccess = false
                    break
                }
                guard let fh = try? FileHandle(forReadingFrom: item.url) else {
                    sendSuccess = false
                    break
                }
                let nameBytes = Data(item.name.utf8)
                var offset: UInt64 = 0

                while true {
                    var shouldBreak = false
                    autoreleasepool {
                        if self.isSendAborted {
                            sendSuccess = false
                            shouldBreak = true
                            return
                        }
                        let chunk: Data
                        do {
                            chunk = (try fh.read(upToCount: self.fileChunkSize)) ?? Data()
                        } catch {
                            sendSuccess = false
                            shouldBreak = true
                            return
                        }

                        var pkt = Data()
                        pkt.reserveCapacity(15 + nameBytes.count + 16 + chunk.count)
                        pkt.append(0x05)
                        self.appendU64BE(&pkt, taskId)
                        self.appendU32BE(&pkt, UInt32(idx))
                        pkt.append(UInt8((nameBytes.count >> 8) & 0xFF))
                        pkt.append(UInt8(nameBytes.count & 0xFF))
                        pkt.append(nameBytes)
                        self.appendU64BE(&pkt, item.size)
                        self.appendU64BE(&pkt, offset)
                        pkt.append(chunk)

                        if !self.sendEncryptedFrame(plain: pkt, key: cryptoKey, nwConn: nwConn, fd: bsdFd) {
                            sendSuccess = false
                            shouldBreak = true
                            return
                        }

                        offset += UInt64(chunk.count)
                        sentBytes += UInt64(chunk.count)

                        let now = Date().timeIntervalSince1970
                        if chunk.isEmpty || (now - lastUiTick >= 0.12) {
                            lastUiTick = now
                            let pct = totalBytes > 0 ? Float(sentBytes) / Float(totalBytes) : 1.0
                            let pctInt = Int(min(max(pct * 100, 0), 100))
                            DispatchQueue.main.async {
                                if !self.isSendAborted {
                                    self.showStatus(
                                        text: "正在发送至 \(peer.name)：\(item.name) (\(pctInt)%)",
                                        style: .loading,
                                        progress: pct,
                                        showAbort: true
                                    )
                                }
                            }
                        }

                        if chunk.isEmpty {
                            shouldBreak = true
                        }
                    }
                    if shouldBreak || !sendSuccess { break }
                }
                try? fh.close()
                if !sendSuccess { break }
            }

            if !self.isSendAborted {
                var endPkt = Data([sendSuccess ? 0x06 : 0x07])
                self.appendU64BE(&endPkt, taskId)
                _ = self.sendEncryptedFrame(plain: endPkt, key: cryptoKey, nwConn: nwConn, fd: bsdFd)
                usleep(40_000)
            }
            cleanupTransport()

            let wasAborted = self.isSendAborted
            guard sendSuccess && !wasAborted else {
                DispatchQueue.main.async {
                    self.setBusyState(false)
                    self.tableView.reloadData()
                    self.showStatus(
                        text: wasAborted ? "已中止传送，可重新选择目标" : "发送中断：与 \(peer.name) 的连接已断开，请重新选择",
                        style: .error,
                        progress: nil,
                        showAbort: false
                    )
                }
                return
            }

            for item in filesToSend {
                HistoryDatabase.shared.recordFile(
                    direction: .send,
                    peerName: peer.name,
                    peerIp: targetIp,
                    filePath: item.url.path,
                    byteSize: item.size
                )
            }
            if let gUrl = self.groupUrl {
                self.recordShareLog(
                    "已通过系统分享发送 \(filesToSend.count) 个文件至 \(peer.name) (\(targetIp))",
                    groupUrl: gUrl
                )
            }
            try? FileManager.default.removeItem(at: sDir)
            self.stagingDir = nil

            DispatchQueue.main.async {
                self.setBusyState(false)
                self.isFinished = true
                self.showStatus(text: "已成功发送至 \(peer.name)", style: .success, progress: 1.0, showAbort: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                    self.completeExtension()
                }
            }
        }
    }

    @objc private func handleAbortSend() {
        guard isBusy, !isSendAborted else { return }
        isSendAborted = true
        abortTransferButton.isEnabled = false
        statusLabel.text = "正在中止传送..."
        cancelActiveTransferTransport()
    }

    // MARK: - 局域网实时发现（更新已配对设备最新 IP 与在线状态）

    private func startLanDiscovery() {
        guard !peers.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = self.discoveryUdpPort.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY.bigEndian

            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            self.udpFd = fd

            // 主动发送一次探测广播
            if let bridge = self.bridgeState {
                var pkt = Data("MFDP".utf8)
                pkt.append(UInt8((self.defaultTcpPort >> 8) & 0xFF))
                pkt.append(UInt8(self.defaultTcpPort & 0xFF))
                let idB = Data(bridge.deviceId.utf8)
                let nmB = Data(bridge.deviceName.utf8)
                pkt.append(UInt8(idB.count)); pkt.append(idB)
                pkt.append(UInt8(nmB.count)); pkt.append(nmB)
                pkt.append(0x00)

                for p in self.peers {
                    var ia = in_addr()
                    if inet_pton(AF_INET, p.ip, &ia) == 1 {
                        var dst = sockaddr_in()
                        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        dst.sin_family = sa_family_t(AF_INET)
                        dst.sin_port = self.discoveryUdpPort.bigEndian
                        dst.sin_addr = ia
                        pkt.withUnsafeBytes { raw in
                            withUnsafePointer(to: &dst) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    _ = sendto(fd, raw.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }
                        }
                    }
                }
            }

            var buf = [UInt8](repeating: 0, count: 512)
            while self.udpFd == fd && !self.isFinished {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, buf.count, 0, $0, &fromLen)
                    }
                }
                if n < 0 { break }
                guard n >= 8, buf[0] == 0x4D, buf[1] == 0x46, buf[2] == 0x44, buf[3] == 0x50 else { continue }
                let port = (UInt16(buf[4]) << 8) | UInt16(buf[5])
                var pos = 6
                let idLen = Int(buf[pos]); pos += 1
                guard pos + idLen + 1 <= n else { continue }
                let devId = String(bytes: buf[pos..<(pos + idLen)], encoding: .utf8) ?? ""; pos += idLen
                let nmLen = Int(buf[pos]); pos += 1
                guard pos + nmLen <= n else { continue }
                let devName = String(bytes: buf[pos..<(pos + nmLen)], encoding: .utf8) ?? ""

                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let ipStr = String(cString: ipBuf)

                DispatchQueue.main.async {
                    if let idx = self.peers.firstIndex(where: { $0.deviceId == devId }) {
                        self.onlinePeerIds.insert(devId)
                        self.peers[idx].onlineInLan = true
                        self.peers[idx].ip = ipStr
                        if !devName.isEmpty { self.peers[idx].name = devName }
                        if port > 0 { self.peers[idx].port = port }
                        self.tableView.reloadData()
                    }
                }
            }
        }
    }

    private func stopLanDiscovery() {
        if udpFd >= 0 {
            let fd = udpFd
            udpFd = -1
            Darwin.close(fd)
        }
    }

    private func cancelActiveTransferTransport() {
        transportLock.lock()
        let conn = activeNwConn
        let fd = activeBsdFd
        activeNwConn = nil
        activeBsdFd = -1
        transportLock.unlock()

        if let c = conn {
            c.cancel()
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    // MARK: - 网络收发底层封装

    private func isPrivateLanIp(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let h = UInt32(bigEndian: addr.s_addr)
        return (h & 0xFF000000) == 0x0A000000 ||
               (h & 0xFFF00000) == 0xAC100000 ||
               (h & 0xFFFF0000) == 0xC0A80000 ||
               (h & 0xFFFF0000) == 0xA9FE0000
    }

    private func connectWithNetworkFramework(ip: String, port: UInt16, timeoutSec: Int) -> (conn: NWConnection?, errDesc: String) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return (nil, "端口无效") }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = timeoutSec

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        if isPrivateLanIp(ip) {
            params.prohibitedInterfaceTypes = [.cellular]
        }
        // 显式禁用 AWDL 点对点接口探测，避免 SideStore 沙盒下连接前卡顿 2 秒
        params.includePeerToPeer = false

        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        let queue = DispatchQueue(label: "com.mfiles.share.nwconn.\(UUID().uuidString)")
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var finished = false
        var connected = false
        var errDesc = "连接超时"

        conn.stateUpdateHandler = { state in
            lock.lock()
            let done = finished
            switch state {
            case .ready:
                if !done {
                    finished = true
                    connected = true
                    lock.unlock()
                    sem.signal()
                    return
                }
            case .failed(let err):
                if !done {
                    finished = true
                    errDesc = err.localizedDescription
                    lock.unlock()
                    sem.signal()
                    return
                }
            case .waiting(let err):
                if !done {
                    errDesc = err.localizedDescription
                }
            case .cancelled:
                if !done {
                    finished = true
                    lock.unlock()
                    sem.signal()
                    return
                }
            default:
                break
            }
            lock.unlock()
        }

        conn.start(queue: queue)
        let waitRes = sem.wait(timeout: .now() + .seconds(timeoutSec))
        lock.lock()
        let ok = connected
        let msg = errDesc
        if !finished { finished = true }
        lock.unlock()

        if waitRes == .timedOut || !ok || isSendAborted {
            conn.cancel()
            return (nil, msg)
        }
        return (conn, "")
    }

    private func connectWithBsdTimeout(ip: String, port: UInt16, timeoutSec: Int) -> (fd: Int32, err: Int32) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return (-1, errno) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        // 扩大内核发送与接收缓冲区至 1MB，打满局域网 Wi-Fi 吞吐
        var bufSize: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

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
                let err = (sel == 0) ? ETIMEDOUT : errno
                Darwin.close(fd)
                return (-1, err)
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

        var ioTimeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &ioTimeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &ioTimeout, socklen_t(MemoryLayout<timeval>.size))

        return (fd, 0)
    }

    private func sendRaw(_ data: Data, nwConn: NWConnection?, fd: Int32) -> Bool {
        if isSendAborted { return false }
        if let conn = nwConn {
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            conn.send(content: data, completion: .contentProcessed { err in
                ok = (err == nil)
                sem.signal()
            })
            sem.wait()
            return ok && !isSendAborted
        }
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                if isSendAborted { return false }
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func recvRaw(count: Int, nwConn: NWConnection?, fd: Int32, recvBuf: inout Data) -> Data? {
        if isSendAborted { return nil }
        if let conn = nwConn {
            while true {
                if isSendAborted { return nil }
                if recvBuf.count >= count {
                    let out = Data(recvBuf.prefix(count))
                    recvBuf.removeFirst(count)
                    return out
                }
                let needed = count - recvBuf.count
                let sem = DispatchSemaphore(value: 0)
                var chunk: Data?
                var failed = false
                conn.receive(minimumIncompleteLength: 1, maximumLength: max(needed, 65536)) { content, _, isComplete, err in
                    if let c = content, !c.isEmpty {
                        chunk = c
                    } else if err != nil || isComplete {
                        failed = true
                    }
                    sem.signal()
                }
                sem.wait()
                if failed || isSendAborted { return nil }
                if let c = chunk {
                    recvBuf.append(c)
                } else {
                    return nil
                }
            }
        }
        guard fd >= 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            if isSendAborted { return nil }
            let n = Darwin.recv(fd, &buf[got], count - got, 0)
            if n <= 0 { return nil }
            got += n
        }
        return Data(buf)
    }

    private func sendEncryptedFrame(plain: Data, key: SymmetricKey, nwConn: NWConnection?, fd: Int32) -> Bool {
        guard let frame = ShareCrypto.encryptFrame(plain, magic: frameMagic, key: key) else { return false }
        return sendRaw(frame, nwConn: nwConn, fd: fd)
    }

    private func recvEncryptedFrame(key: SymmetricKey, nwConn: NWConnection?, fd: Int32, recvBuf: inout Data) -> Data? {
        guard let hdr = recvRaw(count: 6, nwConn: nwConn, fd: fd, recvBuf: &recvBuf) else { return nil }
        let magic = (UInt16(hdr[0]) << 8) | UInt16(hdr[1])
        let len = (UInt32(hdr[2]) << 24) | (UInt32(hdr[3]) << 16) | (UInt32(hdr[4]) << 8) | UInt32(hdr[5])
        guard magic == frameMagic, len > 0, len <= maxFrameSize,
              let blob = recvRaw(count: Int(len), nwConn: nwConn, fd: fd, recvBuf: &recvBuf) else { return nil }
        return ShareCrypto.decrypt(blob, key: key)
    }

    private func appendU64BE(_ d: inout Data, _ v: UInt64) {
        for i in stride(from: 56, through: 0, by: -8) { d.append(UInt8((v >> i) & 0xFF)) }
    }

    private func appendU32BE(_ d: inout Data, _ v: UInt32) {
        for i in stride(from: 24, through: 0, by: -8) { d.append(UInt8((v >> i) & 0xFF)) }
    }

    // MARK: - 附件提取与直存写入

    private func prepareIncomingAttachments() {
        guard let gUrl = groupUrl else {
            isPreparing = false
            headerSpinner.stopAnimating()
            subtitleLabel.text = "读取失败"
            let reason = ShareAppGroupLocator.hasEmbeddedGroupEntitlement()
                ? "系统拒绝访问 App Group 共享容器"
                : "未检测到 App Group 权限：若使用 SideStore 安装，请选择「Register App ID for Each Extension」"
            showStatus(text: reason, style: .error, progress: nil, showAbort: false)
            return
        }

        let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = inputItems.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            completeExtension()
            return
        }

        let inboxDir = gUrl.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        // 启动分享时顺带清理超过 60 秒的历史遗留 .staging-* 临时目录
        if let existingItems = try? FileManager.default.contentsOfDirectory(
            at: inboxDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) {
            let now = Date()
            for item in existingItems where item.lastPathComponent.hasPrefix(".staging-") {
                let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let mtime = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
                if now.timeIntervalSince(mtime) > 60 {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }

        let sDir = inboxDir.appendingPathComponent(".staging-\(batchId)", isDirectory: true)
        try? FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
        self.stagingDir = sDir

        let group = DispatchGroup()
        let entriesLock = NSLock()
        var entries: [(index: Int, entry: BatchManifest.Entry)] = []

        for (index, provider) in providers.enumerated() {
            group.enter()
            extractProvider(provider, index: index, into: sDir) { entry in
                if let entry = entry {
                    entriesLock.lock()
                    entries.append((index, entry))
                    entriesLock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.isPreparing = false
            self.headerSpinner.stopAnimating()
            let sorted = entries.sorted { $0.index < $1.index }.map { $0.entry }
            self.stagedEntries = sorted
            self.tableView.reloadData()

            guard !sorted.isEmpty else {
                try? FileManager.default.removeItem(at: sDir)
                self.stagingDir = nil
                self.subtitleLabel.text = "无可用文件"
                self.showStatus(text: "未能读取到有效的文件内容", style: .error, progress: nil, showAbort: false)
                return
            }

            if sorted.count == 1 {
                self.subtitleLabel.text = "1 个文件：\(sorted[0].originalName)"
            } else {
                self.subtitleLabel.text = "共 \(sorted.count) 个文件：\(sorted[0].originalName) 等"
            }
        }
    }

    private func tryDirectSaveToDefaultFolder(
        fromTempUrl tempUrl: URL,
        originalName: String,
        groupUrl: URL
    ) -> (savedName: String, locationLabel: String)? {
        let cleanName = sanitizeIncomingFileName(originalName)

        // 1. 优先尝试外部安全作用域书签目录（LC 绑定目录）
        let lcBmUrl = groupUrl.appendingPathComponent("lc_folder_bookmark.dat")
        if let bmData = try? Data(contentsOf: lcBmUrl), !bmData.isEmpty {
            var isStale = false
            if let rootUrl = try? URL(
                resolvingBookmarkData: bmData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = rootUrl.startAccessingSecurityScopedResource()
                defer { if accessed { rootUrl.stopAccessingSecurityScopedResource() } }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: rootUrl.path, isDirectory: &isDir), isDir.boolValue {
                    let targetDir = ensureMFilesSubdirectory(under: rootUrl)
                    let destUrl = uniqueFileUrl(in: targetDir, fileName: cleanName)
                    if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                        let label = (rootUrl.standardizedFileURL == targetDir.standardizedFileURL)
                            ? rootUrl.lastPathComponent
                            : "\(rootUrl.lastPathComponent)/\(targetDir.lastPathComponent)"
                        return (destUrl.lastPathComponent, label)
                    }
                }
            }
        }

        // 2. 尝试通过宿主 Documents 书签写入（我的iPhone/传送门）
        let hostBmUrl = groupUrl.appendingPathComponent("host_documents_bookmark.dat")
        if let bmData = try? Data(contentsOf: hostBmUrl), !bmData.isEmpty {
            var isStale = false
            if let docsUrl = try? URL(
                resolvingBookmarkData: bmData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = docsUrl.startAccessingSecurityScopedResource()
                defer { if accessed { docsUrl.stopAccessingSecurityScopedResource() } }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: docsUrl.path, isDirectory: &isDir), isDir.boolValue {
                    let destUrl = uniqueFileUrl(in: docsUrl, fileName: cleanName)
                    if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                        return (destUrl.lastPathComponent, "我的iPhone/传送门")
                    }
                }
            }
        }

        // 3. 尝试直接写入宿主 Documents 路径（TrollStore 全权限场景）
        let markerUrl = groupUrl.appendingPathComponent("host_documents_path.txt")
        if let rawPath = try? String(contentsOf: markerUrl, encoding: .utf8) {
            let docsPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if !docsPath.isEmpty,
               FileManager.default.fileExists(atPath: docsPath, isDirectory: &isDir),
               isDir.boolValue {
                let docsUrl = URL(fileURLWithPath: docsPath, isDirectory: true)
                let destUrl = uniqueFileUrl(in: docsUrl, fileName: cleanName)
                if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                    return (destUrl.lastPathComponent, "我的iPhone/传送门")
                }
            }
        }

        return nil
    }

    private func ensureMFilesSubdirectory(under rootUrl: URL) -> URL {
        if rootUrl.lastPathComponent.caseInsensitiveCompare("MFiles") == .orderedSame {
            return rootUrl
        }
        let sub = rootUrl.appendingPathComponent("MFiles", isDirectory: true)
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDir) || !isDir.boolValue {
            try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        }
        return sub
    }

    private func writeCoordinatedFile(from srcUrl: URL, to destUrl: URL) -> Bool {
        var coordError: NSError?
        var writeOk = false
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: destUrl, options: .forReplacing, error: &coordError) { target in
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: srcUrl, to: target)
                try? FileManager.default.removeItem(at: srcUrl)
                writeOk = true
            } catch {
                writeOk = false
            }
        }
        return writeOk && coordError == nil
    }

    private func recordShareLog(_ message: String, groupUrl: URL) {
        let logsDir = groupUrl.appendingPathComponent("ShareLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let ts = String(format: "%.6f", Date().timeIntervalSince1970)
        let logFile = logsDir.appendingPathComponent("\(ts)_\(UUID().uuidString).txt")
        try? message.write(to: logFile, atomically: true, encoding: .utf8)
    }

    private func sanitizeIncomingFileName(_ baseName: String) -> String {
        var clean = baseName.isEmpty ? "received.bin" : baseName
        if clean.hasPrefix(".") {
            let trimmed = String(clean.drop(while: { $0 == "." }))
            clean = trimmed.isEmpty ? "dotfile.bin" : "_.\(trimmed)"
        }
        return clean
    }

    private func uniqueFileUrl(in directory: URL, fileName: String) -> URL {
        var url = directory.appendingPathComponent(fileName)
        var idx = 1
        while FileManager.default.fileExists(atPath: url.path) {
            let stem = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            let next = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            url = directory.appendingPathComponent(next)
            idx += 1
        }
        return url
    }

    private func extractProvider(
        _ provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        let registered = provider.registeredTypeIdentifiers
        let hasFileUrl = registered.contains { id in
            id == UTType.fileURL.identifier || UTType(id)?.conforms(to: .fileURL) == true
        }
        let webUrlTypeId = registered.first { id in
            guard id != UTType.fileURL.identifier, UTType(id)?.conforms(to: .fileURL) != true else {
                return false
            }
            return id == UTType.url.identifier || UTType(id)?.conforms(to: .url) == true
        }

        // 桌面长按“分享App”或浏览器分享链接时，优先提取 URL 文本生成 <yyyyMMddHHmmssSSS>.txt
        if !hasFileUrl, let urlType = webUrlTypeId {
            loadWebUrlText(provider: provider, urlTypeId: urlType, index: index, into: stagingDir, completion: completion)
            return
        }

        if let concreteTypeId = selectConcreteDataTypeIdentifier(for: provider) {
            provider.loadFileRepresentation(forTypeIdentifier: concreteTypeId) { url, _ in
                if let srcUrl = url {
                    let accessed = srcUrl.startAccessingSecurityScopedResource()
                    defer { if accessed { srcUrl.stopAccessingSecurityScopedResource() } }

                    let originalName = self.resolveFileName(provider: provider, fileUrl: srcUrl, index: index)
                    let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
                    let destUrl = stagingDir.appendingPathComponent(stagedName)
                    do {
                        try FileManager.default.copyItem(at: srcUrl, to: destUrl)
                        completion(BatchManifest.Entry(stagedName: stagedName, originalName: originalName))
                        return
                    } catch {
                        // 继续尝试 file-url 解包或 UIImage / 文本兜底
                    }
                }
                self.extractFromFileURLOrImage(provider: provider, index: index, into: stagingDir, completion: completion)
            }
        } else {
            extractFromFileURLOrImage(provider: provider, index: index, into: stagingDir, completion: completion)
        }
    }

    private func loadWebUrlText(
        provider: NSItemProvider,
        urlTypeId: String,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        provider.loadItem(forTypeIdentifier: urlTypeId, options: nil) { item, _ in
            var urlString: String?
            if let url = item as? URL {
                urlString = url.absoluteString
            } else if let nsUrl = item as? NSURL {
                urlString = nsUrl.absoluteString
            } else if let str = item as? String {
                urlString = str
            } else if let data = item as? Data {
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
                   let first = plist.first as? String {
                    urlString = first
                } else {
                    urlString = String(data: data, encoding: .utf8)
                }
            }

            let trimmed = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty, let entry = self.writeTextEntry(trimmed, index: index, into: stagingDir) {
                completion(entry)
                return
            }
            self.extractFromFileURLOrImage(provider: provider, index: index, into: stagingDir, completion: completion)
        }
    }

    private func selectConcreteDataTypeIdentifier(for provider: NSItemProvider) -> String? {
        let registered = provider.registeredTypeIdentifiers
        let nonUrlTypes = registered.filter { id in
            if id == UTType.fileURL.identifier || id == UTType.url.identifier {
                return false
            }
            if let ut = UTType(id), ut.conforms(to: .url) {
                return false
            }
            return true
        }
        if let movieId = nonUrlTypes.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return movieId
        }
        if let imageId = nonUrlTypes.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            return imageId
        }
        if let dataId = nonUrlTypes.first(where: { id in
            if let ut = UTType(id) {
                return !ut.conforms(to: .plainText)
            }
            return true
        }) {
            return dataId
        }
        return nil
    }

    private func extractFromFileURLOrImage(
        provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        let fileUrlTypeId = provider.registeredTypeIdentifiers.first(where: { id in
            id == UTType.fileURL.identifier || UTType(id)?.conforms(to: .fileURL) == true
        })

        if let urlType = fileUrlTypeId {
            provider.loadItem(forTypeIdentifier: urlType, options: nil) { item, _ in
                if let resolvedUrl = self.unwrapFileURL(from: item) {
                    if resolvedUrl.isFileURL {
                        let accessed = resolvedUrl.startAccessingSecurityScopedResource()
                        defer { if accessed { resolvedUrl.stopAccessingSecurityScopedResource() } }

                        let originalName = self.resolveFileName(provider: provider, fileUrl: resolvedUrl, index: index)
                        let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
                        let destUrl = stagingDir.appendingPathComponent(stagedName)
                        do {
                            try FileManager.default.copyItem(at: resolvedUrl, to: destUrl)
                            completion(BatchManifest.Entry(stagedName: stagedName, originalName: originalName))
                            return
                        } catch {
                            // 继续尝试 UIImage / 文本兜底
                        }
                    } else if let entry = self.writeTextEntry(resolvedUrl.absoluteString, index: index, into: stagingDir) {
                        completion(entry)
                        return
                    }
                }
                self.fallbackLoadImageOrText(provider: provider, index: index, into: stagingDir, completion: completion)
            }
        } else {
            fallbackLoadImageOrText(provider: provider, index: index, into: stagingDir, completion: completion)
        }
    }

    private func unwrapFileURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let nsUrl = item as? NSURL { return nsUrl as URL }
        if let str = item as? String { return URL(string: str) }
        if let data = item as? Data {
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
               let firstStr = plist.first as? String {
                return URL(string: firstStr)
            }
            if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                return URL(string: str)
            }
        }
        return nil
    }

    private func fallbackLoadImageOrText(
        provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        if provider.canLoadObject(ofClass: UIImage.self) {
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                autoreleasepool {
                    if let image = object as? UIImage,
                       let jpegData = image.jpegData(compressionQuality: 0.95) {
                        let base = (provider.suggestedName?.isEmpty == false) ? provider.suggestedName! : "IMG_\(index + 1)"
                        let originalName = (base as NSString).pathExtension.isEmpty ? "\(base).jpg" : base
                        let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
                        let destUrl = stagingDir.appendingPathComponent(stagedName)
                        if (try? jpegData.write(to: destUrl, options: .atomic)) != nil {
                            completion(BatchManifest.Entry(stagedName: stagedName, originalName: originalName))
                            return
                        }
                    }
                    self.fallbackLoadPlainText(provider: provider, index: index, into: stagingDir, completion: completion)
                }
            }
            return
        }
        fallbackLoadPlainText(provider: provider, index: index, into: stagingDir, completion: completion)
    }

    private func fallbackLoadPlainText(
        provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        let textTypeId = provider.registeredTypeIdentifiers.first(where: { id in
            id == UTType.plainText.identifier || UTType(id)?.conforms(to: .plainText) == true
        })
        guard let txtType = textTypeId else {
            completion(nil)
            return
        }
        provider.loadItem(forTypeIdentifier: txtType, options: nil) { item, _ in
            var textValue: String?
            if let str = item as? String {
                textValue = str
            } else if let attr = item as? NSAttributedString {
                textValue = attr.string
            } else if let data = item as? Data {
                textValue = String(data: data, encoding: .utf8)
            } else if let url = item as? URL {
                textValue = url.absoluteString
            }

            let trimmed = textValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else {
                completion(nil)
                return
            }
            completion(self.writeTextEntry(trimmed, index: index, into: stagingDir))
        }
    }

    private func makeUniqueTimestampTxtName() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMddHHmmssSSS"
        let stamp = fmt.string(from: Date())

        textNameLock.lock()
        defer { textNameLock.unlock() }
        var candidate = "\(stamp).txt"
        var seq = 2
        while usedTextFileNames.contains(candidate) {
            candidate = "\(stamp)_\(seq).txt"
            seq += 1
        }
        usedTextFileNames.insert(candidate)
        return candidate
    }

    private func writeTextEntry(_ content: String, index: Int, into stagingDir: URL) -> BatchManifest.Entry? {
        guard let data = content.data(using: .utf8) else { return nil }
        let originalName = makeUniqueTimestampTxtName()
        let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
        let destUrl = stagingDir.appendingPathComponent(stagedName)
        do {
            try data.write(to: destUrl, options: .atomic)
            return BatchManifest.Entry(stagedName: stagedName, originalName: originalName)
        } catch {
            return nil
        }
    }

    private func resolveFileName(provider: NSItemProvider, fileUrl: URL, index: Int) -> String {
        let urlName = fileUrl.lastPathComponent
        let ext = fileUrl.pathExtension
        let genericNames: Set<String> = ["文件URL", "檔案URL", "File URL", "URL", "data", "item"]

        if let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty,
           !genericNames.contains(suggested) {
            let safeSuggested = (suggested as NSString).lastPathComponent
            if !(safeSuggested as NSString).pathExtension.isEmpty {
                return safeSuggested
            }
            if !urlName.isEmpty && !genericNames.contains(urlName) {
                return urlName
            }
            return ext.isEmpty ? safeSuggested : "\(safeSuggested).\(ext)"
        }

        if !urlName.isEmpty && !genericNames.contains(urlName) {
            return urlName
        }
        return ext.isEmpty ? "shared_\(index + 1).bin" : "shared_\(index + 1).\(ext)"
    }

    private func openHostApp(completion: @escaping () -> Void) {
        guard let url = URL(string: "mfiles://share-import") else {
            completion()
            return
        }
        var done = false
        let finishOnce = {
            guard !done else { return }
            done = true
            completion()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            finishOnce()
        }
        let selector = #selector(URLOpeningApplication.open(_:options:completionHandler:))
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector), let app = current as? AnyObject {
                app.open(url, options: [:]) { _ in
                    finishOnce()
                }
                return
            }
            responder = current.next
        }
        finishOnce()
    }

    private func releaseTempBookmarks() {
        for u in activeTempBookmarks {
            u.stopAccessingSecurityScopedResource()
        }
        activeTempBookmarks.removeAll()
    }

    @objc private func handleManualClose() {
        guard !isBusy else { return }
        isFinished = true
        isSendAborted = true
        stopLanDiscovery()
        cancelActiveTransferTransport()
        cleanupStagingDirectory()
        cleanupExtensionTempDirectory()
        completeExtension()
    }

    private func completeExtension() {
        stopLanDiscovery()
        cleanupStagingDirectory()
        cleanupExtensionTempDirectory()
        releaseTempBookmarks()
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
