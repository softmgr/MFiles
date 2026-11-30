// Constants.h
#pragma once
#include <cstdint>
#include "build_secrets.h"

namespace MFilesConst {
    constexpr const wchar_t* APP_NAME    = L"传送门";
    constexpr const wchar_t* APP_AUTHOR  = L"softmgr";
    constexpr const wchar_t* GITHUB_REPO = L"softmgr/MFiles-Public"; // GitHub 仓库 owner/repo（用于检查更新）
    // ================= 维护修改区（修改后重新编译即可） =================
    constexpr uint16_t DEFAULT_PORT       = 9527;   // 默认 TCP 监听与连接端口
    constexpr uint16_t DISCOVERY_UDP_PORT = 9528;   // 同层局域网 UDP 发现广播端口
    constexpr const char* PSK_SECRET      = MFILES_PSK_SECRET; // 加密共享密钥
    // ===================================================================

    constexpr uint16_t FRAME_MAGIC        = 0x4D46; // "MF"
    constexpr uint32_t MAX_FRAME_SIZE     = 64 * 1024 * 1024; // 单帧上限 64MB
    constexpr size_t   FILE_CHUNK_SIZE    = 1024 * 1024;     // 文件分片大小 1MB
    constexpr int      HEARTBEAT_SEC      = 15;     // NAT 映射保活心跳间隔（秒）
    constexpr int      RECV_TIMEOUT_SEC   = 45;     // 心跳超时断线判定（秒）
    constexpr size_t   MAX_SAVED_PEERS    = 100;    // 已配对设备上限常量
}
