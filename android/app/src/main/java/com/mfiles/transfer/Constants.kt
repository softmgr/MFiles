package com.mfiles.transfer

object Constants {
    // ================= 维护修改区（修改后重新编译即可） =================
    const val DEFAULT_PORT: Int       = 9527
    const val DISCOVERY_UDP_PORT: Int = 9528
    const val PSK_SECRET: String      = "HVrfQdreyxHPPZEEA8xOiIilGr29q35L3pbW"
    // ===================================================================

    const val FRAME_MAGIC: Int        = 0x4D46
    const val MAX_FRAME_SIZE: Int     = 64 * 1024 * 1024
    const val FILE_CHUNK_SIZE: Int    = 1024 * 1024
    const val HEARTBEAT_MS: Long      = 3000L
    const val RECV_TIMEOUT_MS: Long   = 18000L
    const val MAX_SAVED_PEERS = 100
}
