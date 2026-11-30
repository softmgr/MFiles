// Constants.swift
import Foundation

enum Constants {
    // ================= 维护修改区（修改后重新编译即可） =================
    static let APP_NAME    = "传送门"
    static let APP_AUTHOR  = "softmgr"
    static let GITHUB_REPO = "softmgr/MFiles-Public" // GitHub 仓库 owner/repo（用于检查更新）
    static var APP_VERSION: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }
    static let DEFAULT_PORT: UInt16       = 9527
    static let DISCOVERY_UDP_PORT: UInt16 = 9528
    static let PSK_SECRET: String         = (Bundle.main.object(forInfoDictionaryKey: "MFILES_PSK_SECRET") as? String) ?? "ChuanSongMen-Public-Release-Key-2026"
    // ===================================================================

    static let FRAME_MAGIC: UInt16        = 0x4D46
    static let MAX_FRAME_SIZE: UInt32     = 64 * 1024 * 1024
    static let FILE_CHUNK_SIZE: Int       = 1024 * 1024
    static let HEARTBEAT_SEC: TimeInterval = 15.0
    static let RECV_TIMEOUT_SEC: TimeInterval = 45.0
    static let MAX_SAVED_PEERS = 100
}
