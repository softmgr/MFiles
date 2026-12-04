// HistoryDatabase.swift
import Foundation
import SQLite3
import MachO

enum AppGroupLocator {
    static let defaultGroupId = "group.com.mfiles.transfer"
    private static let cacheLock = NSLock()
    private static var cachedContainerURL: URL?

    static func sharedContainerURL() -> URL? {
        cacheLock.lock()
        if let cached = cachedContainerURL {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let fm = FileManager.default
        for groupId in candidateGroupIds() {
            guard !groupId.isEmpty,
                  let url = fm.containerURL(forSecurityApplicationGroupIdentifier: groupId) else {
                continue
            }
            if verifyContainerWritable(url) {
                cacheLock.lock()
                cachedContainerURL = url
                cacheLock.unlock()
                return url
            }
        }
        return nil
    }

    /// 通过实际创建 ShareInbox 子目录并写入/删除探针文件验证沙盒权限（避开 isWritableFile 在 .appex 中的 POSIX access 误判）
    private static func verifyContainerWritable(_ containerUrl: URL) -> Bool {
        let fm = FileManager.default
        let inboxDir = containerUrl.appendingPathComponent("ShareInbox", isDirectory: true)
        do {
            if !fm.fileExists(atPath: inboxDir.path) {
                try fm.createDirectory(at: inboxDir, withIntermediateDirectories: true, attributes: nil)
            }
            let probe = inboxDir.appendingPathComponent(".probe_\(UUID().uuidString)")
            try Data([0x01]).write(to: probe, options: .atomic)
            try? fm.removeItem(at: probe)
            return true
        } catch {
            return false
        }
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
        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !ids.contains(trimmed) {
                ids.append(trimmed)
            }
        }

        if let embedded = readEmbeddedAppGroups() {
            for g in embedded {
                appendUnique(g)
            }
        }

        // 从 Bundle Identifier 推导 SideStore Team ID（先剥离 .ShareExtension 后缀）
        if var bundleId = Bundle.main.bundleIdentifier {
            if bundleId.hasSuffix(".ShareExtension") {
                bundleId = String(bundleId.dropLast(".ShareExtension".count))
            }
            let basePrefix = "com.mfiles.transfer."
            if bundleId.hasPrefix(basePrefix) {
                let teamSuffix = String(bundleId.dropFirst(basePrefix.count))
                if !teamSuffix.isEmpty && !teamSuffix.contains(".") {
                    appendUnique("\(defaultGroupId).\(teamSuffix)")
                    appendUnique("\(teamSuffix).\(defaultGroupId)")
                }
            }
        }

        appendUnique(defaultGroupId)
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

        var sliceOffset = 0
        var sliceSize = fileData.count
        let topMagicBE = readUInt32BE(fileData, at: 0)
        if topMagicBE == 0xcafebabe { // FAT_MAGIC
            let nfat = Int(readUInt32BE(fileData, at: 4))
            var foundArm64 = false
            for i in 0..<min(nfat, 16) {
                let archBase = 8 + i * 20
                guard archBase + 20 <= fileData.count else { break }
                let cpuType = readUInt32BE(fileData, at: archBase)
                let off = Int(readUInt32BE(fileData, at: archBase + 8))
                let sz = Int(readUInt32BE(fileData, at: archBase + 12))
                if off > 0, sz > 32, off + sz <= fileData.count {
                    if cpuType == 0x0100000c { // CPU_TYPE_ARM64
                        sliceOffset = off
                        sliceSize = sz
                        foundArm64 = true
                        break
                    } else if !foundArm64 {
                        sliceOffset = off
                        sliceSize = sz
                    }
                }
            }
        }

        // MH_MAGIC_64 (0xfeedfacf)
        guard sliceOffset + 32 <= fileData.count,
              readUInt32LE(fileData, at: sliceOffset) == 0xfeedfacf else {
            return nil
        }
        let ncmds = Int(readUInt32LE(fileData, at: sliceOffset + 16))
        var offset = sliceOffset + 32
        let sliceEnd = min(fileData.count, sliceOffset + sliceSize)

        for _ in 0..<min(ncmds, 256) {
            guard offset + 8 <= sliceEnd else { break }
            let cmd = readUInt32LE(fileData, at: offset)
            let cmdSize = Int(readUInt32LE(fileData, at: offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= sliceEnd else { break }

            // LC_CODE_SIGNATURE (0x1d)
            if cmd == 0x1d && cmdSize >= 16 {
                let dataOff = sliceOffset + Int(readUInt32LE(fileData, at: offset + 8))
                let dataSize = Int(readUInt32LE(fileData, at: offset + 12))
                guard dataOff >= sliceOffset, dataSize >= 12, dataOff + dataSize <= sliceEnd else { break }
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
        var candidateUrls: [URL] = []
        if let mainProv = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            candidateUrls.append(mainProv)
        }
        if Bundle.main.bundleURL.pathExtension == "appex" {
            let hostBundleUrl = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            candidateUrls.append(hostBundleUrl.appendingPathComponent("embedded.mobileprovision"))
        }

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
                for g in groups where !results.contains(g) {
                    results.append(g)
                }
            }
            if let teamIds = plist["TeamIdentifier"] as? [String], let teamId = teamIds.first, !teamId.isEmpty {
                let suffixed = "\(defaultGroupId).\(teamId)"
                if !results.contains(suffixed) {
                    results.append(suffixed)
                }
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

struct TransferHistoryRecord: Identifiable, Hashable {
    let id: Int64
    let createdAt: String
    let timestampMs: Int64
    let category: Int      // 1 = 文件, 2 = 剪贴板
    let direction: Int     // 1 = 接收, 2 = 发送
    let content: String
    let peerName: String
    let peerIp: String
    let filePath: String
    let byteSize: Int64
}

final class HistoryDatabase {
    static let shared = HistoryDatabase()
    static let didChangeNotification = Notification.Name("MFilesHistoryDatabaseDidChange")

    enum Category: Int32 {
        case file = 1
        case clipboard = 2
    }

    enum Direction: Int32 {
        case receive = 1
        case send = 2
    }

    private let maxClipboardBytes = 1024 * 1024 // 1MB = 1048576 bytes
    private let limitClipboard = 20
    private let limitFile = 200

    private let dbQueue = DispatchQueue(label: "com.mfiles.historydb.serial", qos: .utility)
    private var db: OpaquePointer?
    private var isInitialized = false

    private init() {}

    deinit {
        if let handle = db {
            sqlite3_close_v2(handle)
        }
    }

    /// 在程序启动时由独立后台线程调用，创建数据库表并清理超限历史记录
    func initializeInBackground() {
        let thread = Thread { [weak self] in
            self?.dbQueue.sync {
                self?.ensureOpenAndMigratedLocked()
                self?.pruneOldRecordsLocked()
            }
        }
        thread.name = "com.mfiles.historydb.init"
        thread.qualityOfService = .utility
        thread.start()
    }

    func recordFile(
        direction: Direction,
        peerName: String,
        peerIp: String,
        filePath: String,
        byteSize: UInt64
    ) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let createdAt = Self.formatDateTime(ms: nowMs)
        let safePeer = peerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? peerIp : peerName
        let contentText = "设备：\(safePeer) (\(peerIp))\n路径：\(filePath)"
        let clampedSize = byteSize > UInt64(Int64.max) ? Int64.max : Int64(byteSize)

        dbQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureOpenAndMigratedLocked()
            self.insertRecordLocked(
                createdAt: createdAt,
                timestampMs: nowMs,
                category: Category.file.rawValue,
                direction: direction.rawValue,
                content: contentText,
                peerName: safePeer,
                peerIp: peerIp,
                filePath: filePath,
                byteSize: clampedSize
            )
            self.pruneOldRecordsLocked()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }

    func recordClipboard(
        direction: Direction,
        peerName: String,
        peerIp: String,
        text: String
    ) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let createdAt = Self.formatDateTime(ms: nowMs)
        let safePeer = peerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? peerIp : peerName
        let byteLen = text.utf8.count

        let contentText: String
        if byteLen < maxClipboardBytes {
            contentText = text
        } else {
            let mbStr = String(format: "%.2f", Double(byteLen) / (1024.0 * 1024.0))
            contentText = "[剪贴板超过1MB未保存正文] 时间：\(createdAt)，字节长度：\(byteLen) 字节（\(mbStr) MB），字符数：\(text.count)"
        }

        dbQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureOpenAndMigratedLocked()
            self.insertRecordLocked(
                createdAt: createdAt,
                timestampMs: nowMs,
                category: Category.clipboard.rawValue,
                direction: direction.rawValue,
                content: contentText,
                peerName: safePeer,
                peerIp: peerIp,
                filePath: "",
                byteSize: Int64(byteLen)
            )
            self.pruneOldRecordsLocked()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }

    func fetchRecords(category: Category, completion: @escaping ([TransferHistoryRecord]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            self.ensureOpenAndMigratedLocked()
            let rows = self.queryRecordsLocked(category: category.rawValue)
            DispatchQueue.main.async {
                completion(rows)
            }
        }
    }

    func clearRecords(category: Category, completion: (() -> Void)? = nil) {
        dbQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureOpenAndMigratedLocked()
            self.execSqlLocked("DELETE FROM transfer_history WHERE category = \(category.rawValue);")
            self.execSqlLocked("PRAGMA wal_checkpoint(TRUNCATE);")
            self.execSqlLocked("VACUUM;")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
                completion?()
            }
        }
    }

    private func resolveDatabaseURL() -> URL {
        let fm = FileManager.default
        let dbFileName = "mfiles_transfer_history.sqlite"

        // 1. 优先存入动态解析到的 App Group 共享容器目录（兼容 TrollStore 与 SideStore 重签）
        // 2. 若无 App Group（免费 Apple ID），存入私有 Application Support/MFiles，绝不落在 Documents（“我的 iPhone/传送门”）
        let targetDir: URL
        if let groupUrl = AppGroupLocator.sharedContainerURL() {
            targetDir = groupUrl
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let privateDir = appSupport.appendingPathComponent("MFiles", isDirectory: true)
            if !fm.fileExists(atPath: privateDir.path) {
                try? fm.createDirectory(at: privateDir, withIntermediateDirectories: true, attributes: nil)
            }
            targetDir = privateDir
        }

        let targetDbUrl = targetDir.appendingPathComponent(dbFileName)

        // 自动将此前误创建在 Documents（“我的 iPhone/传送门”）下的数据库迁移至目标目录并清理残留
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let legacyDbUrl = docsDir.appendingPathComponent(dbFileName)
        if legacyDbUrl.standardizedFileURL.path != targetDbUrl.standardizedFileURL.path,
           fm.fileExists(atPath: legacyDbUrl.path) {
            let sidecars = ["", "-wal", "-shm"]
            if !fm.fileExists(atPath: targetDbUrl.path) {
                for suffix in sidecars {
                    let src = docsDir.appendingPathComponent(dbFileName + suffix)
                    let dst = targetDir.appendingPathComponent(dbFileName + suffix)
                    if fm.fileExists(atPath: src.path) {
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
            } else {
                for suffix in sidecars {
                    let src = docsDir.appendingPathComponent(dbFileName + suffix)
                    if fm.fileExists(atPath: src.path) {
                        try? fm.removeItem(at: src)
                    }
                }
            }
        }

        return targetDbUrl
    }

    private func ensureOpenAndMigratedLocked() {
        if isInitialized, db != nil { return }
        let dbUrl = resolveDatabaseURL()
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbUrl.path, &handle, flags, nil) != SQLITE_OK {
            if let h = handle { sqlite3_close_v2(h) }
            return
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 3000)
        execSqlLocked("PRAGMA journal_mode=WAL;")
        execSqlLocked("PRAGMA synchronous=NORMAL;")

        let createSql = """
        CREATE TABLE IF NOT EXISTS transfer_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at TEXT NOT NULL,
            timestamp_ms INTEGER NOT NULL,
            category INTEGER NOT NULL,
            direction INTEGER NOT NULL,
            content TEXT NOT NULL,
            peer_name TEXT NOT NULL DEFAULT '',
            peer_ip TEXT NOT NULL DEFAULT '',
            file_path TEXT NOT NULL DEFAULT '',
            byte_size INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_history_cat_ts ON transfer_history (category, timestamp_ms DESC, id DESC);
        """
        execSqlLocked(createSql)
        isInitialized = true
    }

    private func insertRecordLocked(
        createdAt: String,
        timestampMs: Int64,
        category: Int32,
        direction: Int32,
        content: String,
        peerName: String,
        peerIp: String,
        filePath: String,
        byteSize: Int64
    ) {
        guard let handle = db else { return }
        let sql = """
        INSERT INTO transfer_history
        (created_at, timestamp_ms, category, direction, content, peer_name, peer_ip, file_path, byte_size)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        defer { sqlite3_finalize(s) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(s, 1, createdAt, -1, transient)
        sqlite3_bind_int64(s, 2, timestampMs)
        sqlite3_bind_int(s, 3, category)
        sqlite3_bind_int(s, 4, direction)
        sqlite3_bind_text(s, 5, content, -1, transient)
        sqlite3_bind_text(s, 6, peerName, -1, transient)
        sqlite3_bind_text(s, 7, peerIp, -1, transient)
        sqlite3_bind_text(s, 8, filePath, -1, transient)
        sqlite3_bind_int64(s, 9, byteSize)

        _ = sqlite3_step(s)
    }

    private func pruneOldRecordsLocked() {
        let sql = """
        DELETE FROM transfer_history
        WHERE category = \(Category.clipboard.rawValue) AND id NOT IN (
            SELECT id FROM transfer_history WHERE category = \(Category.clipboard.rawValue) ORDER BY timestamp_ms DESC, id DESC LIMIT \(limitClipboard)
        );
        DELETE FROM transfer_history
        WHERE category = \(Category.file.rawValue) AND id NOT IN (
            SELECT id FROM transfer_history WHERE category = \(Category.file.rawValue) ORDER BY timestamp_ms DESC, id DESC LIMIT \(limitFile)
        );
        """
        execSqlLocked(sql)
    }

    private func queryRecordsLocked(category: Int32) -> [TransferHistoryRecord] {
        guard let handle = db else { return [] }
        let sql = """
        SELECT id, created_at, timestamp_ms, category, direction, content, peer_name, peer_ip, file_path, byte_size
        FROM transfer_history
        WHERE category = ?
        ORDER BY timestamp_ms DESC, id DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return [] }
        defer { sqlite3_finalize(s) }

        sqlite3_bind_int(s, 1, category)

        var results: [TransferHistoryRecord] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let id = sqlite3_column_int64(s, 0)
            let createdAt = columnText(s, 1)
            let tsMs = sqlite3_column_int64(s, 2)
            let cat = Int(sqlite3_column_int(s, 3))
            let direction = Int(sqlite3_column_int(s, 4))
            let content = columnText(s, 5)
            let peerName = columnText(s, 6)
            let peerIp = columnText(s, 7)
            let filePath = columnText(s, 8)
            let byteSize = sqlite3_column_int64(s, 9)
            results.append(
                TransferHistoryRecord(
                    id: id,
                    createdAt: createdAt,
                    timestampMs: tsMs,
                    category: category == Category.clipboard.rawValue ? 2 : cat,
                    direction: direction,
                    content: content,
                    peerName: peerName,
                    peerIp: peerIp,
                    filePath: filePath,
                    byteSize: byteSize
                )
            )
        }
        return results
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cStr)
    }

    private func execSqlLocked(_ sql: String) {
        guard let handle = db else { return }
        sqlite3_exec(handle, sql, nil, nil, nil)
    }

    private static func formatDateTime(ms: Int64) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }
}
