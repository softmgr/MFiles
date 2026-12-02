// HistoryDatabase.swift
import Foundation
import SQLite3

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
        let defaultGroup = "group.com.mfiles.transfer"
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: defaultGroup) {
            return url.appendingPathComponent("mfiles_transfer_history.sqlite")
        }
        if let baseContainers = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Shared/AppGroup", isDirectory: true),
           let dirs = try? FileManager.default.contentsOfDirectory(at: baseContainers, includingPropertiesForKeys: nil) {
            for d in dirs {
                let plist = d.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
                if let dict = NSDictionary(contentsOf: plist),
                   let ident = dict["MCMMetadataIdentifier"] as? String,
                   ident.hasPrefix(defaultGroup) {
                    return d.appendingPathComponent("mfiles_transfer_history.sqlite")
                }
            }
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("mfiles_transfer_history.sqlite")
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
