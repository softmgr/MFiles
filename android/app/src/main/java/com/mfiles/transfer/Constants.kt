package com.mfiles.transfer

object Constants {
    const val APP_NAME    = "传送门"
    const val APP_AUTHOR  = "softmgr"
    const val GITHUB_REPO = "softmgr/MFiles-Public" // GitHub 仓库 owner/repo（用于检查更新）
    // ================= 维护修改区（修改后重新编译即可） =================
    const val DEFAULT_PORT: Int       = 9527
    const val DISCOVERY_UDP_PORT: Int = 9528
    const val PSK_SECRET: String      = BuildConfig.PSK_SECRET
    // ===================================================================

    const val FRAME_MAGIC: Int        = 0x4D46
    const val MAX_FRAME_SIZE: Int     = 64 * 1024 * 1024
    const val FILE_CHUNK_SIZE: Int    = 1024 * 1024
    const val HEARTBEAT_MS: Long      = 15_000L
    const val RECV_TIMEOUT_MS: Long   = 45_000L
    const val MAX_SAVED_PEERS = 100
}
