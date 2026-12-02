// HistoryDatabase.h
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <deque>
#include <mutex>
#include <thread>
#include <algorithm>
#include <functional>
#include "config.h"

#pragma pack(push, 8)

struct TransferHistoryRecord {
    uint64_t id = 0;
    std::string created_at;   // 完整日期时间: yyyy-MM-dd HH:mm:ss
    int64_t timestamp_ms = 0; // 毫秒时间戳
    int32_t category = 1;     // 1 = 文件, 2 = 剪贴板
    int32_t direction = 1;    // 1 = 接收, 2 = 发送
    std::string content;      // 内容
    std::string peer_name;    // 对端机器名
    std::string peer_ip;      // 对端 IP
    std::string file_path;    // 完整文件路径（文件类别）
    uint64_t byte_size = 0;   // 字节大小
};

class HistoryDatabase {
public:
    static constexpr int32_t CATEGORY_FILE = 1;
    static constexpr int32_t CATEGORY_CLIPBOARD = 2;

    static constexpr int32_t DIRECTION_RECEIVE = 1;
    static constexpr int32_t DIRECTION_SEND = 2;

    static constexpr size_t MAX_CLIPBOARD_BYTES = 1024 * 1024; // 1MB = 1048576 bytes
    static constexpr size_t LIMIT_CLIPBOARD = 20;
    static constexpr size_t LIMIT_FILE = 200;

    static HistoryDatabase& Instance() {
        static HistoryDatabase inst;
        return inst;
    }

    void SetOnHistoryChanged(std::function<void()> cb) {
        std::lock_guard<std::mutex> lk(mtx_);
        onHistoryChanged_ = std::move(cb);
    }

    // 在程序启动时由独立线程调用，创建本地数据库文件并清理过期记录
    void InitializeAsync() {
        std::thread([this]() {
            this->Initialize();
        }).detach();
    }

    void Initialize() {
        std::lock_guard<std::mutex> lk(mtx_);
        if (initialized_) return;
        dbPath_ = ResolveDatabasePath();
        LoadFromDiskLocked();
        if (PruneLocked() || GetFileAttributesW(dbPath_.c_str()) == INVALID_FILE_ATTRIBUTES) {
            SaveToDiskLocked();
        }
        initialized_ = true;
    }

    void RecordFile(int32_t direction,
                    const std::string& peerNameUtf8,
                    const std::string& peerIpUtf8,
                    const std::wstring& fullFilePathWide,
                    uint64_t byteSize) {
        std::function<void()> cb;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            EnsureInitializedLocked();

            int64_t nowMs = CurrentTimeMs();
            std::string createdAt = FormatDateTime();
            std::string safePeer = peerNameUtf8.empty() ? peerIpUtf8 : peerNameUtf8;
            std::string pathUtf8 = WideToUtf8(fullFilePathWide);

            // UTF-8: "设备：" = \xE8\xAE\xBE\xE5\xA4\x87\xEF\xBC\x9A, "路径：" = \xE8\xB7\xAF\xE5\xBE\x84\xEF\xBC\x9A
            std::string contentText;
            contentText.append("\xE8\xAE\xBE\xE5\xA4\x87\xEF\xBC\x9A");
            contentText.append(safePeer);
            contentText.append(" (");
            contentText.append(peerIpUtf8);
            contentText.append(")\n\xE8\xB7\xAF\xE5\xBE\x84\xEF\xBC\x9A");
            contentText.append(pathUtf8);

            TransferHistoryRecord rec;
            rec.id = ++nextId_;
            rec.created_at = std::move(createdAt);
            rec.timestamp_ms = nowMs;
            rec.category = CATEGORY_FILE;
            rec.direction = direction;
            rec.content = std::move(contentText);
            rec.peer_name = std::move(safePeer);
            rec.peer_ip = peerIpUtf8;
            rec.file_path = std::move(pathUtf8);
            rec.byte_size = byteSize;

            records_.push_front(std::move(rec));
            PruneLocked();
            SaveToDiskLocked();
            cb = onHistoryChanged_;
        }
        if (cb) cb();
    }

    void RecordClipboard(int32_t direction,
                         const std::string& peerNameUtf8,
                         const std::string& peerIpUtf8,
                         const std::string& textUtf8) {
        std::function<void()> cb;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            EnsureInitializedLocked();

            int64_t nowMs = CurrentTimeMs();
            std::string createdAt = FormatDateTime();
            std::string safePeer = peerNameUtf8.empty() ? peerIpUtf8 : peerNameUtf8;
            size_t byteLen = textUtf8.size();

            std::string contentText;
            if (byteLen < MAX_CLIPBOARD_BYTES) {
                contentText = textUtf8;
            } else {
                size_t charCount = CountUtf8CodePoints(textUtf8);
                char mbBuf[64]{};
                std::snprintf(mbBuf, sizeof(mbBuf), "%.2f", static_cast<double>(byteLen) / (1024.0 * 1024.0));
                // UTF-8: "[剪贴板超过1MB未保存正文] 时间：" ... "，字节长度：" ... " 字节（" ... " MB），字符数："
                contentText = "[\xE5\x89\xAA\xE8\xB4\xB4\xE6\x9D\xBF\xE8\xB6\x85\xE8\xBF\x87" "1MB"
                              "\xE6\x9C\xAA\xE4\xBF\x9D\xE5\xAD\x98\xE6\xAD\xA3\xE6\x96\x87] "
                              "\xE6\x97\xB6\xE9\x97\xB4\xEF\xBC\x9A" + createdAt +
                              "\xEF\xBC\x8C\xE5\xAD\x97\xE8\x8A\x82\xE9\x95\xBF\xE5\xBA\xA6\xEF\xBC\x9A" +
                              std::to_string(byteLen) + " \xE5\xAD\x97\xE8\x8A\x82\xEF\xBC\x88" +
                              std::string(mbBuf) + " MB\xEF\xBC\x89\xEF\xBC\x8C\xE5\xAD\x97\xE7\xAC\xA6\xE6\x95\xB0\xEF\xBC\x9A" +
                              std::to_string(charCount);
            }

            TransferHistoryRecord rec;
            rec.id = ++nextId_;
            rec.created_at = std::move(createdAt);
            rec.timestamp_ms = nowMs;
            rec.category = CATEGORY_CLIPBOARD;
            rec.direction = direction;
            rec.content = std::move(contentText);
            rec.peer_name = std::move(safePeer);
            rec.peer_ip = peerIpUtf8;
            rec.file_path.clear();
            rec.byte_size = static_cast<uint64_t>(byteLen);

            records_.push_front(std::move(rec));
            PruneLocked();
            SaveToDiskLocked();
            cb = onHistoryChanged_;
        }
        if (cb) cb();
    }

    std::vector<TransferHistoryRecord> GetRecordsByCategory(int32_t category) {
        std::lock_guard<std::mutex> lk(mtx_);
        EnsureInitializedLocked();
        std::vector<TransferHistoryRecord> out;
        for (const auto& r : records_) {
            if (r.category == category) {
                out.push_back(r);
            }
        }
        return out;
    }

    void ClearByCategory(int32_t category) {
        std::function<void()> cb;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            EnsureInitializedLocked();
            auto it = std::remove_if(records_.begin(), records_.end(),
                [category](const TransferHistoryRecord& r) { return r.category == category; });
            if (it != records_.end()) {
                records_.erase(it, records_.end());
                records_.shrink_to_fit();
                if (records_.empty()) {
                    nextId_ = 0;
                }
                SaveToDiskLocked();
            }
            cb = onHistoryChanged_;
        }
        if (cb) cb();
    }

private:
    HistoryDatabase() = default;

    static constexpr uint32_t kDbMagic = 0x4D464844; // "MFHD"
    static constexpr uint32_t kDbVersion = 1;

    std::mutex mtx_;
    bool initialized_ = false;
    std::wstring dbPath_;
    uint64_t nextId_ = 0;
    std::deque<TransferHistoryRecord> records_;
    std::function<void()> onHistoryChanged_;

    void EnsureInitializedLocked() {
        if (!initialized_) {
            dbPath_ = ResolveDatabasePath();
            LoadFromDiskLocked();
            initialized_ = true;
        }
    }

    static std::wstring ResolveDatabasePath() {
        std::wstring dir = GetMFilesDataDir();
        while (!dir.empty() && (dir.back() == L'\\' || dir.back() == L'/')) {
            dir.pop_back();
        }
        if (!dir.empty()) {
            CreateDirectoryW(dir.c_str(), nullptr);
            return dir + L"\\transfer_history.db";
        }
        wchar_t exePath[MAX_PATH]{};
        GetModuleFileNameW(nullptr, exePath, MAX_PATH);
        std::wstring p(exePath);
        size_t pos = p.find_last_of(L"\\/");
        std::wstring fallbackDir = (pos != std::wstring::npos) ? p.substr(0, pos) : L".";
        return fallbackDir + L"\\transfer_history.db";
    }

    static int64_t CurrentTimeMs() {
        FILETIME ft{};
        GetSystemTimeAsFileTime(&ft);
        ULARGE_INTEGER uli{};
        uli.LowPart = ft.dwLowDateTime;
        uli.HighPart = ft.dwHighDateTime;
        return static_cast<int64_t>((uli.QuadPart - 116444736000000000ULL) / 10000ULL);
    }

    static std::string FormatDateTime() {
        SYSTEMTIME st{};
        GetLocalTime(&st);
        char buf[32]{};
        int n = std::snprintf(buf, sizeof(buf), "%04u-%02u-%02u %02u:%02u:%02u",
                              static_cast<unsigned>(st.wYear),
                              static_cast<unsigned>(st.wMonth),
                              static_cast<unsigned>(st.wDay),
                              static_cast<unsigned>(st.wHour),
                              static_cast<unsigned>(st.wMinute),
                              static_cast<unsigned>(st.wSecond));
        return (n > 0) ? std::string(buf, static_cast<size_t>(n)) : std::string("1970-01-01 00:00:00");
    }

    static std::string WideToUtf8(const std::wstring& w) {
        if (w.empty()) return {};
        int len = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
        if (len <= 0) return {};
        std::string out(static_cast<size_t>(len), '\0');
        WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), &out[0], len, nullptr, nullptr);
        return out;
    }

    static size_t CountUtf8CodePoints(const std::string& s) {
        size_t count = 0;
        for (unsigned char c : s) {
            if ((c & 0xC0) != 0x80) ++count;
        }
        return count;
    }

    bool PruneLocked() {
        size_t clipCount = 0;
        size_t fileCount = 0;
        for (const auto& r : records_) {
            if (r.category == CATEGORY_CLIPBOARD) {
                ++clipCount;
            } else {
                ++fileCount;
            }
        }
        if (clipCount <= LIMIT_CLIPBOARD && fileCount <= LIMIT_FILE) {
            return false;
        }

        size_t keptClip = 0;
        size_t keptFile = 0;
        std::deque<TransferHistoryRecord> kept;
        for (auto& r : records_) {
            if (r.category == CATEGORY_CLIPBOARD) {
                if (keptClip < LIMIT_CLIPBOARD) {
                    ++keptClip;
                    kept.push_back(std::move(r));
                }
            } else {
                if (keptFile < LIMIT_FILE) {
                    ++keptFile;
                    kept.push_back(std::move(r));
                }
            }
        }
        records_ = std::move(kept);
        return true;
    }

    static void AppendU32(std::vector<uint8_t>& buf, uint32_t v) {
        size_t pos = buf.size();
        buf.resize(pos + 4);
        std::memcpy(buf.data() + pos, &v, 4);
    }

    static void AppendU64(std::vector<uint8_t>& buf, uint64_t v) {
        size_t pos = buf.size();
        buf.resize(pos + 8);
        std::memcpy(buf.data() + pos, &v, 8);
    }

    static void AppendStr(std::vector<uint8_t>& buf, const std::string& s) {
        uint32_t len = static_cast<uint32_t>(s.size());
        AppendU32(buf, len);
        if (len > 0) {
            size_t pos = buf.size();
            buf.resize(pos + len);
            std::memcpy(buf.data() + pos, s.data(), len);
        }
    }

    static bool ReadU32(const uint8_t* data, size_t total, size_t& off, uint32_t& out) {
        if (off + 4 > total) return false;
        std::memcpy(&out, data + off, 4);
        off += 4;
        return true;
    }

    static bool ReadU64(const uint8_t* data, size_t total, size_t& off, uint64_t& out) {
        if (off + 8 > total) return false;
        std::memcpy(&out, data + off, 8);
        off += 8;
        return true;
    }

    static bool ReadStr(const uint8_t* data, size_t total, size_t& off, std::string& out) {
        uint32_t len = 0;
        if (!ReadU32(data, total, off, len)) return false;
        if (off + len > total) return false;
        out.assign(reinterpret_cast<const char*>(data + off), len);
        off += len;
        return true;
    }

    void LoadFromDiskLocked() {
        records_.clear();
        nextId_ = 0;
        if (dbPath_.empty()) return;

        HANDLE hFile = CreateFileW(dbPath_.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                   nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (hFile == INVALID_HANDLE_VALUE) return;

        LARGE_INTEGER fileSize{};
        if (!GetFileSizeEx(hFile, &fileSize) || fileSize.QuadPart < 16 || fileSize.QuadPart > 64 * 1024 * 1024) {
            CloseHandle(hFile);
            return;
        }
        std::vector<uint8_t> buf(static_cast<size_t>(fileSize.QuadPart));
        DWORD bytesRead = 0;
        BOOL ok = ReadFile(hFile, buf.data(), static_cast<DWORD>(buf.size()), &bytesRead, nullptr);
        CloseHandle(hFile);
        if (!ok || bytesRead != buf.size()) return;

        size_t off = 0;
        uint32_t magic = 0, ver = 0, count = 0, reserved = 0;
        if (!ReadU32(buf.data(), buf.size(), off, magic) || magic != kDbMagic) return;
        if (!ReadU32(buf.data(), buf.size(), off, ver) || ver != kDbVersion) return;
        if (!ReadU32(buf.data(), buf.size(), off, count)) return;
        if (!ReadU32(buf.data(), buf.size(), off, reserved)) return;

        for (uint32_t i = 0; i < count; ++i) {
            TransferHistoryRecord r;
            uint64_t ts = 0;
            uint32_t cat = 0, dir = 0;
            if (!ReadU64(buf.data(), buf.size(), off, r.id)) break;
            if (!ReadStr(buf.data(), buf.size(), off, r.created_at)) break;
            if (!ReadU64(buf.data(), buf.size(), off, ts)) break;
            if (!ReadU32(buf.data(), buf.size(), off, cat)) break;
            if (!ReadU32(buf.data(), buf.size(), off, dir)) break;
            if (!ReadStr(buf.data(), buf.size(), off, r.content)) break;
            if (!ReadStr(buf.data(), buf.size(), off, r.peer_name)) break;
            if (!ReadStr(buf.data(), buf.size(), off, r.peer_ip)) break;
            if (!ReadStr(buf.data(), buf.size(), off, r.file_path)) break;
            if (!ReadU64(buf.data(), buf.size(), off, r.byte_size)) break;
            r.timestamp_ms = static_cast<int64_t>(ts);
            r.category = static_cast<int32_t>(cat);
            r.direction = static_cast<int32_t>(dir);
            if (r.id > nextId_) nextId_ = r.id;
            records_.push_back(std::move(r));
        }
    }

    void SaveToDiskLocked() {
        if (dbPath_.empty()) return;
        std::vector<uint8_t> buf;
        buf.reserve(4096);
        AppendU32(buf, kDbMagic);
        AppendU32(buf, kDbVersion);
        AppendU32(buf, static_cast<uint32_t>(records_.size()));
        AppendU32(buf, 0);

        for (const auto& r : records_) {
            AppendU64(buf, r.id);
            AppendStr(buf, r.created_at);
            AppendU64(buf, static_cast<uint64_t>(r.timestamp_ms));
            AppendU32(buf, static_cast<uint32_t>(r.category));
            AppendU32(buf, static_cast<uint32_t>(r.direction));
            AppendStr(buf, r.content);
            AppendStr(buf, r.peer_name);
            AppendStr(buf, r.peer_ip);
            AppendStr(buf, r.file_path);
            AppendU64(buf, r.byte_size);
        }

        std::wstring tmpPath = dbPath_ + L".tmp";
        HANDLE hFile = CreateFileW(tmpPath.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (hFile != INVALID_HANDLE_VALUE) {
            DWORD written = 0;
            BOOL ok = WriteFile(hFile, buf.data(), static_cast<DWORD>(buf.size()), &written, nullptr);
            if (ok && written == buf.size()) {
                FlushFileBuffers(hFile);
                CloseHandle(hFile);

                bool moved = false;
                for (int attempt = 0; attempt < 15; ++attempt) {
                    if (MoveFileExW(tmpPath.c_str(), dbPath_.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
                        moved = true;
                        break;
                    }
                    DWORD err = GetLastError();
                    if (err != ERROR_ACCESS_DENIED && err != ERROR_SHARING_VIOLATION) {
                        break;
                    }
                    Sleep(5);
                }
                if (moved) return;
            } else {
                CloseHandle(hFile);
            }
            DeleteFileW(tmpPath.c_str());
        }

        // 若目标文件正被安全软件只读扫描无法替换，直接覆盖写入目标文件
        HANDLE hDirect = CreateFileW(dbPath_.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (hDirect != INVALID_HANDLE_VALUE) {
            DWORD written = 0;
            WriteFile(hDirect, buf.data(), static_cast<DWORD>(buf.size()), &written, nullptr);
            FlushFileBuffers(hDirect);
            CloseHandle(hDirect);
        }
    }
};

#pragma pack(pop)
