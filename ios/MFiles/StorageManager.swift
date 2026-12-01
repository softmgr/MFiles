// StorageManager.swift
import Foundation
import MachO
import UIKit
import UniformTypeIdentifiers

enum AppGroupLocator {
    static let defaultGroupId = "group.com.mfiles.transfer"

    static func sharedContainerURL() -> URL? {
        for groupId in candidateGroupIds() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
                return url
            }
        }
        return nil
    }

    private static func candidateGroupIds() -> [String] {
        var ids: [String] = []
        if let embedded = readEmbeddedAppGroups() {
            for g in embedded where !ids.contains(g) {
                ids.append(g)
            }
        }
        if !ids.contains(defaultGroupId) {
            ids.append(defaultGroupId)
        }
        return ids
    }

    private static func readEmbeddedAppGroups() -> [String]? {
        var found: [String] = []
        if let sigGroups = extractGroupsFromCodeSignature() {
            for g in sigGroups where !found.contains(g) { found.append(g) }
        }
        if let secGroups = extractGroupsFromTextSection() {
            for g in secGroups where !found.contains(g) { found.append(g) }
        }
        if let provGroups = extractGroupsFromProvisioningProfile() {
            for g in provGroups where !found.contains(g) { found.append(g) }
        }
        return found.isEmpty ? nil : found
    }

    private static func extractGroupsFromCodeSignature() -> [String]? {
        guard let execUrl = Bundle.main.executableURL,
              let fileData = try? Data(contentsOf: execUrl, options: .mappedIfSafe),
              fileData.count >= 32 else {
            return nil
        }
        // MH_MAGIC_64 (0xfeedfacf)
        guard readUInt32LE(fileData, at: 0) == 0xfeedfacf else { return nil }
        let ncmds = Int(readUInt32LE(fileData, at: 16))
        var offset = 32

        for _ in 0..<ncmds {
            guard offset + 8 <= fileData.count else { break }
            let cmd = readUInt32LE(fileData, at: offset)
            let cmdSize = Int(readUInt32LE(fileData, at: offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= fileData.count else { break }

            // LC_CODE_SIGNATURE (0x1d)
            if cmd == 0x1d && cmdSize >= 16 {
                let dataOff = Int(readUInt32LE(fileData, at: offset + 8))
                let dataSize = Int(readUInt32LE(fileData, at: offset + 12))
                guard dataOff >= 0, dataSize >= 12, dataOff + dataSize <= fileData.count else { break }
                let sigBlob = fileData.subdata(in: dataOff..<(dataOff + dataSize))

                // CSMAGIC_EMBEDDED_SIGNATURE (0xfade0cc0)
                guard readUInt32BE(sigBlob, at: 0) == 0xfade0cc0 else { break }
                let count = Int(readUInt32BE(sigBlob, at: 8))
                guard count > 0, count <= 32, 12 + count * 8 <= sigBlob.count else { break }

                for i in 0..<count {
                    let slotOffset = Int(readUInt32BE(sigBlob, at: 12 + i * 8 + 4))
                    guard slotOffset >= 0, slotOffset + 8 <= sigBlob.count else { continue }
                    let blobMagic = readUInt32BE(sigBlob, at: slotOffset)
                    let blobLen = Int(readUInt32BE(sigBlob, at: slotOffset + 4))
                    // CSMAGIC_EMBEDDED_ENTITLEMENTS (0xfade7171)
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
        guard let provUrl = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: provUrl),
              let content = String(data: raw, encoding: .isoLatin1),
              let startRange = content.range(of: "<plist"),
              let endRange = content.range(of: "</plist>") else {
            return nil
        }
        let xmlString = String(content[startRange.lowerBound..<endRange.upperBound])
        guard let xmlData = xmlString.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        var results: [String] = []
        if let entitlements = plist["Entitlements"] as? [String: Any],
           let groups = entitlements["com.apple.security.application-groups"] as? [String] {
            results.append(contentsOf: groups)
        }
        if let teamIds = plist["TeamIdentifier"] as? [String], let teamId = teamIds.first, !teamId.isEmpty {
            let suffixed = "\(defaultGroupId).\(teamId)"
            if !results.contains(suffixed) {
                results.append(suffixed)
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

struct SharedInboxBatchManifest: Codable {
    struct Entry: Codable {
        let stagedName: String
        let originalName: String
    }
    let items: [Entry]
}

final class StorageManager: ObservableObject {
    static let shared = StorageManager()

    /// 当前是否运行在 LiveContainer 容器中
    let isLiveContainer: Bool

    @Published private(set) var hasValidAuthorizedFolder: Bool = false
    @Published private(set) var displayFolderPath: String = "我的iPhone/传送门"
    @Published var showOneTimeBoundBanner: Bool = false

    private let bookmarkKey = "mfiles_lc_folder_bookmark_v1"
    private let bannerDismissedKey = "mfiles_lc_folder_banner_dismissed_v1"
    private let lock = NSLock()
    private let shareImportLock = NSLock()
    private var cachedBookmarkData: Data?

    private init() {
        let inLC = Self.detectLiveContainer()
        self.isLiveContainer = inLC
        if inLC {
            self.cachedBookmarkData = Self.loadPersistedBookmark()
            self.refreshAuthorizationState()
        } else {
            self.hasValidAuthorizedFolder = true
            self.displayFolderPath = "我的iPhone/传送门"
            Self.syncHostDocumentsPathToAppGroup()
        }
    }

    // MARK: - 同步默认目录配置至 App Group（供 Share.appex 直接写入）

    private static func syncHostDocumentsPathToAppGroup() {
        guard let groupUrl = AppGroupLocator.sharedContainerURL() else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let markerUrl = groupUrl.appendingPathComponent("host_documents_path.txt")
        try? docs.path.write(to: markerUrl, atomically: true, encoding: .utf8)
        if let bm = try? docs.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            let bmUrl = groupUrl.appendingPathComponent("host_documents_bookmark.dat")
            try? bm.write(to: bmUrl, options: .atomic)
        }
        let labelUrl = groupUrl.appendingPathComponent("default_save_label.txt")
        try? "我的iPhone/传送门".write(to: labelUrl, atomically: true, encoding: .utf8)
    }

    private static func syncBookmarkToAppGroup(_ data: Data, displayLabel: String) {
        guard let groupUrl = AppGroupLocator.sharedContainerURL() else { return }
        let bmUrl = groupUrl.appendingPathComponent("lc_folder_bookmark.dat")
        try? data.write(to: bmUrl, options: .atomic)
        let labelUrl = groupUrl.appendingPathComponent("default_save_label.txt")
        try? displayLabel.write(to: labelUrl, atomically: true, encoding: .utf8)
    }

    // MARK: - LiveContainer 环境检测

    private static func detectLiveContainer() -> Bool {
        // 1. 宿主 ObjC 运行时类检测
        let hostClasses = ["LCSharedUtils", "LCAppInfo", "LCMachOUtils"]
        if hostClasses.contains(where: { NSClassFromString($0) != nil }) {
            return true
        }
        // 2. LC 注入的进程环境变量
        if ProcessInfo.processInfo.environment.keys.contains(where: { $0.hasPrefix("LC_") }) {
            return true
        }
        // 3. 沙盒路径嵌套特征（含开启「共享 App」时的 AppGroup 路径）
        let home = NSHomeDirectory()
        let bundle = Bundle.main.bundlePath
        if home.contains("LiveContainer") || home.contains("/Shared/AppGroup/") || bundle.contains("LiveContainer") {
            return true
        }
        // 4. dyld 加载镜像列表检测
        let count = _dyld_image_count()
        for i in 0..<count {
            if let cName = _dyld_get_image_name(i) {
                let name = String(cString: cName)
                if name.contains("LiveContainer") || name.contains("TweakLoader") {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 书签持久化存储（原子文件 + UserDefaults + AppGroup 三写）

    private static var bookmarkFileUrl: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("mfiles_lc_bookmark.dat")
    }

    private static func loadPersistedBookmark() -> Data? {
        if let fileUrl = bookmarkFileUrl,
           let fileData = try? Data(contentsOf: fileUrl),
           !fileData.isEmpty {
            return fileData
        }
        if let udData = UserDefaults.standard.data(forKey: "mfiles_lc_folder_bookmark_v1"),
           !udData.isEmpty {
            return udData
        }
        if let groupUrl = AppGroupLocator.sharedContainerURL(),
           let grpData = try? Data(contentsOf: groupUrl.appendingPathComponent("lc_folder_bookmark.dat")),
           !grpData.isEmpty {
            return grpData
        }
        return nil
    }

    private func persistBookmarkData(_ data: Data, displayLabel: String) {
        lock.lock()
        cachedBookmarkData = data
        lock.unlock()

        if let fileUrl = Self.bookmarkFileUrl {
            try? data.write(to: fileUrl, options: .atomic)
        }
        Self.syncBookmarkToAppGroup(data, displayLabel: displayLabel)
        UserDefaults.standard.set(data, forKey: bookmarkKey)
        UserDefaults.standard.synchronize()
    }

    private func updateUIState(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // MARK: - 书签校验与目录授权

    func refreshAuthorizationState() {
        guard isLiveContainer else {
            Self.syncHostDocumentsPathToAppGroup()
            return
        }
        lock.lock()
        var data = cachedBookmarkData
        if data == nil {
            data = Self.loadPersistedBookmark()
            cachedBookmarkData = data
        }
        lock.unlock()

        guard let bmData = data else {
            updateUIState {
                self.hasValidAuthorizedFolder = false
                self.displayFolderPath = "未绑定外部目录"
            }
            return
        }

        guard let rootUrl = resolveBookmark(bmData) else {
            updateUIState {
                self.hasValidAuthorizedFolder = false
                self.displayFolderPath = "授权目录已失效"
            }
            return
        }

        let accessed = rootUrl.startAccessingSecurityScopedResource()
        defer {
            if accessed { rootUrl.stopAccessingSecurityScopedResource() }
        }

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: rootUrl.path, isDirectory: &isDir) && isDir.boolValue
        if !exists {
            updateUIState {
                self.hasValidAuthorizedFolder = false
                self.displayFolderPath = "授权目录已失效"
            }
            return
        }

        let targetDir = ensureMFilesSubdirectory(under: rootUrl)
        let label = formatDisplayPath(rootUrl: rootUrl, targetDir: targetDir)
        let dismissed = UserDefaults.standard.bool(forKey: bannerDismissedKey)
        Self.syncBookmarkToAppGroup(bmData, displayLabel: label)

        updateUIState {
            self.hasValidAuthorizedFolder = true
            self.displayFolderPath = label
            self.showOneTimeBoundBanner = !dismissed
        }
    }

    /// 保存用户在系统目录选择器中选定的父目录，并自动创建 MFiles 子目录
    @discardableResult
    func saveAuthorizedRootFolder(_ pickedUrl: URL) -> Bool {
        let accessed = pickedUrl.startAccessingSecurityScopedResource()
        defer {
            if accessed { pickedUrl.stopAccessingSecurityScopedResource() }
        }

        do {
            // iOS 上必须使用空选项 [] 才能持久化安全作用域权限（.minimalBookmark 会剥离跨重启权限）
            let bmData: Data
            if let fullData = try? pickedUrl.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                bmData = fullData
            } else {
                bmData = try pickedUrl.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }

            let targetDir = ensureMFilesSubdirectory(under: pickedUrl)
            let label = formatDisplayPath(rootUrl: pickedUrl, targetDir: targetDir)

            persistBookmarkData(bmData, displayLabel: label)
            UserDefaults.standard.set(false, forKey: bannerDismissedKey)
            UserDefaults.standard.synchronize()

            // 若授权前有暂存在容器 Documents 的文件，自动迁移到外部 MFiles 目录
            migratePendingFallbackFiles(to: targetDir)

            updateUIState {
                self.hasValidAuthorizedFolder = true
                self.displayFolderPath = label
                self.showOneTimeBoundBanner = true
            }
            return true
        } catch {
            return false
        }
    }

    func dismissOneTimeBanner() {
        UserDefaults.standard.set(true, forKey: bannerDismissedKey)
        UserDefaults.standard.synchronize()
        updateUIState {
            self.showOneTimeBoundBanner = false
        }
    }

    /// 获取尚未迁移到外部目录的容器内暂存文件列表
    func getPendingFallbackFiles() -> [URL] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let items = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { url in
            var isDir: ObjCBool = false
            return url.pathExtension != "mfiles_part_tmp"
                && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                && !isDir.boolValue
        }
    }

    // MARK: - Share Extension 日志同步与兜底队列导入

    @discardableResult
    func importPendingSharedBatches(onLog: ((String) -> Void)? = nil) -> Int {
        shareImportLock.lock()
        defer { shareImportLock.unlock() }

        guard let groupUrl = AppGroupLocator.sharedContainerURL() else { return 0 }
        var importedTotal = 0

        // 1. 消费 Share.appex 操作后留下的日志记录
        let logsDir = groupUrl.appendingPathComponent("ShareLogs", isDirectory: true)
        if let logFiles = try? FileManager.default.contentsOfDirectory(
            at: logsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let sortedLogs = logFiles.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for lf in sortedLogs {
                if let text = try? String(contentsOf: lf, encoding: .utf8), !text.isEmpty {
                    onLog?(text)
                    importedTotal += 1
                }
                try? FileManager.default.removeItem(at: lf)
            }
        }

        // 2. 处理回退到 ShareInbox 队列的待导入文件
        let inboxUrl = groupUrl.appendingPathComponent("ShareInbox", isDirectory: true)
        guard let batchDirs = try? FileManager.default.contentsOfDirectory(
            at: inboxUrl,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return importedTotal
        }

        for batchDir in batchDirs where !batchDir.lastPathComponent.hasPrefix(".staging-") {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: batchDir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let manifestUrl = batchDir.appendingPathComponent("manifest.json")
            var entries: [SharedInboxBatchManifest.Entry] = []

            if let data = try? Data(contentsOf: manifestUrl),
               let manifest = try? JSONDecoder().decode(SharedInboxBatchManifest.self, from: data) {
                entries = manifest.items
            } else if let rawFiles = try? FileManager.default.contentsOfDirectory(at: batchDir, includingPropertiesForKeys: nil) {
                entries = rawFiles
                    .filter { $0.lastPathComponent != "manifest.json" }
                    .map { SharedInboxBatchManifest.Entry(stagedName: $0.lastPathComponent, originalName: $0.lastPathComponent) }
            }

            for entry in entries {
                let stagedFileUrl = batchDir.appendingPathComponent(entry.stagedName)
                guard FileManager.default.fileExists(atPath: stagedFileUrl.path) else { continue }
                if let saved = commitReceivedFile(
                    fromTempUrl: stagedFileUrl,
                    originalName: entry.originalName,
                    onLog: onLog
                ) {
                    importedTotal += 1
                    onLog?("已从系统分享保存至「文件」（\(saved.locationLabel)）：\(saved.savedName)")
                }
            }

            try? FileManager.default.removeItem(at: batchDir)
        }
        return importedTotal
    }

    // MARK: - 临时文件与 ShareInbox 过期缓存清理

    /// 清理 App Group 下 ShareInbox 中残留的 .staging-* 临时目录及超时未消费的过期批次
    func cleanupExpiredShareInbox() {
        guard let groupUrl = AppGroupLocator.sharedContainerURL() else { return }
        let inboxUrl = groupUrl.appendingPathComponent("ShareInbox", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: inboxUrl,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) else { return }

        let now = Date()
        for item in items {
            let name = item.lastPathComponent
            let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let mtime = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
            let age = now.timeIntervalSince(mtime)

            if name.hasPrefix(".staging-") {
                // 超过 10 秒的 .staging-* 均为历史中断/已结束分享残留，直接清理
                if age > 10 {
                    try? FileManager.default.removeItem(at: item)
                }
            } else if age > 3600 {
                // 超过 1 小时仍未被导入的异常残留目录/文件一并清理
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    /// 清理应用沙盒 tmp 目录（olderThanSeconds <= 0 表示冷启动全量清空）
    func cleanupTemporaryDirectory(olderThanSeconds: TimeInterval = 0) {
        let tmpDir = FileManager.default.temporaryDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) else { return }

        let now = Date()
        for item in items {
            if olderThanSeconds <= 0 {
                try? FileManager.default.removeItem(at: item)
            } else {
                let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let mtime = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
                if now.timeIntervalSince(mtime) > olderThanSeconds {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    /// 立即删除指定临时文件 URL（用于文件选择器拷贝到 tmp 后的即时清理）
    func cleanupTempFileUrls(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let tmpDir = FileManager.default.temporaryDirectory.standardizedFileURL
        let tmpPrefix = tmpDir.path
        for u in urls {
            let stdUrl = u.standardizedFileURL
            guard stdUrl.path.hasPrefix(tmpPrefix) else { continue }
            try? FileManager.default.removeItem(at: stdUrl)
            // 若所在父目录为 tmp 下的子目录（如 *-Inbox）且已空，顺带移除空目录
            let parent = stdUrl.deletingLastPathComponent()
            if parent.path != tmpPrefix && parent.path.hasPrefix(tmpPrefix) {
                if let contents = try? FileManager.default.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
                    try? FileManager.default.removeItem(at: parent)
                }
            }
        }
    }

    // MARK: - 接收文件统一落盘入口

    /// 将临时区接收完毕的文件写入最终目标目录（兼容原生 Documents 与 LC 外部安全作用域目录）
    func commitReceivedFile(
        fromTempUrl tempUrl: URL,
        originalName: String,
        onLog: ((String) -> Void)? = nil
    ) -> (savedName: String, locationLabel: String)? {
        let sanitizedName = sanitizeIncomingFileName(originalName, onLog: onLog)

        // 1. 原生环境：直接写入 App 自身 Documents
        if !isLiveContainer {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
            let destUrl = uniqueFileUrl(in: docs, fileName: sanitizedName)
            do {
                try FileManager.default.moveItem(at: tempUrl, to: destUrl)
                return (destUrl.lastPathComponent, "我的iPhone/传送门")
            } catch {
                try? FileManager.default.removeItem(at: tempUrl)
                return nil
            }
        }

        // 2. LC 环境：解析书签并写入用户授权的 <目录>/MFiles
        lock.lock()
        var bmData = cachedBookmarkData
        if bmData == nil {
            bmData = Self.loadPersistedBookmark()
            cachedBookmarkData = bmData
        }
        lock.unlock()

        if let data = bmData, let rootUrl = resolveBookmark(data) {
            let accessed = rootUrl.startAccessingSecurityScopedResource()
            defer {
                if accessed { rootUrl.stopAccessingSecurityScopedResource() }
            }

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: rootUrl.path, isDirectory: &isDir), isDir.boolValue {
                let targetDir = ensureMFilesSubdirectory(under: rootUrl)
                let destUrl = uniqueFileUrl(in: targetDir, fileName: sanitizedName)
                let label = formatDisplayPath(rootUrl: rootUrl, targetDir: targetDir)

                if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                    return (destUrl.lastPathComponent, label)
                }
            }
        }

        // 3. 兜底：若用户在 LC 中尚未授权外部目录，先暂存至容器 Documents 避免丢包，并提示绑定
        updateUIState {
            self.hasValidAuthorizedFolder = false
        }
        let fallbackDocs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: fallbackDocs, withIntermediateDirectories: true)
        let fallbackUrl = uniqueFileUrl(in: fallbackDocs, fileName: sanitizedName)
        do {
            try FileManager.default.moveItem(at: tempUrl, to: fallbackUrl)
            onLog?("提示：尚未绑定「文件」外部目录，文件已暂存至容器内部，请点击上方提示绑定目录")
            return (fallbackUrl.lastPathComponent, "LC容器内部暂存")
        } catch {
            try? FileManager.default.removeItem(at: tempUrl)
            return nil
        }
    }

    // MARK: - 内部辅助方法

    private func resolveBookmark(_ data: Data) -> URL? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        if isStale {
            let accessed = url.startAccessingSecurityScopedResource()
            let refreshed = (try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )) ?? (try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ))
            if let newData = refreshed {
                let targetDir = ensureMFilesSubdirectory(under: url)
                let label = formatDisplayPath(rootUrl: url, targetDir: targetDir)
                persistBookmarkData(newData, displayLabel: label)
            }
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    private func ensureMFilesSubdirectory(under rootUrl: URL) -> URL {
        // 如果用户直接选中了名为 MFiles 的目录，则不再套娃创建 MFiles/MFiles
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

    private func formatDisplayPath(rootUrl: URL, targetDir: URL) -> String {
        let rootName = rootUrl.lastPathComponent
        if rootUrl.standardizedFileURL == targetDir.standardizedFileURL {
            return rootName
        }
        return "\(rootName)/\(targetDir.lastPathComponent)"
    }

    /// 使用 NSFileCoordinator 写入外部目录，确保系统「文件」App 实时刷新可见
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

    private func migratePendingFallbackFiles(to targetDir: URL) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let items = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items where item.pathExtension != "mfiles_part_tmp" {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir), !isDir.boolValue {
                let dest = uniqueFileUrl(in: targetDir, fileName: item.lastPathComponent)
                _ = writeCoordinatedFile(from: item, to: dest)
            }
        }
    }

    private func sanitizeIncomingFileName(_ baseName: String, onLog: ((String) -> Void)?) -> String {
        var clean = baseName.isEmpty ? "received.bin" : baseName
        // iOS 「文件」 会自动隐藏以 "." 开头的文件，自动转为 "_." 前缀
        if clean.hasPrefix(".") {
            let trimmed = String(clean.drop(while: { $0 == "." }))
            clean = trimmed.isEmpty ? "dotfile.bin" : "_.\(trimmed)"
            onLog?("已自动将隐藏文件“\(baseName)”重命名为“\(clean)”以便在「文件」中查看")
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
}
