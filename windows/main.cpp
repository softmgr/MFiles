// main.cpp
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <windows.h>
#include <shellapi.h>
#include <VersionHelpers.h>
#include <commctrl.h>
#include <commdlg.h>
#include <shlobj.h>
#include <objbase.h>
#include <winhttp.h>
#include <string>
#include <utility>
#include <vector>
#include <algorithm>
#include <thread>
#include <cstdio>
#include <cmath>
#include "Constants.h"
#include "Crypto.h"
#include "Config.h"
#include "HistoryWindow.h"
#include "NetworkEngine.h"
#include "QrCodeGen.h"
#include "resource.h"

#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "winhttp.lib")

#if __has_include("version.h")
#include "version.h"
#endif
#ifndef MFILES_VERSION_STR
#define MFILES_VERSION_STR "1.0.0"
#endif

namespace {
    constexpr UINT WM_TRAYICON            = WM_APP + 1;
    constexpr UINT WM_UPDATE_PEERS        = WM_APP + 2;
    constexpr UINT WM_UPDATE_DISCOVERY    = WM_APP + 3;
    constexpr UINT WM_UPDATE_PROGRESS     = WM_APP + 4;
    constexpr UINT WM_RECV_CLIPBOARD      = WM_APP + 5;
    constexpr UINT WM_SHOW_ALERT          = WM_APP + 6;
    constexpr UINT WM_UPDATE_LOGS         = WM_APP + 7;
    constexpr UINT WM_SHOW_BALLOON        = WM_APP + 8;
    constexpr UINT WM_PEER_CONNECTED      = WM_APP + 9;
    constexpr UINT WM_UPDATE_CHECK_DONE   = WM_APP + 10;

    enum MenuCmdId {
        IDM_CONNECT         = 1001,
        IDM_SEND_FILES      = 1002,
        IDM_SEND_CLIP       = 1003,
        IDM_OPEN_RECV_DIR   = 1004,
        IDM_HISTORY         = 1005,
        IDM_SETTINGS        = 1006,
        IDM_ABOUT           = 1007,
        IDM_EXIT            = 1008,
        IDM_DISCONNECT_BASE = 2000
    };

    HINSTANCE g_hInst = nullptr;
    HWND g_hMainWnd     = nullptr;
    HWND g_hConnectWnd  = nullptr;
    HWND g_hSettingsWnd = nullptr;
    HWND g_hAboutWnd    = nullptr;
    HWND g_hTargetWnd   = nullptr;
    HWND g_hProgressWnd = nullptr;
    HICON g_hColorIcon  = nullptr;
    HICON g_hGrayIcon   = nullptr;
    HBITMAP g_hCachedQrBmp = nullptr;
    std::string g_cachedQrKey;
    NOTIFYICONDATAW g_nid{};

    // 剪贴板序列号 + 归一化内容比对 + 写入冷却期，彻底杜绝自动误弹出发送窗口
    std::string g_lastKnownClipNorm;
    DWORD       g_lastClipSeq = 0;
    uint64_t    g_ignoreClipUntilTick = 0;

    // 多设备发送确认上下文
    enum class PendingActionType { None, SendFiles, SendClipboard };
    struct PendingSendAction {
        PendingActionType type = PendingActionType::None;
        std::vector<std::wstring> files;
        std::string clipboardText;
        std::vector<PeerInfo> candidates;
    } g_pendingSend;

    // ==================== DPI 缩放辅助函数 ====================
    UINT GetWindowDpiSafe(HWND hwnd) {
        using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
        static auto pGetDpiForWindow = reinterpret_cast<GetDpiForWindowFn>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow"));
        if (pGetDpiForWindow && hwnd) {
            UINT d = pGetDpiForWindow(hwnd);
            if (d >= 96) return d;
        }
        HDC hdc = GetDC(nullptr);
        UINT dpi = static_cast<UINT>(GetDeviceCaps(hdc, LOGPIXELSX));
        ReleaseDC(nullptr, hdc);
        return (dpi >= 96) ? dpi : 96;
    }

    int DpiScale(int px, UINT dpi) {
        return MulDiv(px, static_cast<int>(dpi), 96);
    }

    RECT CalcWindowRectForClient(int clientW, int clientH, DWORD style, DWORD exStyle, UINT dpi) {
        RECT rc{ 0, 0, DpiScale(clientW, dpi), DpiScale(clientH, dpi) };
        using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
        static auto pAdjustForDpi = reinterpret_cast<AdjustWindowRectExForDpiFn>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi"));
        if (pAdjustForDpi) {
            pAdjustForDpi(&rc, style, FALSE, exStyle, dpi);
        } else {
            AdjustWindowRectEx(&rc, style, FALSE, exStyle);
        }
        return rc;
    }

    HFONT CreateDpiFont(UINT dpi, int sizePx = 14, int weight = FW_NORMAL) {
        return CreateFontW(-DpiScale(sizePx, dpi), 0, 0, 0, weight, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei UI");
    }

    void ApplyFontToChildren(HWND hParent, HFONT hFont) {
        EnumChildWindows(hParent, [](HWND hChild, LPARAM lParam) -> BOOL {
            SendMessageW(hChild, WM_SETFONT, lParam, TRUE);
            return TRUE;
        }, reinterpret_cast<LPARAM>(hFont));
    }

    std::wstring Utf8ToWide(const std::string& s) {
        if (s.empty()) return {};
        int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
        std::wstring out(len, L'\0');
        MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), len);
        return out;
    }

    std::string WideToUtf8(const std::wstring& w) {
        if (w.empty()) return {};
        int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
        std::string out(len, '\0');
        WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), len, nullptr, nullptr);
        return out;
    }

    // 解析 "192.168.1.5" 或 "192.168.1.5:9528"
    void ParseIpAndPort(const std::string& rawInput, std::string& outIp, uint16_t& outPort) {
        outPort = MFilesConst::DEFAULT_PORT;
        size_t colon = rawInput.find(':');
        if (colon != std::string::npos) {
            outIp = rawInput.substr(0, colon);
            int p = std::atoi(rawInput.substr(colon + 1).c_str());
            if (p > 0 && p <= 65535) outPort = static_cast<uint16_t>(p);
        } else {
            outIp = rawInput;
        }
    }

    std::string GetJoinedLocalIps() {
        auto ips = NetworkEngine::Instance().GetLocalIPv4s();
        std::string joined;
        for (size_t i = 0; i < ips.size(); ++i) {
            if (i) joined += " / ";
            joined += ips[i];
        }
        return joined.empty() ? "127.0.0.1" : joined;
    }

    HBITMAP GetOrUpdateCachedQrBitmap(int sizePx) {
        std::string primaryIp = NetworkEngine::Instance().GetPrimaryQrIPv4();
        uint16_t port = AppConfig::Instance().GetListenPort();
        auto id = NetworkEngine::Instance().GetIdentity();
        std::string key = primaryIp + ":" + std::to_string(port) + ":" + id.deviceName + ":" + std::to_string(sizePx);
        if (g_hCachedQrBmp && g_cachedQrKey == key) {
            return g_hCachedQrBmp;
        }
        if (g_hCachedQrBmp) {
            DeleteObject(g_hCachedQrBmp);
            g_hCachedQrBmp = nullptr;
        }
        std::string payload = BuildEncryptedQrPayload(primaryIp, port, id.pairCode, id.deviceName);
        g_hCachedQrBmp = RenderQrCodeBitmapWithIcon(payload, sizePx, g_hColorIcon);
        g_cachedQrKey = key;
        return g_hCachedQrBmp;
    }

    std::wstring BuildNoPeerPromptWithLocalInfo() {
        std::string ipJoined = GetJoinedLocalIps();
        uint16_t port = AppConfig::Instance().GetListenPort();
        std::string code = NetworkEngine::Instance().GetIdentity().pairCode;
        return L"当前没有已连接的设备。\n\n可在手机端输入以下信息或打开“连接与设备管理”扫码连接：\n"
               L"本机 IP：" + Utf8ToWide(ipJoined) + L"\n"
               L"监听端口：" + std::to_wstring(port) + L"\n"
               L"本机固定配对码：" + Utf8ToWide(code);
    }

    std::string NormalizeClipText(const std::string& s) {
        std::string out;
        out.reserve(s.size());
        for (size_t i = 0; i < s.size(); ++i) {
            if (s[i] == '\r' && i + 1 < s.size() && s[i + 1] == '\n') continue;
            if (s[i] != '\0') out.push_back(s[i]);
        }
        return out;
    }

    HWND ResolveForegroundDialogOwner(HWND preferredOwner) {
        if (preferredOwner && IsWindow(preferredOwner) && IsWindowVisible(preferredOwner)) {
            return preferredOwner;
        }
        if (g_hAboutWnd && IsWindow(g_hAboutWnd) && IsWindowVisible(g_hAboutWnd)) {
            return g_hAboutWnd;
        }
        if (g_hConnectWnd && IsWindow(g_hConnectWnd) && IsWindowVisible(g_hConnectWnd)) {
            return g_hConnectWnd;
        }
        if (g_hSettingsWnd && IsWindow(g_hSettingsWnd) && IsWindowVisible(g_hSettingsWnd)) {
            return g_hSettingsWnd;
        }
        if (g_hTargetWnd && IsWindow(g_hTargetWnd) && IsWindowVisible(g_hTargetWnd)) {
            return g_hTargetWnd;
        }
        return preferredOwner;
    }

    int ShowForegroundMessageBox(HWND hwndOwner, const std::wstring& text, const std::wstring& title, UINT type) {
        HWND actualOwner = ResolveForegroundDialogOwner(hwndOwner);
        if (actualOwner && IsWindow(actualOwner)) {
            SetForegroundWindow(actualOwner);
        }
        return MessageBoxW(actualOwner, text.c_str(), title.c_str(), type | MB_SETFOREGROUND | MB_TOPMOST);
    }

    bool HasSilentArg() {
        int argc = 0;
        LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
        if (!argv) return false;
        bool silent = false;
        for (int i = 1; i < argc; ++i) {
            if (_wcsicmp(argv[i], L"--silent") == 0 ||
                _wcsicmp(argv[i], L"-silent") == 0 ||
                _wcsicmp(argv[i], L"/silent") == 0) {
                silent = true;
                break;
            }
        }
        LocalFree(argv);
        return silent;
    }

    // ==================== GitHub Release 自动检查更新 ====================
    struct UpdateCheckResult {
        bool success = false;
        bool hasNewVersion = false;
        std::string latestVersion;
        std::string htmlUrl;
        std::string errorMsg;
    };

    std::vector<int> ParseVersionSegments(const std::string& ver) {
        std::vector<int> nums;
        std::string clean = ver;
        if (!clean.empty() && (clean[0] == 'v' || clean[0] == 'V')) {
            clean.erase(0, 1);
        }
        size_t dash = clean.find('-');
        if (dash != std::string::npos) clean = clean.substr(0, dash);
        int cur = 0;
        bool inDigit = false;
        for (char c : clean) {
            if (c >= '0' && c <= '9') {
                cur = cur * 10 + (c - '0');
                inDigit = true;
            } else {
                if (inDigit) {
                    nums.push_back(cur);
                    cur = 0;
                    inDigit = false;
                }
            }
        }
        if (inDigit) nums.push_back(cur);
        return nums;
    }

    bool IsRemoteVersionNewer(const std::string& remoteVer, const std::string& localVer) {
        auto r = ParseVersionSegments(remoteVer);
        auto l = ParseVersionSegments(localVer);
        size_t n = std::max(r.size(), l.size());
        r.resize(n, 0);
        l.resize(n, 0);
        for (size_t i = 0; i < n; ++i) {
            if (r[i] > l[i]) return true;
            if (r[i] < l[i]) return false;
        }
        return false;
    }

    std::string ExtractJsonStringField(const std::string& json, const std::string& key) {
        std::string pattern = "\"" + key + "\"";
        size_t kpos = json.find(pattern);
        if (kpos == std::string::npos) return {};
        size_t colon = json.find(':', kpos + pattern.size());
        if (colon == std::string::npos) return {};
        size_t q1 = json.find('"', colon + 1);
        if (q1 == std::string::npos) return {};
        std::string val;
        for (size_t i = q1 + 1; i < json.size(); ++i) {
            if (json[i] == '\\' && i + 1 < json.size()) {
                val.push_back(json[i + 1]);
                ++i;
            } else if (json[i] == '"') {
                break;
            } else {
                val.push_back(json[i]);
            }
        }
        return val;
    }

    UpdateCheckResult FetchLatestGithubRelease() {
        UpdateCheckResult res;
        HINTERNET hSession = WinHttpOpen(L"MFiles-Updater/1.0",
            WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
        if (!hSession) {
            res.errorMsg = "初始化网络组件失败";
            return res;
        }
        WinHttpSetTimeouts(hSession, 6000, 6000, 8000, 8000);

        HINTERNET hConnect = WinHttpConnect(hSession, L"api.github.com", INTERNET_DEFAULT_HTTPS_PORT, 0);
        if (!hConnect) {
            WinHttpCloseHandle(hSession);
            res.errorMsg = "无法连接 GitHub 服务器";
            return res;
        }

        std::wstring path = std::wstring(L"/repos/") + MFilesConst::GITHUB_REPO + L"/releases/latest";
        HINTERNET hRequest = WinHttpOpenRequest(hConnect, L"GET", path.c_str(),
            nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE);
        if (!hRequest) {
            WinHttpCloseHandle(hConnect);
            WinHttpCloseHandle(hSession);
            res.errorMsg = "创建更新请求失败";
            return res;
        }

        WinHttpAddRequestHeaders(hRequest, L"Accept: application/vnd.github+json\r\n", -1L, WINHTTP_ADDREQ_FLAG_ADD);
        BOOL bSent = WinHttpSendRequest(hRequest, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0);
        if (!bSent || !WinHttpReceiveResponse(hRequest, nullptr)) {
            WinHttpCloseHandle(hRequest);
            WinHttpCloseHandle(hConnect);
            WinHttpCloseHandle(hSession);
            res.errorMsg = "请求 GitHub Releases 超时或失败";
            return res;
        }

        DWORD statusCode = 0;
        DWORD statusSize = sizeof(statusCode);
        WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            nullptr, &statusCode, &statusSize, WINHTTP_NO_HEADER_INDEX);

        std::string body;
        DWORD dwSize = 0;
        while (WinHttpQueryDataAvailable(hRequest, &dwSize) && dwSize > 0) {
            std::vector<char> buf(dwSize + 1, 0);
            DWORD dwDownloaded = 0;
            if (WinHttpReadData(hRequest, buf.data(), dwSize, &dwDownloaded) && dwDownloaded > 0) {
                body.append(buf.data(), dwDownloaded);
            }
        }

        WinHttpCloseHandle(hRequest);
        WinHttpCloseHandle(hConnect);
        WinHttpCloseHandle(hSession);

        if (statusCode != 200) {
            res.errorMsg = "未检测到已发布的 Release（HTTP " + std::to_string(statusCode) + "）";
            return res;
        }

        std::string tag = ExtractJsonStringField(body, "tag_name");
        std::string url = ExtractJsonStringField(body, "html_url");
        if (tag.empty()) {
            res.errorMsg = "解析版本信息失败";
            return res;
        }

        res.success = true;
        res.latestVersion = tag;
        res.htmlUrl = url.empty()
            ? ("https://github.com/" + WideToUtf8(MFilesConst::GITHUB_REPO) + "/releases")
            : url;
        res.hasNewVersion = IsRemoteVersionNewer(tag, MFILES_VERSION_STR);
        return res;
    }

    // 生成去色灰度托盘图标（未连接设备时使用）
    HICON CreateGrayscaleIcon(HICON hSrc) {
        if (!hSrc) return nullptr;
        ICONINFO ii{};
        if (!GetIconInfo(hSrc, &ii)) return nullptr;

        BITMAP bm{};
        GetObjectW(ii.hbmColor, sizeof(bm), &bm);
        int w = bm.bmWidth;
        int h = std::abs(bm.bmHeight);

        BITMAPINFO bi{};
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = w;
        bi.bmiHeader.biHeight = -h;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;

        std::vector<uint8_t> pixels(w * h * 4);
        HDC hdc = GetDC(nullptr);
        GetDIBits(hdc, ii.hbmColor, 0, h, pixels.data(), &bi, DIB_RGB_COLORS);

        for (int i = 0; i < w * h; ++i) {
            uint8_t b = pixels[i * 4 + 0];
            uint8_t g = pixels[i * 4 + 1];
            uint8_t r = pixels[i * 4 + 2];
            uint8_t gray = static_cast<uint8_t>(0.299 * r + 0.587 * g + 0.114 * b);
            pixels[i * 4 + 0] = gray;
            pixels[i * 4 + 1] = gray;
            pixels[i * 4 + 2] = gray;
        }

        SetDIBits(hdc, ii.hbmColor, 0, h, pixels.data(), &bi, DIB_RGB_COLORS);
        ReleaseDC(nullptr, hdc);

        HICON hGray = CreateIconIndirect(&ii);
        if (ii.hbmColor) DeleteObject(ii.hbmColor);
        if (ii.hbmMask) DeleteObject(ii.hbmMask);
        return hGray;
    }

    // 同步更新托盘图标颜色（无连接灰色，有连接彩色）与鼠标悬停提示
    void UpdateTrayAppearance() {
        if (!g_hMainWnd) return;
        auto peers = NetworkEngine::Instance().GetConnectedPeers();
        std::wstring codeW = Utf8ToWide(NetworkEngine::Instance().GetIdentity().pairCode);
        std::wstring tip;
        if (peers.empty()) {
            tip = L"传送门 本机配对码：" + codeW;
            g_nid.hIcon = g_hGrayIcon ? g_hGrayIcon : g_hColorIcon;
        } else {
            tip = L"传送门 本机配对码：" + codeW + L"（已连接 " + std::to_wstring(peers.size()) + L" 台）";
            g_nid.hIcon = g_hColorIcon;
        }
        g_nid.uFlags = NIF_ICON | NIF_TIP;
        g_nid.szInfo[0] = L'\0';
        g_nid.szInfoTitle[0] = L'\0';
        wcsncpy_s(g_nid.szTip, tip.c_str(), _TRUNCATE);
        Shell_NotifyIconW(NIM_MODIFY, &g_nid);
    }

    void HideTrayBalloon() {
        if (!g_hMainWnd) return;
        g_nid.uFlags = NIF_INFO;
        g_nid.szInfo[0] = L'\0';
        g_nid.szInfoTitle[0] = L'\0';
        Shell_NotifyIconW(NIM_MODIFY, &g_nid);
    }

    void ShowTrayBalloon(const std::wstring& title, const std::wstring& msg) {
        if (!g_hMainWnd) return;
        // 通知标题栏左侧始终使用原始彩色图标，再延迟 300ms 刷新任务栏托盘图标为实际连接状态
        g_nid.hIcon = g_hColorIcon;
        g_nid.uFlags = NIF_ICON | NIF_INFO;
        wcsncpy_s(g_nid.szInfoTitle, title.c_str(), _TRUNCATE);
        wcsncpy_s(g_nid.szInfo, msg.c_str(), _TRUNCATE);
        g_nid.dwInfoFlags = NIIF_INFO;
        Shell_NotifyIconW(NIM_MODIFY, &g_nid);
        SetTimer(g_hMainWnd, 9001, 300, nullptr);
    }

    bool TryOpenClipboardRetry(HWND hOwner) {
        for (int i = 0; i < 4; ++i) {
            if (OpenClipboard(hOwner)) return true;
            Sleep(10);
        }
        return false;
    }

    bool GetClipboardUtf8Text(HWND hOwner, std::string& outText) {
        if (!TryOpenClipboardRetry(hOwner)) return false;
        outText.clear();
        HANDLE hData = GetClipboardData(CF_UNICODETEXT);
        if (hData) {
            auto* pText = static_cast<const wchar_t*>(GlobalLock(hData));
            if (pText) {
                outText = WideToUtf8(pText);
                GlobalUnlock(hData);
            }
        }
        CloseClipboard();
        return true;
    }

    void SetClipboardUtf8Text(HWND hOwner, const std::string& utf8) {
        std::wstring w = Utf8ToWide(utf8);
        if (!TryOpenClipboardRetry(hOwner)) return;
        EmptyClipboard();
        size_t bytes = (w.size() + 1) * sizeof(wchar_t);
        HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (hMem) {
            void* dst = GlobalLock(hMem);
            if (dst) {
                memcpy(dst, w.c_str(), bytes);
                GlobalUnlock(hMem);
                SetClipboardData(CF_UNICODETEXT, hMem);
            } else {
                GlobalFree(hMem);
            }
        }
        CloseClipboard();
    }

    // ==================== 1. 多设备发送确认小窗口（支持多选与反选） ====================
    constexpr int IDC_TARGET_LIST   = 301;
    constexpr int IDC_BTN_INVERT    = 302;
    HFONT g_hTargetFont = nullptr;

    void ForceTargetDialogForeground(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;

        if (IsIconic(hwnd))
        {
            ShowWindow(hwnd, SW_RESTORE);
        }
        SetForegroundWindow(hwnd);

        HWND hList = GetDlgItem(hwnd, IDC_TARGET_LIST);
        if (hList) SetFocus(hList);
    }

    LRESULT CALLBACK TargetSelectProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            UINT dpi = GetWindowDpiSafe(hwnd);
            if (g_hTargetFont) DeleteObject(g_hTargetFont);
            g_hTargetFont = CreateDpiFont(dpi);

            CreateWindowExW(0, L"STATIC", L"请选择要接收的已连接设备（支持多选）：",
                WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(14, dpi), DpiScale(340, dpi), DpiScale(20, dpi),
                hwnd, nullptr, g_hInst, nullptr);

            HWND hList = CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | LBS_MULTIPLESEL | LBS_NOINTEGRALHEIGHT,
                DpiScale(14, dpi), DpiScale(40, dpi), DpiScale(340, dpi), DpiScale(150, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_TARGET_LIST), g_hInst, nullptr);

            for (size_t i = 0; i < g_pendingSend.candidates.size(); ++i) {
                const auto& p = g_pendingSend.candidates[i];
                std::wstring line = Utf8ToWide(p.name + "  (" + p.ip + ")");
                SendMessageW(hList, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(line.c_str()));
                // SendMessageW(hList, LB_SETSEL, TRUE, static_cast<LPARAM>(i)); // 全选
            }

            CreateWindowExW(0, L"BUTTON", L"反选", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(14, dpi), DpiScale(202, dpi), DpiScale(76, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_INVERT), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"确认发送", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                DpiScale(184, dpi), DpiScale(202, dpi), DpiScale(86, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDOK), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"取消", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(278, dpi), DpiScale(202, dpi), DpiScale(76, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDCANCEL), g_hInst, nullptr);

            ApplyFontToChildren(hwnd, g_hTargetFont);
            SetFocus(hList);
            return 0;
        }
        case WM_ACTIVATE:
            if (LOWORD(wParam) != WA_INACTIVE) {
                HWND hList = GetDlgItem(hwnd, IDC_TARGET_LIST);
                if (hList) SetFocus(hList);
            }
            return 0;
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            if (id == IDC_BTN_INVERT) {
                HWND hList = GetDlgItem(hwnd, IDC_TARGET_LIST);
                int count = static_cast<int>(SendMessageW(hList, LB_GETCOUNT, 0, 0));
                for (int i = 0; i < count; ++i) {
                    BOOL isSel = (SendMessageW(hList, LB_GETSEL, i, 0) > 0);
                    SendMessageW(hList, LB_SETSEL, isSel ? FALSE : TRUE, i);
                }
            } else if (id == IDOK) {
                HWND hList = GetDlgItem(hwnd, IDC_TARGET_LIST);
                std::vector<std::string> selectedIds;
                for (size_t i = 0; i < g_pendingSend.candidates.size(); ++i) {
                    if (SendMessageW(hList, LB_GETSEL, i, 0) > 0) {
                        selectedIds.push_back(g_pendingSend.candidates[i].deviceId);
                    }
                }
                if (selectedIds.empty()) {
                    ShowForegroundMessageBox(hwnd, L"请至少选择一台接收设备。", L"传送门", MB_ICONINFORMATION);
                    return 0;
                }
                if (g_pendingSend.type == PendingActionType::SendFiles) {
                    NetworkEngine::Instance().SendFilesToTargets(g_pendingSend.files, selectedIds);
                } else if (g_pendingSend.type == PendingActionType::SendClipboard) {
                    NetworkEngine::Instance().SendClipboardToTargets(g_pendingSend.clipboardText, selectedIds);
                }
                DestroyWindow(hwnd);
            } else if (id == IDCANCEL) {
                DestroyWindow(hwnd);
            }
            return 0;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            g_hTargetWnd = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    void OpenTargetSelectionDialog() {
        if (g_hTargetWnd && IsWindow(g_hTargetWnd)) {
            DestroyWindow(g_hTargetWnd);
        }
        HWND ownerWnd = ResolveForegroundDialogOwner(g_hMainWnd);
        UINT dpi = GetWindowDpiSafe(ownerWnd);
        DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE;
        RECT wrc = CalcWindowRectForClient(368, 244, style, WS_EX_TOPMOST, dpi);
        int w = wrc.right - wrc.left;
        int h = wrc.bottom - wrc.top;

        RECT wa{};
        HMONITOR hMon = MonitorFromWindow(ownerWnd ? ownerWnd : g_hMainWnd, MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi{ sizeof(mi) };
        if (GetMonitorInfoW(hMon, &mi)) {
            wa = mi.rcWork;
        } else {
            SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        }

        g_hTargetWnd = CreateWindowExW(WS_EX_TOPMOST, L"MFilesTargetSelectClass", L"选择接收设备",
            style, (wa.left + wa.right - w) / 2, (wa.top + wa.bottom - h) / 2, w, h,
            ownerWnd, nullptr, g_hInst, nullptr);

        ForceTargetDialogForeground(g_hTargetWnd);
    }

    void DispatchFilesWithTargetCheck(const std::vector<std::wstring>& files) {
        if (files.empty()) return;
        auto peers = NetworkEngine::Instance().GetConnectedPeers();
        if (peers.empty()) {
            ShowForegroundMessageBox(g_hMainWnd, BuildNoPeerPromptWithLocalInfo(), L"传送门", MB_ICONINFORMATION);
            return;
        }
        if (peers.size() == 1) {
            NetworkEngine::Instance().SendFilesToTargets(files, { peers[0].deviceId });
            return;
        }
        g_pendingSend.type = PendingActionType::SendFiles;
        g_pendingSend.files = files;
        g_pendingSend.candidates = peers;
        OpenTargetSelectionDialog();
    }

    void DispatchClipboardWithTargetCheck(const std::string& text, bool showNoPeerAlert) {
        if (text.empty()) return;
        auto peers = NetworkEngine::Instance().GetConnectedPeers();
        if (peers.empty()) {
            if (showNoPeerAlert) {
                ShowForegroundMessageBox(g_hMainWnd, BuildNoPeerPromptWithLocalInfo(), L"传送门", MB_ICONINFORMATION);
            }
            return;
        }
        if (peers.size() == 1) {
            NetworkEngine::Instance().SendClipboardToTargets(text, { peers[0].deviceId });
            return;
        }
        g_pendingSend.type = PendingActionType::SendClipboard;
        g_pendingSend.clipboardText = text;
        g_pendingSend.candidates = peers;
        OpenTargetSelectionDialog();
    }

    // ==================== 2. 传送进度条窗口（支持中止 + DPI 缩放 + 传输期间防息屏休眠） ====================
    constexpr int IDC_PROG_LABEL      = 401;
    constexpr int IDC_PROG_BAR        = 402;
    constexpr int IDC_PROG_STAT       = 403;
    constexpr int IDC_PROG_ABORT      = 404;
    constexpr UINT_PTR IDT_PROG_AWAKE = 405;
    HFONT g_hProgFont = nullptr;

    void SetTransferDisplayKeepAwake(bool keepAwake) {
        if (keepAwake) {
            SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
        } else {
            SetThreadExecutionState(ES_CONTINUOUS);
        }
    }

    void RefreshProgressUI() {
        auto snap = NetworkEngine::Instance().GetProgress();
        if (!snap.active) {
            SetTransferDisplayKeepAwake(false);
            if (g_hProgressWnd && IsWindow(g_hProgressWnd)) {
                DestroyWindow(g_hProgressWnd);
                g_hProgressWnd = nullptr;
            }
            return;
        }
        SetTransferDisplayKeepAwake(true);

        std::wstring winTitle = (snap.isSending ? L"传送门 - 正在发送至 " : L"传送门 - 正在接收自 ") +
            Utf8ToWide(snap.peerName);
        if (!g_hProgressWnd || !IsWindow(g_hProgressWnd)) {
            UINT dpi = GetWindowDpiSafe(g_hMainWnd);
            DWORD style = WS_POPUP | WS_CAPTION | WS_VISIBLE;
            DWORD exStyle = WS_EX_TOPMOST;
            RECT wrc = CalcWindowRectForClient(520, 138, style, exStyle, dpi);
            int w = wrc.right - wrc.left;
            int h = wrc.bottom - wrc.top;
            RECT wa{};
            SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
            g_hProgressWnd = CreateWindowExW(exStyle, L"MFilesProgressClass", winTitle.c_str(),
                style, wa.right - w - DpiScale(20, dpi), wa.bottom - h - DpiScale(20, dpi), w, h,
                g_hMainWnd, nullptr, g_hInst, nullptr);
        } else {
            SetWindowTextW(g_hProgressWnd, winTitle.c_str());
        }

        std::wstring fileLabel = snap.currentFile.empty() ? L"准备传输..." : Utf8ToWide(snap.currentFile);
        SetWindowTextW(GetDlgItem(g_hProgressWnd, IDC_PROG_LABEL), fileLabel.c_str());

        int permille = (snap.totalBytes > 0)
            ? static_cast<int>((snap.transferredBytes * 1000ULL) / snap.totalBytes)
            : 1000;
        if (permille > 1000) permille = 1000;
        int pct = permille / 10;
        HWND hBar = GetDlgItem(g_hProgressWnd, IDC_PROG_BAR);
        SendMessageW(hBar, PBM_SETRANGE, 0, MAKELPARAM(0, 1001));
        SendMessageW(hBar, PBM_SETPOS, permille + 1, 0);
        SendMessageW(hBar, PBM_SETPOS, permille, 0);

        HWND hAbort = GetDlgItem(g_hProgressWnd, IDC_PROG_ABORT);
        if (hAbort) {
            EnableWindow(hAbort, (permille < 1000) ? TRUE : FALSE);
        }

        wchar_t stat[128] = { 0 };
        swprintf_s(stat, L"进度：%d%%  (%.2f MB / %.2f MB)   速度：%.2f MB/s",
            pct,
            snap.transferredBytes / (1024.0 * 1024.0),
            snap.totalBytes / (1024.0 * 1024.0),
            snap.speedMBps);
        SetWindowTextW(GetDlgItem(g_hProgressWnd, IDC_PROG_STAT), stat);
    }

    LRESULT CALLBACK ProgressWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            UINT dpi = GetWindowDpiSafe(hwnd);
            if (g_hProgFont) DeleteObject(g_hProgFont);
            g_hProgFont = CreateDpiFont(dpi);

            CreateWindowExW(0, L"STATIC", L"准备传输...", WS_CHILD | WS_VISIBLE | SS_PATHELLIPSIS,
                DpiScale(14, dpi), DpiScale(12, dpi), DpiScale(492, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PROG_LABEL), g_hInst, nullptr);
            HWND hBar = CreateWindowExW(0, PROGRESS_CLASSW, nullptr, WS_CHILD | WS_VISIBLE | PBS_SMOOTH,
                DpiScale(14, dpi), DpiScale(42, dpi), DpiScale(492, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PROG_BAR), g_hInst, nullptr);
            SendMessageW(hBar, PBM_SETRANGE, 0, MAKELPARAM(0, 100));
            CreateWindowExW(0, L"STATIC", L"进度：0%", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(74, dpi), DpiScale(492, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PROG_STAT), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"中止传送", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(416, dpi), DpiScale(98, dpi), DpiScale(90, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PROG_ABORT), g_hInst, nullptr);
            ApplyFontToChildren(hwnd, g_hProgFont);
            SetTransferDisplayKeepAwake(true);
            SetTimer(hwnd, IDT_PROG_AWAKE, 15000, nullptr);
            return 0;
        }
        case WM_TIMER:
            if (wParam == IDT_PROG_AWAKE) {
                SetTransferDisplayKeepAwake(true);
                return 0;
            }
            break;
        case WM_COMMAND:
            if (LOWORD(wParam) == IDC_PROG_ABORT) {
                NetworkEngine::Instance().AbortCurrentTransfer();
                if (IsWindow(hwnd)) {
                    EnableWindow(GetDlgItem(hwnd, IDC_PROG_ABORT), FALSE);
                    SetWindowTextW(GetDlgItem(hwnd, IDC_PROG_LABEL), L"正在中止传送...");
                }
            }
            return 0;
        case WM_DESTROY:
            KillTimer(hwnd, IDT_PROG_AWAKE);
            SetTransferDisplayKeepAwake(false);
            g_hProgressWnd = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 3. 连接与设备管理窗口（可变大小 + 高亮已连接 + 按钮联动 + 会话内位置尺寸记忆） ====================
    constexpr int IDC_DISC_LIST     = 501;
    constexpr int IDC_EDIT_IP       = 502;
    constexpr int IDC_EDIT_CODE     = 504;
    constexpr int IDC_BTN_CONNECT   = 505;
    constexpr int IDC_PEER_LIST     = 506;
    constexpr int IDC_BTN_RECONN    = 507;
    constexpr int IDC_BTN_DISCONN   = 508;
    constexpr int IDC_BTN_DELPEER   = 509;
    constexpr int IDC_BTN_MOVE_UP   = 510;
    constexpr int IDC_BTN_MOVE_DOWN = 511;
    constexpr int IDC_QR_PIC        = 512;
    constexpr int IDC_INFO_IP       = 513;
    constexpr int IDC_INFO_CODE     = 514;
    constexpr int IDC_QR_ZOOM_TITLE = 515;
    constexpr int IDC_LBL_CODE      = 516;
    constexpr int IDC_INFO_HINT     = 517;
    constexpr int IDC_PEER_SPLITTER = 518;
    constexpr int IDC_LBL_LOG       = 519;
    constexpr int IDC_LOG_EDIT      = 520;

    HFONT g_hConnFont = nullptr;

    constexpr int kConnectMinClientW = 592;
    constexpr int kConnectMinClientH = 626;

    std::vector<DiscoveredDevice> g_uiDiscovered;
    std::vector<PeerDisplayItem>  g_uiMergedPeers;
    std::string                   g_lastConnectDlgIpJoined;
    bool                          g_qrZoomed = false;
    HBITMAP                       g_hZoomedQrBmp = nullptr;
    std::string                   g_zoomedQrKey;

    // 仅在内存会话内保存连接窗口的位置与大小（不写入 config.ini）
    bool                          g_hasSavedConnectRect = false;
    RECT                          g_savedConnectRect{};

    // IDC_PEER_LIST 增高的无 DPI 缩放逻辑高度（96 DPI 基准，持久化到 config.ini）
    int                           g_peerListExtraLogicalH = 0;
    bool                          g_isDraggingPeerSplitter = false;
    bool                          g_isHoveringPeerSplitter = false;
    int                           g_splitterDragStartScreenY = 0;
    int                           g_splitterDragStartExtraPx = 0;

    void UpdatePeerActionButtons(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;
        HWND hPeers   = GetDlgItem(hwnd, IDC_PEER_LIST);
        HWND hBtnConn = GetDlgItem(hwnd, IDC_BTN_RECONN);
        HWND hBtnDisc = GetDlgItem(hwnd, IDC_BTN_DISCONN);
        HWND hBtnDel  = GetDlgItem(hwnd, IDC_BTN_DELPEER);
        HWND hBtnUp   = GetDlgItem(hwnd, IDC_BTN_MOVE_UP);
        HWND hBtnDown = GetDlgItem(hwnd, IDC_BTN_MOVE_DOWN);
        if (!hPeers || !hBtnConn || !hBtnDisc || !hBtnDel) return;

        int total = static_cast<int>(g_uiMergedPeers.size());
        int sel = static_cast<int>(SendMessageW(hPeers, LB_GETCURSEL, 0, 0));
        if (sel < 0 || sel >= total) {
            EnableWindow(hBtnConn, FALSE);
            EnableWindow(hBtnDisc, FALSE);
            EnableWindow(hBtnDel,  FALSE);
            if (hBtnUp)   EnableWindow(hBtnUp,   FALSE);
            if (hBtnDown) EnableWindow(hBtnDown, FALSE);
            return;
        }

        bool isConnected = g_uiMergedPeers[sel].info.connected;
        EnableWindow(hBtnConn, isConnected ? FALSE : TRUE);
        EnableWindow(hBtnDisc, isConnected ? TRUE : FALSE);
        EnableWindow(hBtnDel,  TRUE);
        if (hBtnUp)   EnableWindow(hBtnUp,   (sel > 0) ? TRUE : FALSE);
        if (hBtnDown) EnableWindow(hBtnDown, (sel + 1 < total) ? TRUE : FALSE);
    }

    int CalcClampedPeerExtraPx(int clientH, UINT dpi) {
        int margin = DpiScale(14, dpi);
        int basePeerY = DpiScale(308, dpi);
        int basePeerH = DpiScale(105, dpi);
        int splitterH = DpiScale(10, dpi);
        int btnH = DpiScale(28, dpi);
        // 保证下方三个操作按钮（连接设备 / 断开连接 / 删除配对）始终保留在窗口底部内，不会被移出窗口
        int fixedBelowPeer = DpiScale(1, dpi) + splitterH + DpiScale(4, dpi) + btnH + margin;
        int maxExtraPx = std::max(0, clientH - (basePeerY + basePeerH + fixedBelowPeer));
        int desiredExtraPx = DpiScale(std::max(0, g_peerListExtraLogicalH), dpi);
        return std::clamp(desiredExtraPx, 0, maxExtraPx);
    }

    void LayoutConnectWindowControls(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;
        RECT rcClient{};
        GetClientRect(hwnd, &rcClient);
        int cw = rcClient.right - rcClient.left;
        int ch = rcClient.bottom - rcClient.top;
        if (cw <= 0 || ch <= 0) return;

        UINT dpi = GetWindowDpiSafe(hwnd);
        int margin = DpiScale(14, dpi);
        int fullW = std::max(DpiScale(200, dpi), cw - margin * 2);

        // 顶部右侧信息文本随宽度自适应
        int infoX = DpiScale(132, dpi);
        int infoW = std::max(DpiScale(200, dpi), cw - infoX - margin);

        // 手动连接行：IDC_EDIT_IP 随宽度伸缩，右侧 6位配对码标签/输入框 与 配对连接按钮 同步右移
        int btnConnW  = DpiScale(76, dpi);
        int codeEditW = DpiScale(82, dpi);
        int codeLblW  = DpiScale(82, dpi);
        int btnConnX  = cw - margin - btnConnW;
        int codeEditX = btnConnX - DpiScale(8, dpi) - codeEditW;
        int codeLblX  = codeEditX - DpiScale(2, dpi) - codeLblW;
        int ipEditX   = DpiScale(88, dpi);
        int ipEditW   = std::max(DpiScale(100, dpi), codeLblX - DpiScale(11, dpi) - ipEditX);

        // 已配对列表框拉高后，同步下移下方按钮与日志框
        int peerY     = DpiScale(308, dpi);
        int extraPx   = CalcClampedPeerExtraPx(ch, dpi);
        int peerH     = DpiScale(105, dpi) + extraPx;
        int splitterY = peerY + peerH + DpiScale(1, dpi);
        int splitterH = DpiScale(10, dpi);
        int btnY      = splitterY + splitterH + DpiScale(4, dpi);
        int btnH      = DpiScale(28, dpi);
        int lblLogY   = btnY + btnH + DpiScale(12, dpi);
        int lblLogH   = DpiScale(20, dpi);
        int logY      = lblLogY + lblLogH + DpiScale(4, dpi);
        int logH      = std::max(0, ch - logY - margin);

        HWND hLblLog = GetDlgItem(hwnd, IDC_LBL_LOG);
        HWND hLogEdit = GetDlgItem(hwnd, IDC_LOG_EDIT);
        if (hLblLog) ShowWindow(hLblLog, (!g_qrZoomed && lblLogY + lblLogH <= ch - margin) ? SW_SHOW : SW_HIDE);
        if (hLogEdit) ShowWindow(hLogEdit, (!g_qrZoomed && logH >= DpiScale(16, dpi)) ? SW_SHOW : SW_HIDE);

        HDWP hdwp = BeginDeferWindowPos(17);
        if (hdwp) {
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_INFO_IP), nullptr, infoX, DpiScale(18, dpi), infoW, DpiScale(22, dpi), SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_INFO_CODE), nullptr, infoX, DpiScale(48, dpi), infoW, DpiScale(22, dpi), SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_INFO_HINT), nullptr, infoX, DpiScale(78, dpi), infoW, DpiScale(22, dpi), SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_DISC_LIST), nullptr, margin, DpiScale(152, dpi), fullW, DpiScale(84, dpi), SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_EDIT_IP), nullptr, ipEditX, DpiScale(247, dpi), ipEditW, DpiScale(25, dpi), SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_LBL_CODE), nullptr, codeLblX, DpiScale(250, dpi), codeLblW, DpiScale(22, dpi), SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_EDIT_CODE), nullptr, codeEditX, DpiScale(247, dpi), codeEditW, DpiScale(25, dpi), SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_CONNECT), nullptr, btnConnX, DpiScale(246, dpi), btnConnW, DpiScale(27, dpi), SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_PEER_LIST), nullptr, margin, peerY, fullW, peerH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_PEER_SPLITTER), nullptr, margin, splitterY, fullW, splitterH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_RECONN), nullptr, DpiScale(14, dpi), btnY, DpiScale(116, dpi), btnH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_DISCONN), nullptr, DpiScale(140, dpi), btnY, DpiScale(116, dpi), btnH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_DELPEER), nullptr, DpiScale(266, dpi), btnY, DpiScale(116, dpi), btnH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_MOVE_UP), nullptr, DpiScale(392, dpi), btnY, DpiScale(88, dpi), btnH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, GetDlgItem(hwnd, IDC_BTN_MOVE_DOWN), nullptr, DpiScale(490, dpi), btnY, DpiScale(88, dpi), btnH, SWP_NOZORDER | SWP_NOACTIVATE);
            hdwp = DeferWindowPos(hdwp, hLblLog, nullptr, margin, lblLogY, DpiScale(350, dpi), lblLogH, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS);
            hdwp = DeferWindowPos(hdwp, hLogEdit, nullptr, margin, logY, fullW, std::max(1, logH), SWP_NOZORDER | SWP_NOACTIVATE);
            EndDeferWindowPos(hdwp);
        }

        const int refreshIds[] = {
            IDC_INFO_IP, IDC_INFO_CODE, IDC_INFO_HINT, IDC_LBL_CODE, IDC_EDIT_CODE,
            IDC_BTN_CONNECT, IDC_PEER_SPLITTER, IDC_BTN_RECONN, IDC_BTN_DISCONN, IDC_BTN_DELPEER,
            IDC_BTN_MOVE_UP, IDC_BTN_MOVE_DOWN, IDC_LBL_LOG
        };
        for (int cid : refreshIds) {
            if (HWND hCtrl = GetDlgItem(hwnd, cid)) {
                InvalidateRect(hCtrl, nullptr, TRUE);
            }
        }
    }

    LRESULT CALLBACK PeerSplitterWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_SETCURSOR:
            SetCursor(LoadCursorW(nullptr, IDC_SIZENS));
            return TRUE;
        case WM_MOUSEMOVE: {
            if (g_isDraggingPeerSplitter && GetCapture() == hwnd) {
                HWND hParent = GetParent(hwnd);
                if (hParent && IsWindow(hParent)) {
                    POINT pt{};
                    GetCursorPos(&pt);
                    int deltaY = pt.y - g_splitterDragStartScreenY;
                    RECT rcClient{};
                    GetClientRect(hParent, &rcClient);
                    int ch = rcClient.bottom - rcClient.top;
                    UINT dpi = GetWindowDpiSafe(hParent);
                    int margin = DpiScale(14, dpi);
                    int basePeerY = DpiScale(308, dpi);
                    int basePeerH = DpiScale(105, dpi);
                    int splitterH = DpiScale(10, dpi);
                    int btnH = DpiScale(28, dpi);
                    int fixedBelowPeer = DpiScale(1, dpi) + splitterH + DpiScale(4, dpi) + btnH + margin;
                    int maxExtraPx = std::max(0, ch - (basePeerY + basePeerH + fixedBelowPeer));
                    int newExtraPx = std::clamp(g_splitterDragStartExtraPx + deltaY, 0, maxExtraPx);
                    int newLogicalExtra = MulDiv(newExtraPx, 96, static_cast<int>(dpi));
                    if (newLogicalExtra != g_peerListExtraLogicalH) {
                        g_peerListExtraLogicalH = newLogicalExtra;
                        LayoutConnectWindowControls(hParent);
                    }
                }
            } else if (!g_isHoveringPeerSplitter) {
                g_isHoveringPeerSplitter = true;
                TRACKMOUSEEVENT tme{ sizeof(tme), TME_LEAVE, hwnd, 0 };
                TrackMouseEvent(&tme);
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }
        case WM_MOUSELEAVE:
            if (g_isHoveringPeerSplitter) {
                g_isHoveringPeerSplitter = false;
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        case WM_LBUTTONDOWN: {
            HWND hParent = GetParent(hwnd);
            if (hParent && IsWindow(hParent)) {
                SetCapture(hwnd);
                g_isDraggingPeerSplitter = true;
                POINT pt{};
                GetCursorPos(&pt);
                g_splitterDragStartScreenY = pt.y;
                RECT rcClient{};
                GetClientRect(hParent, &rcClient);
                g_splitterDragStartExtraPx = CalcClampedPeerExtraPx(rcClient.bottom - rcClient.top, GetWindowDpiSafe(hParent));
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }
        case WM_LBUTTONUP:
            if (g_isDraggingPeerSplitter) {
                g_isDraggingPeerSplitter = false;
                if (GetCapture() == hwnd) ReleaseCapture();
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        case WM_CAPTURECHANGED:
            if (g_isDraggingPeerSplitter) {
                g_isDraggingPeerSplitter = false;
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            RECT rc{};
            GetClientRect(hwnd, &rc);
            FillRect(hdc, &rc, GetSysColorBrush(COLOR_BTNFACE));

            int cw = rc.right - rc.left;
            int ch = rc.bottom - rc.top;
            int gripW = std::min(cw / 3, 48);
            int gx1 = (cw - gripW) / 2;
            int gx2 = gx1 + gripW;
            int midY = ch / 2;

            COLORREF gripColor = g_isDraggingPeerSplitter
                ? GetSysColor(COLOR_HIGHLIGHT)
                : (g_isHoveringPeerSplitter ? GetSysColor(COLOR_WINDOWTEXT) : GetSysColor(COLOR_BTNSHADOW));
            HPEN hPen = CreatePen(PS_SOLID, 1, gripColor);
            HGDIOBJ hOldPen = SelectObject(hdc, hPen);
            MoveToEx(hdc, gx1, midY - 1, nullptr);
            LineTo(hdc, gx2, midY - 1);
            MoveToEx(hdc, gx1, midY + 1, nullptr);
            LineTo(hdc, gx2, midY + 1);
            SelectObject(hdc, hOldPen);
            DeleteObject(hPen);

            EndPaint(hwnd, &ps);
            return 0;
        }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    void UpdateZoomedQrLayout(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd) || !g_qrZoomed) return;
        RECT rcClient{};
        GetClientRect(hwnd, &rcClient);
        int cw = rcClient.right - rcClient.left;
        int ch = rcClient.bottom - rcClient.top;
        UINT dpi = GetWindowDpiSafe(hwnd);

        HWND hQr = GetDlgItem(hwnd, IDC_QR_PIC);
        HWND hZoomTitle = GetDlgItem(hwnd, IDC_QR_ZOOM_TITLE);

        int titleH = DpiScale(42, dpi);
        int gap = DpiScale(8, dpi);
        int maxQrW = cw - DpiScale(36, dpi);
        int maxQrH = ch - DpiScale(26, dpi) - titleH - gap;
        int qrDim = std::max(DpiScale(120, dpi), std::min(maxQrW, maxQrH));
        int totalH = titleH + gap + qrDim;
        int startY = std::max(DpiScale(10, dpi), (ch - totalH) / 2);
        int x = (cw - qrDim) / 2;
        int y = startY + titleH + gap;

        if (!hZoomTitle) {
            hZoomTitle = CreateWindowExW(0, L"STATIC", L"",
                WS_CHILD | SS_CENTER | SS_NOPREFIX,
                0, 0, 0, 0, hwnd, reinterpret_cast<HMENU>(IDC_QR_ZOOM_TITLE), g_hInst, nullptr);
            for (HWND hC = GetWindow(hwnd, GW_CHILD); hC; hC = GetWindow(hC, GW_HWNDNEXT)) {
                if (hC != hZoomTitle) {
                    HFONT hFont = reinterpret_cast<HFONT>(SendMessageW(hC, WM_GETFONT, 0, 0));
                    if (hFont) {
                        SendMessageW(hZoomTitle, WM_SETFONT, reinterpret_cast<WPARAM>(hFont), FALSE);
                        break;
                    }
                }
            }
        }
        std::wstring topTitle = std::wstring(MFilesConst::APP_NAME) + L" " +
            Utf8ToWide(MFILES_VERSION_STR) + L"\n作者 " + MFilesConst::APP_AUTHOR;
        SetWindowTextW(hZoomTitle, topTitle.c_str());
        SetWindowPos(hZoomTitle, HWND_TOP, DpiScale(12, dpi), startY, cw - DpiScale(24, dpi), titleH, SWP_SHOWWINDOW);

        std::string primaryIp = NetworkEngine::Instance().GetPrimaryQrIPv4();
        uint16_t port = AppConfig::Instance().GetListenPort();
        auto id = NetworkEngine::Instance().GetIdentity();
        std::string key = primaryIp + ":" + std::to_string(port) + ":" + id.deviceName + ":" + std::to_string(qrDim);
        if (!g_hZoomedQrBmp || g_zoomedQrKey != key) {
            if (g_hZoomedQrBmp) DeleteObject(g_hZoomedQrBmp);
            std::string payload = BuildEncryptedQrPayload(primaryIp, port, id.pairCode, id.deviceName);
            g_hZoomedQrBmp = RenderQrCodeBitmapWithIcon(payload, qrDim, g_hColorIcon);
            g_zoomedQrKey = key;
        }
        SendMessageW(hQr, STM_SETIMAGE, IMAGE_BITMAP, reinterpret_cast<LPARAM>(g_hZoomedQrBmp));
        SetWindowPos(hQr, HWND_TOP, x, y, qrDim, qrDim, SWP_SHOWWINDOW);
    }

    void RefreshConnectHeaderAndQr(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;
        UINT dpi = GetWindowDpiSafe(hwnd);
        std::string ipJoined = GetJoinedLocalIps();
        bool ipChanged = (ipJoined != g_lastConnectDlgIpJoined);
        g_lastConnectDlgIpJoined = ipJoined;

        auto id = NetworkEngine::Instance().GetIdentity();
        // <设备名>：<IP>
        SetWindowTextW(GetDlgItem(hwnd, IDC_INFO_IP), (Utf8ToWide(GetLocalDeviceIdentity().deviceName) + L"：" + Utf8ToWide(ipJoined)).c_str());
        std::wstring codeLine = L"监听端口：" + std::to_wstring(AppConfig::Instance().GetListenPort()) +
            L"    本机固定配对码：" + Utf8ToWide(id.pairCode);
        SetWindowTextW(GetDlgItem(hwnd, IDC_INFO_CODE), codeLine.c_str());

        if (!g_qrZoomed && (ipChanged || !g_hCachedQrBmp)) {
            HBITMAP hBmp = GetOrUpdateCachedQrBitmap(DpiScale(106, dpi));
            SendMessageW(GetDlgItem(hwnd, IDC_QR_PIC), STM_SETIMAGE, IMAGE_BITMAP, reinterpret_cast<LPARAM>(hBmp));
        }
    }

    void RefreshConnectLogs(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;
        HWND hLog = GetDlgItem(hwnd, IDC_LOG_EDIT);
        if (hLog) {
            SetWindowTextW(hLog, NetworkEngine::Instance().GetLogsText().c_str());
        }
    }

    void RefreshConnectWindowLists(HWND hwnd) {
        if (!hwnd || !IsWindow(hwnd)) return;

        // 1. 局域网未配对设备列表
        HWND hDisc = GetDlgItem(hwnd, IDC_DISC_LIST);
        std::string prevDiscId;
        int prevDiscSel = static_cast<int>(SendMessageW(hDisc, LB_GETCURSEL, 0, 0));
        if (prevDiscSel >= 0 && prevDiscSel < static_cast<int>(g_uiDiscovered.size())) {
            prevDiscId = g_uiDiscovered[prevDiscSel].deviceId;
        }

        SendMessageW(hDisc, WM_SETREDRAW, FALSE, 0);
        SendMessageW(hDisc, LB_RESETCONTENT, 0, 0);
        g_uiDiscovered = NetworkEngine::Instance().GetDiscoveredDevices();
        int newDiscSel = -1;
        for (size_t i = 0; i < g_uiDiscovered.size(); ++i) {
            const auto& d = g_uiDiscovered[i];
            std::string shortId = d.deviceId.substr(0, std::min<size_t>(6, d.deviceId.size()));
            std::wstring item = Utf8ToWide(d.name + "  [" + d.ip + "]  (ID:" + shortId + ")");
            SendMessageW(hDisc, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
            if (!prevDiscId.empty() && d.deviceId == prevDiscId) {
                newDiscSel = static_cast<int>(i);
            }
        }
        if (newDiscSel >= 0) SendMessageW(hDisc, LB_SETCURSEL, newDiscSel, 0);
        SendMessageW(hDisc, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(hDisc, nullptr, TRUE);

        // 2. 已配对 / 在线设备列表（支持 [已连接] / [在线] / [离线]，最近连接排在首位）
        HWND hPeers = GetDlgItem(hwnd, IDC_PEER_LIST);
        std::string prevPeerId;
        int prevPeerSel = static_cast<int>(SendMessageW(hPeers, LB_GETCURSEL, 0, 0));
        if (prevPeerSel >= 0 && prevPeerSel < static_cast<int>(g_uiMergedPeers.size())) {
            prevPeerId = g_uiMergedPeers[prevPeerSel].info.deviceId;
        }

        SendMessageW(hPeers, WM_SETREDRAW, FALSE, 0);
        SendMessageW(hPeers, LB_RESETCONTENT, 0, 0);
        g_uiMergedPeers = NetworkEngine::Instance().GetAllPeersMerged();
        int newPeerSel = -1;
        for (size_t i = 0; i < g_uiMergedPeers.size(); ++i) {
            const auto& itemData = g_uiMergedPeers[i];
            std::string status = itemData.info.connected ? "[已连接] " : (itemData.onlineInLan ? "[在线] " : "[离线] ");
            std::string shortId = itemData.info.deviceId.substr(0, std::min<size_t>(6, itemData.info.deviceId.size()));
            std::wstring item = Utf8ToWide(status + itemData.info.name + "  (" + itemData.info.ip + ")  [ID:" + shortId + "]");
            SendMessageW(hPeers, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
            if (!prevPeerId.empty() && itemData.info.deviceId == prevPeerId) {
                newPeerSel = static_cast<int>(i);
            }
        }
        if (newPeerSel >= 0) SendMessageW(hPeers, LB_SETCURSEL, newPeerSel, 0);
        SendMessageW(hPeers, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(hPeers, nullptr, TRUE);

        UpdatePeerActionButtons(hwnd);
    }

    void ToggleQrZoom(HWND hwnd, bool zoom) {
        if (g_qrZoomed == zoom) return;
        g_qrZoomed = zoom;
        UINT dpi = GetWindowDpiSafe(hwnd);
        EnumChildWindows(hwnd, [](HWND hChild, LPARAM lParam) -> BOOL {
            bool isZoomed = (lParam != 0);
            int cid = GetDlgCtrlID(hChild);
            if (cid != IDC_QR_PIC && cid != IDC_QR_ZOOM_TITLE) {
                ShowWindow(hChild, isZoomed ? SW_HIDE : SW_SHOW);
            }
            return TRUE;
        }, zoom ? 1 : 0);

        HWND hQr = GetDlgItem(hwnd, IDC_QR_PIC);
        HWND hZoomTitle = GetDlgItem(hwnd, IDC_QR_ZOOM_TITLE);

        if (zoom) {
            UpdateZoomedQrLayout(hwnd);
        } else {
            if (hZoomTitle) {
                ShowWindow(hZoomTitle, SW_HIDE);
            }
            int smallDim = DpiScale(106, dpi);
            SetWindowPos(hQr, HWND_TOP, DpiScale(14, dpi), DpiScale(12, dpi), smallDim, smallDim, SWP_SHOWWINDOW);
            HBITMAP hSmall = GetOrUpdateCachedQrBitmap(smallDim);
            SendMessageW(hQr, STM_SETIMAGE, IMAGE_BITMAP, reinterpret_cast<LPARAM>(hSmall));
            LayoutConnectWindowControls(hwnd);
            RefreshConnectHeaderAndQr(hwnd);
            UpdatePeerActionButtons(hwnd);
        }
        RedrawWindow(hwnd, nullptr, nullptr, RDW_ERASE | RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN);
    }

    bool IsVistaAndAbove() { return IsWindowsVistaOrGreater(); }
    bool IsWin7AndAbove() { return IsWindows7OrGreater(); }

    void EnableAdminDragDrop(HWND hwnd) {
        if (!hwnd) return;
        DragAcceptFiles(hwnd, TRUE);
        if (IsVistaAndAbove()) {
            constexpr UINT WM_COPYGLOBALDATA = 0x0049;
            HMODULE hDll = ::GetModuleHandleW(L"user32.dll");
            if (hDll) {
                if (IsWin7AndAbove()) {
                    using MESSAGEFILTERFUNCEX = BOOL(WINAPI *)(HWND hWnd, UINT message, DWORD action, VOID * pChangeFilterStruct);
                    const auto funcEx = reinterpret_cast<MESSAGEFILTERFUNCEX>(::GetProcAddress(hDll, "ChangeWindowMessageFilterEx"));
                    if (funcEx) {
                        constexpr DWORD kMsgFltAllow = 1; // MSGFLT_ALLOW
                        funcEx(hwnd, WM_COPYDATA, kMsgFltAllow, nullptr);
                        if (funcEx(hwnd, WM_DROPFILES, kMsgFltAllow, nullptr)) {
                            funcEx(hwnd, WM_COPYGLOBALDATA, kMsgFltAllow, nullptr);
                        }
                    }
                } else {
                    using MESSAGEFILTERFUNC = BOOL(WINAPI *)(UINT message, DWORD dwFlag);
                    const auto func = reinterpret_cast<MESSAGEFILTERFUNC>(::GetProcAddress(hDll, "ChangeWindowMessageFilter"));
                    if (func) {
                        func(WM_COPYDATA, MSGFLT_ADD);
                        if (func(WM_DROPFILES, MSGFLT_ADD)) {
                            func(WM_COPYGLOBALDATA, MSGFLT_ADD);
                        }
                    }
                }
            }
        }
    }

    static std::wstring GetConnectIniPath() {
        std::wstring dir = GetMFilesDataDir();
        while (!dir.empty() && (dir.back() == L'\\' || dir.back() == L'/')) {
            dir.pop_back();
        }
        if (!dir.empty()) {
            CreateDirectoryW(dir.c_str(), nullptr);
            return dir + L"\\config.ini";
        }
        return L".\\config.ini";
    }

    static void LoadPeerListExtraLogicalHeight() {
        std::wstring ini = GetConnectIniPath();
        int extraH = static_cast<int>(GetPrivateProfileIntW(L"ConnectWindow", L"PeerListExtraH", 0, ini.c_str()));
        g_peerListExtraLogicalH = std::max(0, extraH);
    }

    static bool LoadConnectWindowRectLogical(int& outX, int& outY, int& outW, int& outH) {
        LoadPeerListExtraLogicalHeight();
        std::wstring ini = GetConnectIniPath();
        wchar_t bufX[32]{}, bufY[32]{}, bufW[32]{}, bufH[32]{};
        GetPrivateProfileStringW(L"ConnectWindow", L"WinX", L"", bufX, 31, ini.c_str());
        GetPrivateProfileStringW(L"ConnectWindow", L"WinY", L"", bufY, 31, ini.c_str());
        GetPrivateProfileStringW(L"ConnectWindow", L"WinW", L"", bufW, 31, ini.c_str());
        GetPrivateProfileStringW(L"ConnectWindow", L"WinH", L"", bufH, 31, ini.c_str());
        if (bufX[0] == L'\0' || bufY[0] == L'\0' || bufW[0] == L'\0' || bufH[0] == L'\0') {
            return false;
        }
        int x = static_cast<int>(wcstol(bufX, nullptr, 10));
        int y = static_cast<int>(wcstol(bufY, nullptr, 10));
        int w = static_cast<int>(wcstol(bufW, nullptr, 10));
        int h = static_cast<int>(wcstol(bufH, nullptr, 10));
        if (w <= 0 || h <= 0) {
            return false;
        }
        outX = x;
        outY = y;
        outW = w;
        outH = h;
        return true;
    }

    static void SaveConnectWindowRectLogical(HWND hConnWnd) {
        if (!hConnWnd || !IsWindow(hConnWnd)) return;
        std::wstring ini = GetConnectIniPath();

        // 保存不包含 DPI 缩放的已配对列表增高高度
        wchar_t extraBuf[32]{};
        wsprintfW(extraBuf, L"%d", std::max(0, g_peerListExtraLogicalH));
        WritePrivateProfileStringW(L"ConnectWindow", L"PeerListExtraH", extraBuf, ini.c_str());

        RECT rc{};
        if (!IsIconic(hConnWnd) && !IsZoomed(hConnWnd)) {
            if (!GetWindowRect(hConnWnd, &rc)) return;
        } else {
            WINDOWPLACEMENT wp{ sizeof(wp) };
            if (!GetWindowPlacement(hConnWnd, &wp)) return;
            rc = wp.rcNormalPosition;
            HMONITOR hMon = MonitorFromWindow(hConnWnd, MONITOR_DEFAULTTONEAREST);
            MONITORINFO mi{ sizeof(mi) };
            if (GetMonitorInfoW(hMon, &mi)) {
                int offX = mi.rcWork.left - mi.rcMonitor.left;
                int offY = mi.rcWork.top - mi.rcMonitor.top;
                OffsetRect(&rc, offX, offY);
            }
        }

        int physW = rc.right - rc.left;
        int physH = rc.bottom - rc.top;
        if (physW <= 0 || physH <= 0) return;

        UINT curDpi = GetWindowDpiSafe(hConnWnd);
        if (curDpi == 0) curDpi = 96;
        int logicalX = MulDiv(rc.left, 96, static_cast<int>(curDpi));
        int logicalY = MulDiv(rc.top, 96, static_cast<int>(curDpi));
        int logicalW = MulDiv(physW, 96, static_cast<int>(curDpi));
        int logicalH = MulDiv(physH, 96, static_cast<int>(curDpi));

        wchar_t buf[32]{};
        wsprintfW(buf, L"%d", logicalX);
        WritePrivateProfileStringW(L"ConnectWindow", L"WinX", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalY);
        WritePrivateProfileStringW(L"ConnectWindow", L"WinY", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalW);
        WritePrivateProfileStringW(L"ConnectWindow", L"WinW", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalH);
        WritePrivateProfileStringW(L"ConnectWindow", L"WinH", buf, ini.c_str());
    }

    void ShowTrayContextMenu(HWND hwnd);

    WNDPROC g_origLogEditProc = nullptr;

    LRESULT CALLBACK LogEditTabWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        if (msg == WM_GETDLGCODE) {
            LRESULT code = CallWindowProcW(g_origLogEditProc, hwnd, msg, wParam, lParam);
            code &= ~(DLGC_WANTTAB | DLGC_WANTALLKEYS);
            return code;
        }
        return CallWindowProcW(g_origLogEditProc, hwnd, msg, wParam, lParam);
    }

    LRESULT CALLBACK ConnectWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            UINT dpi = GetWindowDpiSafe(hwnd);
            if (g_hConnFont) DeleteObject(g_hConnFont);
            g_hConnFont = CreateDpiFont(dpi);

            g_lastConnectDlgIpJoined.clear();
            g_qrZoomed = false;

            CreateWindowExW(WS_EX_CLIENTEDGE, L"STATIC", nullptr,
                WS_CHILD | WS_VISIBLE | SS_BITMAP | SS_NOTIFY,
                DpiScale(14, dpi), DpiScale(12, dpi), DpiScale(106, dpi), DpiScale(106, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_QR_PIC), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE,
                DpiScale(132, dpi), DpiScale(18, dpi), DpiScale(412, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_INFO_IP), g_hInst, nullptr);
            CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE,
                DpiScale(132, dpi), DpiScale(48, dpi), DpiScale(412, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_INFO_CODE), g_hInst, nullptr);
            CreateWindowExW(0, L"STATIC", L"手机端扫描左侧二维码可直接连接（点击二维码可放大）", WS_CHILD | WS_VISIBLE,
                DpiScale(132, dpi), DpiScale(78, dpi), DpiScale(412, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_INFO_HINT), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"同层局域网扫描到的未配对设备（双击自动填入）：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(128, dpi), DpiScale(480, dpi), DpiScale(20, dpi),
                hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT,
                DpiScale(14, dpi), DpiScale(152, dpi), DpiScale(530, dpi), DpiScale(84, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_DISC_LIST), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"IP 地址：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(250, dpi), DpiScale(72, dpi), DpiScale(22, dpi),
                hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
                DpiScale(88, dpi), DpiScale(247, dpi), DpiScale(195, dpi), DpiScale(25, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_EDIT_IP), g_hInst, nullptr);
            SendMessageW(GetDlgItem(hwnd, IDC_EDIT_IP), EM_SETLIMITTEXT, 21, 0);

            CreateWindowExW(0, L"STATIC", L"6位配对码：", WS_CHILD | WS_VISIBLE,
                DpiScale(294, dpi), DpiScale(250, dpi), DpiScale(82, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_LBL_CODE), g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER,
                DpiScale(378, dpi), DpiScale(247, dpi), DpiScale(82, dpi), DpiScale(25, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_EDIT_CODE), g_hInst, nullptr);
            SendMessageW(GetDlgItem(hwnd, IDC_EDIT_CODE), EM_SETLIMITTEXT, 6, 0);

            CreateWindowExW(0, L"BUTTON", L"配对连接", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                DpiScale(468, dpi), DpiScale(246, dpi), DpiScale(76, dpi), DpiScale(27, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_CONNECT), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"已配对 / 在线设备（最近连接排在首位）：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(284, dpi), DpiScale(480, dpi), DpiScale(20, dpi),
                hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS,
                DpiScale(14, dpi), DpiScale(308, dpi), DpiScale(530, dpi), DpiScale(105, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PEER_LIST), g_hInst, nullptr);

            CreateWindowExW(0, L"MFilesSplitterClass", nullptr,
                WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(414, dpi), DpiScale(530, dpi), DpiScale(10, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_PEER_SPLITTER), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"连接设备", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(14, dpi), DpiScale(428, dpi), DpiScale(116, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_RECONN), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"断开连接", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(140, dpi), DpiScale(428, dpi), DpiScale(116, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_DISCONN), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"删除配对", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(266, dpi), DpiScale(428, dpi), DpiScale(116, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_DELPEER), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"上移", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(392, dpi), DpiScale(428, dpi), DpiScale(88, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_MOVE_UP), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"下移", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(490, dpi), DpiScale(428, dpi), DpiScale(88, dpi), DpiScale(28, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_MOVE_DOWN), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"运行与收发日志（最新消息在首行）：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(468, dpi), DpiScale(350, dpi), DpiScale(20, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_LBL_LOG), g_hInst, nullptr);
            HWND hLogEdit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL,
                DpiScale(14, dpi), DpiScale(492, dpi), DpiScale(530, dpi), DpiScale(116, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_LOG_EDIT), g_hInst, nullptr);
            if (hLogEdit) {
                WNDPROC prevProc = reinterpret_cast<WNDPROC>(
                    SetWindowLongPtrW(hLogEdit, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(LogEditTabWndProc)));
                if (prevProc && prevProc != LogEditTabWndProc) {
                    g_origLogEditProc = prevProc;
                }
            }

            ApplyFontToChildren(hwnd, g_hConnFont);
            LayoutConnectWindowControls(hwnd);
            RefreshConnectHeaderAndQr(hwnd);
            RefreshConnectWindowLists(hwnd);
            RefreshConnectLogs(hwnd);

            EnableAdminDragDrop(hwnd);
            return 0;
        }
        case 0x02E0: { // WM_DPICHANGED
            UINT dpi = HIWORD(wParam);
            if (dpi == 0) dpi = GetWindowDpiSafe(hwnd);
            if (g_hConnFont) DeleteObject(g_hConnFont);
            g_hConnFont = CreateDpiFont(dpi);
            ApplyFontToChildren(hwnd, g_hConnFont);
            if (auto* suggested = reinterpret_cast<const RECT*>(lParam)) {
                SetWindowPos(hwnd, nullptr,
                    suggested->left, suggested->top,
                    suggested->right - suggested->left,
                    suggested->bottom - suggested->top,
                    SWP_NOZORDER | SWP_NOACTIVATE);
            }
            if (g_qrZoomed) {
                UpdateZoomedQrLayout(hwnd);
            } else {
                LayoutConnectWindowControls(hwnd);
            }
            return 0;
        }
        case WM_GETMINMAXINFO: {
            auto* mmi = reinterpret_cast<MINMAXINFO*>(lParam);
            if (mmi) {
                UINT dpi = GetWindowDpiSafe(hwnd);
                DWORD style = static_cast<DWORD>(GetWindowLongW(hwnd, GWL_STYLE));
                DWORD exStyle = static_cast<DWORD>(GetWindowLongW(hwnd, GWL_EXSTYLE));
                if (style == 0) {
                    style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
                }
                RECT wrc = CalcWindowRectForClient(kConnectMinClientW, kConnectMinClientH, style, exStyle, dpi);
                mmi->ptMinTrackSize.x = wrc.right - wrc.left;
                mmi->ptMinTrackSize.y = wrc.bottom - wrc.top;
            }
            return 0;
        }
        case WM_SIZE: {
            if (wParam != SIZE_MINIMIZED) {
                if (g_qrZoomed) {
                    UpdateZoomedQrLayout(hwnd);
                } else {
                    LayoutConnectWindowControls(hwnd);
                }
                InvalidateRect(GetDlgItem(hwnd, IDC_PEER_LIST), nullptr, TRUE);
            }
            return 0;
        }
        case WM_MEASUREITEM: {
            auto* mis = reinterpret_cast<MEASUREITEMSTRUCT*>(lParam);
            if (mis && mis->CtlID == IDC_PEER_LIST) {
                UINT dpi = GetWindowDpiSafe(hwnd);
                mis->itemHeight = DpiScale(22, dpi);
                return TRUE;
            }
            break;
        }
        case WM_DRAWITEM: {
            auto* dis = reinterpret_cast<DRAWITEMSTRUCT*>(lParam);
            if (dis && dis->CtlID == IDC_PEER_LIST) {
                if (dis->itemID == static_cast<UINT>(-1)) return TRUE;

                int len = static_cast<int>(SendMessageW(dis->hwndItem, LB_GETTEXTLEN, dis->itemID, 0));
                std::wstring text(len > 0 ? len + 1 : 1, L'\0');
                if (len > 0) {
                    SendMessageW(dis->hwndItem, LB_GETTEXT, dis->itemID, reinterpret_cast<LPARAM>(text.data()));
                    text.resize(len);
                } else {
                    text.clear();
                }

                bool isConnectedRow = (text.rfind(L"[已连接]", 0) == 0);
                bool isSelected = (dis->itemState & ODS_SELECTED) != 0;

                COLORREF winBg = GetSysColor(COLOR_WINDOW);
                bool isDarkBg = (static_cast<int>(GetRValue(winBg)) +
                                 static_cast<int>(GetGValue(winBg)) +
                                 static_cast<int>(GetBValue(winBg))) < 384;

                COLORREF bgColor = isSelected ? GetSysColor(COLOR_HIGHLIGHT) : winBg;
                COLORREF textColor;
                if (isConnectedRow) {
                    // 使用翠绿色（未选中）与亮金黄色（蓝色焦点光带选中）区分，彻底避开与焦点背景蓝色的冲突
                    if (isSelected) {
                        textColor = RGB(255, 232, 102);
                    } else {
                        textColor = isDarkBg ? RGB(64, 214, 114) : RGB(16, 137, 62);
                    }
                } else {
                    textColor = isSelected ? GetSysColor(COLOR_HIGHLIGHTTEXT) : GetSysColor(COLOR_WINDOWTEXT);
                }

                HBRUSH hBg = CreateSolidBrush(bgColor);
                FillRect(dis->hDC, &dis->rcItem, hBg);
                DeleteObject(hBg);

                if (isConnectedRow) {
                    UINT dpiBar = GetWindowDpiSafe(hwnd);
                    RECT rcStripe = dis->rcItem;
                    rcStripe.right = rcStripe.left + DpiScale(3, dpiBar);
                    HBRUSH hStripe = CreateSolidBrush(textColor);
                    FillRect(dis->hDC, &rcStripe, hStripe);
                    DeleteObject(hStripe);
                }

                HFONT hBaseFont = reinterpret_cast<HFONT>(SendMessageW(dis->hwndItem, WM_GETFONT, 0, 0));
                HFONT hBoldFont = nullptr;
                HGDIOBJ hOldFont = nullptr;
                if (hBaseFont) {
                    if (isConnectedRow) {
                        LOGFONTW lf{};
                        if (GetObjectW(hBaseFont, sizeof(lf), &lf) > 0) {
                            lf.lfWeight = FW_BOLD;
                            hBoldFont = CreateFontIndirectW(&lf);
                        }
                    }
                    hOldFont = SelectObject(dis->hDC, hBoldFont ? hBoldFont : hBaseFont);
                }

                SetBkMode(dis->hDC, TRANSPARENT);
                SetTextColor(dis->hDC, textColor);
                RECT rcText = dis->rcItem;
                UINT dpi = GetWindowDpiSafe(hwnd);
                rcText.left += DpiScale(6, dpi);
                rcText.right -= DpiScale(6, dpi);
                DrawTextW(dis->hDC, text.c_str(), -1, &rcText, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);

                if (hOldFont) SelectObject(dis->hDC, hOldFont);
                if (hBoldFont) DeleteObject(hBoldFont);

                if (dis->itemState & ODS_FOCUS) {
                    DrawFocusRect(dis->hDC, &dis->rcItem);
                }
                return TRUE;
            }
            break;
        }
        case WM_ACTIVATE:
            if (LOWORD(wParam) != WA_INACTIVE) {
                RefreshConnectHeaderAndQr(hwnd);
            }
            return 0;
        case WM_LBUTTONDOWN:
            if (g_qrZoomed) {
                ToggleQrZoom(hwnd, false);
                return 0;
            }
            break;
        case WM_RBUTTONUP:
            if (!g_qrZoomed) {
                ShowTrayContextMenu(hwnd);
                return 0;
            }
            break;
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == IDC_QR_PIC) {
                if (code == STN_CLICKED) {
                    ToggleQrZoom(hwnd, !g_qrZoomed);
                }
                return 0;
            }
            if (g_qrZoomed) {
                if (id == IDCANCEL) {
                    ToggleQrZoom(hwnd, false);
                }
                return 0;
            }
            if (id == IDC_PEER_LIST) {
                if (code == LBN_SELCHANGE) {
                    UpdatePeerActionButtons(hwnd);
                    return 0;
                } else if (code == LBN_DBLCLK) {
                    UpdatePeerActionButtons(hwnd);
                    int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                    if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                        const auto& p = g_uiMergedPeers[sel].info;
                        if (!p.connected) {
                            SendMessageW(hwnd, WM_COMMAND, MAKEWPARAM(IDC_BTN_RECONN, BN_CLICKED),
                                reinterpret_cast<LPARAM>(GetDlgItem(hwnd, IDC_BTN_RECONN)));
                        }
                    }
                    return 0;
                }
            }
            if (id == IDC_DISC_LIST && code == LBN_DBLCLK) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_DISC_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiDiscovered.size())) {
                    const auto& d = g_uiDiscovered[sel];
                    std::string ipText = (d.port > 0 && d.port != MFilesConst::DEFAULT_PORT)
                        ? (d.ip + ":" + std::to_string(d.port))
                        : d.ip;
                    SetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_IP), Utf8ToWide(ipText).c_str());
                    PeerInfo saved;
                    if (AppConfig::Instance().FindSavedPeer(d.deviceId, saved) && !saved.pairCode.empty()) {
                        SetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_CODE), Utf8ToWide(saved.pairCode).c_str());
                    }
                    SetFocus(GetDlgItem(hwnd, IDC_EDIT_CODE));
                }
            } else if (id == IDC_BTN_CONNECT) {
                wchar_t ipW[64] = { 0 }, codeW[16] = { 0 };
                GetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_IP), ipW, 64);
                GetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_CODE), codeW, 16);
                std::string rawIp = WideToUtf8(ipW);
                std::string pairCode = WideToUtf8(codeW);
                if (rawIp.empty() || pairCode.empty()) {
                    ShowForegroundMessageBox(hwnd, L"请填写目标设备的 IP 地址以及 6 位配对码。", L"传送门", MB_ICONINFORMATION);
                    return 0;
                }
                std::string targetIp;
                uint16_t targetPort = MFilesConst::DEFAULT_PORT;
                ParseIpAndPort(rawIp, targetIp, targetPort);
                NetworkEngine::Instance().ConnectToPeer(targetIp, targetPort, pairCode);
            } else if (id == IDC_BTN_RECONN) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    const auto& p = g_uiMergedPeers[sel].info;
                    if (p.connected) {
                        ShowForegroundMessageBox(hwnd, L"该设备当前已处于连接状态。", L"传送门", MB_ICONINFORMATION);
                    } else {
                        uint16_t targetPort = (p.port > 0) ? p.port : MFilesConst::DEFAULT_PORT;
                        NetworkEngine::Instance().ConnectToPeer(p.ip, targetPort, p.pairCode, p.deviceId);
                    }
                }
            } else if (id == IDC_BTN_DISCONN) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    NetworkEngine::Instance().DisconnectPeer(g_uiMergedPeers[sel].info.deviceId);
                }
            } else if (id == IDC_BTN_DELPEER) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    const auto& p = g_uiMergedPeers[sel].info;
                    std::wstring confirmMsg = L"确定要解除并删除与 “" + Utf8ToWide(p.name) + L"” 的配对吗？\n删除后双方均会解除配对，下次连接需重新输入6位配对码。";
                    if (ShowForegroundMessageBox(hwnd, confirmMsg, L"传送门 确认删除", MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) == IDYES) {
                        NetworkEngine::Instance().UnpairPeer(p.deviceId);
                        RefreshConnectWindowLists(hwnd);
                    }
                }
            } else if (id == IDC_BTN_MOVE_UP) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel > 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    const std::string devId = g_uiMergedPeers[sel].info.deviceId;
                    if (AppConfig::Instance().MoveSavedPeerUp(devId)) {
                        RefreshConnectWindowLists(hwnd);
                    }
                }
            } else if (id == IDC_BTN_MOVE_DOWN) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel + 1 < static_cast<int>(g_uiMergedPeers.size())) {
                    const std::string devId = g_uiMergedPeers[sel].info.deviceId;
                    if (AppConfig::Instance().MoveSavedPeerDown(devId)) {
                        RefreshConnectWindowLists(hwnd);
                    }
                }
            } else if (id == IDCANCEL) {
                if (g_qrZoomed) {
                    ToggleQrZoom(hwnd, false);
                } else {
                    SaveConnectWindowRectLogical(hwnd);
                    DestroyWindow(hwnd);
                }
            }
            return 0;
        }
        case WM_DROPFILES: {
            if (g_qrZoomed) {
                ToggleQrZoom(hwnd, false);
            }
            HDROP hDrop = reinterpret_cast<HDROP>(wParam);
            UINT count = DragQueryFileW(hDrop, 0xFFFFFFFF, nullptr, 0);
            std::vector<std::wstring> filesToSend;
            for (UINT i = 0; i < count; ++i) {
                UINT len = DragQueryFileW(hDrop, i, nullptr, 0);
                if (len == 0) continue;
                std::wstring itemPath(len + 1, L'\0');
                DragQueryFileW(hDrop, i, itemPath.data(), len + 1);
                while (!itemPath.empty() && itemPath.back() == L'\0') itemPath.pop_back();
                if (itemPath.empty()) continue;

                DWORD attrs = GetFileAttributesW(itemPath.c_str());
                if (attrs == INVALID_FILE_ATTRIBUTES) continue;
                if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                    // 拖放文件夹时，仅收集该文件夹第一层内的文件，不遍历下层子文件夹
                    std::wstring searchPattern = itemPath + L"\\*";
                    WIN32_FIND_DATAW fd{};
                    HANDLE hFind = FindFirstFileW(searchPattern.c_str(), &fd);
                    if (hFind != INVALID_HANDLE_VALUE) {
                        do {
                            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
                            if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                                filesToSend.push_back(itemPath + L"\\" + fd.cFileName);
                            }
                        } while (FindNextFileW(hFind, &fd));
                        FindClose(hFind);
                    }
                } else {
                    filesToSend.push_back(itemPath);
                }
            }
            DragFinish(hDrop);
            if (!filesToSend.empty()) {
                DispatchFilesWithTargetCheck(filesToSend);
            }
            return 0;
        }
        case WM_CLOSE: {
            WINDOWPLACEMENT wp{ sizeof(wp) };
            if (GetWindowPlacement(hwnd, &wp)) {
                g_savedConnectRect = wp.rcNormalPosition;
                g_hasSavedConnectRect = true;
            }
            SaveConnectWindowRectLogical(hwnd);
            DestroyWindow(hwnd);
            return 0;
        }
        case WM_DESTROY: {
            if (!g_hasSavedConnectRect) {
                WINDOWPLACEMENT wp{ sizeof(wp) };
                if (GetWindowPlacement(hwnd, &wp)) {
                    g_savedConnectRect = wp.rcNormalPosition;
                    g_hasSavedConnectRect = true;
                }
            }
            SaveConnectWindowRectLogical(hwnd);
            if (g_hZoomedQrBmp) {
                DeleteObject(g_hZoomedQrBmp);
                g_hZoomedQrBmp = nullptr;
            }
            g_qrZoomed = false;
            g_hConnectWnd = nullptr;
            return 0;
        }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 4. 极简设置窗口 ====================
    constexpr int IDC_SET_DIR       = 601;
    constexpr int IDC_SET_BROWSE    = 602;
    constexpr int IDC_SET_PORT      = 603;
    constexpr int IDC_SET_AUTOCLIP  = 604;
    constexpr int IDC_SET_AUTOSTART = 605;
    HFONT g_hSetFont = nullptr;

    LRESULT CALLBACK SettingsWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            UINT dpi = GetWindowDpiSafe(hwnd);
            if (g_hSetFont) DeleteObject(g_hSetFont);
            g_hSetFont = CreateDpiFont(dpi);

            CreateWindowExW(0, L"STATIC", L"文件保存目录：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(18, dpi), DpiScale(102, dpi), DpiScale(22, dpi),
                hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", AppConfig::Instance().GetSaveDir().c_str(),
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
                DpiScale(118, dpi), DpiScale(15, dpi), DpiScale(252, dpi), DpiScale(25, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_SET_DIR), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"浏览...", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                DpiScale(378, dpi), DpiScale(14, dpi), DpiScale(72, dpi), DpiScale(27, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_SET_BROWSE), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"监听端口号：", WS_CHILD | WS_VISIBLE,
                DpiScale(14, dpi), DpiScale(56, dpi), DpiScale(102, dpi), DpiScale(22, dpi),
                hwnd, nullptr, g_hInst, nullptr);
            wchar_t portBuf[16] = { 0 };
            wsprintfW(portBuf, L"%u", AppConfig::Instance().GetListenPort());
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", portBuf,
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER,
                DpiScale(118, dpi), DpiScale(53, dpi), DpiScale(95, dpi), DpiScale(25, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_SET_PORT), g_hInst, nullptr);

            HWND hChkClip = CreateWindowExW(0, L"BUTTON", L"自动传送剪贴板文本",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
                DpiScale(14, dpi), DpiScale(92, dpi), DpiScale(240, dpi), DpiScale(24, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_SET_AUTOCLIP), g_hInst, nullptr);
            SendMessageW(hChkClip, BM_SETCHECK, AppConfig::Instance().GetAutoSendClipboard() ? BST_CHECKED : BST_UNCHECKED, 0);

            HWND hChkStart = CreateWindowExW(0, L"BUTTON", L"开机自动启动（静默后台启动）",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
                DpiScale(14, dpi), DpiScale(124, dpi), DpiScale(260, dpi), DpiScale(24, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_SET_AUTOSTART), g_hInst, nullptr);
            SendMessageW(hChkStart, BM_SETCHECK, AppConfig::Instance().IsAutoStartEnabled() ? BST_CHECKED : BST_UNCHECKED, 0);

            CreateWindowExW(0, L"BUTTON", L"保存设置", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                DpiScale(354, dpi), DpiScale(158, dpi), DpiScale(96, dpi), DpiScale(30, dpi),
                hwnd, reinterpret_cast<HMENU>(IDOK), g_hInst, nullptr);
            ApplyFontToChildren(hwnd, g_hSetFont);
            SetFocus(GetDlgItem(hwnd, IDC_SET_DIR));
            return 0;
        }
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            if (id == IDC_SET_BROWSE) {
                BROWSEINFOW bi{};
                bi.hwndOwner = hwnd;
                bi.lpszTitle = L"选择接收文件保存目录";
                bi.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;
                PIDLIST_ABSOLUTE pidl = SHBrowseForFolderW(&bi);
                if (pidl) {
                    wchar_t path[MAX_PATH] = { 0 };
                    if (SHGetPathFromIDListW(pidl, path)) {
                        SetWindowTextW(GetDlgItem(hwnd, IDC_SET_DIR), path);
                    }
                    CoTaskMemFree(pidl);
                }
            } else if (id == IDOK) {
                wchar_t dir[MAX_PATH] = { 0 }, portW[16] = { 0 };
                GetWindowTextW(GetDlgItem(hwnd, IDC_SET_DIR), dir, MAX_PATH);
                GetWindowTextW(GetDlgItem(hwnd, IDC_SET_PORT), portW, 16);
                int port = _wtoi(portW);
                if (wcslen(dir) == 0 || port <= 0 || port > 65535) {
                    ShowForegroundMessageBox(hwnd, L"请输入有效的保存目录和端口号（1~65535）。", L"传送门", MB_ICONWARNING);
                    return 0;
                }
                DWORD dirAttr = GetFileAttributesW(dir);
                if (dirAttr == INVALID_FILE_ATTRIBUTES || (dirAttr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                    ShowForegroundMessageBox(hwnd, L"文件保存目录不存在，请重新选择或输入已存在的有效文件夹路径。", L"传送门", MB_ICONWARNING);
                    SetFocus(GetDlgItem(hwnd, IDC_SET_DIR));
                    return 0;
                }
                bool autoClip = (SendMessageW(GetDlgItem(hwnd, IDC_SET_AUTOCLIP), BM_GETCHECK, 0, 0) == BST_CHECKED);
                bool autoStart = (SendMessageW(GetDlgItem(hwnd, IDC_SET_AUTOSTART), BM_GETCHECK, 0, 0) == BST_CHECKED);
                AppConfig::Instance().SetSaveDir(dir);
                AppConfig::Instance().SetListenPort(static_cast<uint16_t>(port));
                AppConfig::Instance().SetAutoSendClipboard(autoClip);
                AppConfig::Instance().SetAutoStartEnabled(autoStart);
                AppConfig::Instance().Save();
                if (!NetworkEngine::Instance().RestartListener(static_cast<uint16_t>(port))) {
                    ShowForegroundMessageBox(hwnd, L"新端口绑定失败，可能已被占用。", L"传送门", MB_ICONWARNING);
                }
                DestroyWindow(hwnd);
            } else if (id == IDCANCEL) {
                DestroyWindow(hwnd);
            }
            return 0;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            g_hSettingsWnd = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 5. 关于窗口（纵向移动端风格 + 模态禁用其他子窗口） ====================
    constexpr int IDC_ABOUT_ICON      = 701;
    constexpr int IDC_ABOUT_TITLE     = 702;
    constexpr int IDC_ABOUT_VER       = 703;
    constexpr int IDC_ABOUT_AUTHOR    = 704;
    constexpr int IDC_ABOUT_URL       = 705;
    constexpr int IDC_ABOUT_COPYRIGHT = 706;
    constexpr int IDC_BTN_CHECK_UPD   = 707;
    constexpr const wchar_t* kProjectUrlW = L"https://github.com/softmgr/MFiles-Public";

    HFONT g_hAboutFont      = nullptr;
    HFONT g_hAboutBoldFont  = nullptr;
    HFONT g_hAboutLinkFont  = nullptr;
    HFONT g_hAboutSmallFont = nullptr;
    HICON g_hAboutLargeIcon = nullptr;
    bool  g_isCheckingUpdate = false;

    void SetOtherSubWindowsEnabled(bool enable) {
        HWND subWnds[] = { g_hConnectWnd, g_hSettingsWnd, g_hTargetWnd, g_hProgressWnd };
        for (HWND hSub : subWnds) {
            if (hSub && IsWindow(hSub)) {
                EnableWindow(hSub, enable ? TRUE : FALSE);
            }
        }
    }

    LRESULT CALLBACK AboutWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            SetOtherSubWindowsEnabled(false);

            UINT dpi = GetWindowDpiSafe(hwnd);
            if (g_hAboutFont) DeleteObject(g_hAboutFont);
            if (g_hAboutBoldFont) DeleteObject(g_hAboutBoldFont);
            if (g_hAboutLinkFont) DeleteObject(g_hAboutLinkFont);
            if (g_hAboutSmallFont) DeleteObject(g_hAboutSmallFont);

            g_hAboutFont = CreateDpiFont(dpi, 14, FW_NORMAL);
            g_hAboutBoldFont = CreateDpiFont(dpi, 18, FW_BOLD);
            g_hAboutSmallFont = CreateDpiFont(dpi, 12, FW_NORMAL);
            g_hAboutLinkFont = CreateFontW(-DpiScale(13, dpi), 0, 0, 0, FW_NORMAL, FALSE, TRUE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei UI");

            int clientW = DpiScale(340, dpi);
            int iconPx  = DpiScale(64, dpi);
            if (g_hAboutLargeIcon && g_hAboutLargeIcon != g_hColorIcon) {
                DestroyIcon(g_hAboutLargeIcon);
            }
            g_hAboutLargeIcon = static_cast<HICON>(LoadImageW(
                g_hInst, MAKEINTRESOURCEW(IDI_APPICON), IMAGE_ICON, iconPx, iconPx, LR_DEFAULTCOLOR));
            if (!g_hAboutLargeIcon) g_hAboutLargeIcon = g_hColorIcon;

            HWND hIcon = CreateWindowExW(0, L"STATIC", nullptr,
                WS_CHILD | WS_VISIBLE | SS_ICON | SS_CENTERIMAGE,
                (clientW - iconPx) / 2, DpiScale(22, dpi), iconPx, iconPx,
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_ICON), g_hInst, nullptr);
            SendMessageW(hIcon, STM_SETICON, reinterpret_cast<WPARAM>(g_hAboutLargeIcon), 0);

            HWND hTitle = CreateWindowExW(0, L"STATIC", MFilesConst::APP_NAME,
                WS_CHILD | WS_VISIBLE | SS_CENTER,
                DpiScale(16, dpi), DpiScale(98, dpi), clientW - DpiScale(32, dpi), DpiScale(26, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_TITLE), g_hInst, nullptr);

            std::wstring verText = L"版本：" + Utf8ToWide(MFILES_VERSION_STR);
            CreateWindowExW(0, L"STATIC", verText.c_str(),
                WS_CHILD | WS_VISIBLE | SS_CENTER,
                DpiScale(16, dpi), DpiScale(130, dpi), clientW - DpiScale(32, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_VER), g_hInst, nullptr);

            std::wstring authorText = std::wstring(L"作者：") + MFilesConst::APP_AUTHOR;
            CreateWindowExW(0, L"STATIC", authorText.c_str(),
                WS_CHILD | WS_VISIBLE | SS_CENTER,
                DpiScale(16, dpi), DpiScale(156, dpi), clientW - DpiScale(32, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_AUTHOR), g_hInst, nullptr);

            HWND hUrl = CreateWindowExW(0, L"STATIC", kProjectUrlW,
                WS_CHILD | WS_VISIBLE | SS_CENTER | SS_NOTIFY,
                DpiScale(16, dpi), DpiScale(184, dpi), clientW - DpiScale(32, dpi), DpiScale(22, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_URL), g_hInst, nullptr);

            HWND hCopy = CreateWindowExW(0, L"STATIC", L"Copyright © 2026 softmgr. All rights reserved.",
                WS_CHILD | WS_VISIBLE | SS_CENTER,
                DpiScale(12, dpi), DpiScale(210, dpi), clientW - DpiScale(24, dpi), DpiScale(20, dpi),
                hwnd, reinterpret_cast<HMENU>(IDC_ABOUT_COPYRIGHT), g_hInst, nullptr);

            int btnW = DpiScale(200, dpi);
            int btnH = DpiScale(32, dpi);
            int btnX = (clientW - btnW) / 2;

            CreateWindowExW(0, L"BUTTON", L"检查更新",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                btnX, DpiScale(244, dpi), btnW, btnH,
                hwnd, reinterpret_cast<HMENU>(IDC_BTN_CHECK_UPD), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"关闭",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                btnX, DpiScale(284, dpi), btnW, btnH,
                hwnd, reinterpret_cast<HMENU>(IDCANCEL), g_hInst, nullptr);

            ApplyFontToChildren(hwnd, g_hAboutFont);
            SendMessageW(hTitle, WM_SETFONT, reinterpret_cast<WPARAM>(g_hAboutBoldFont), TRUE);
            SendMessageW(hUrl, WM_SETFONT, reinterpret_cast<WPARAM>(g_hAboutLinkFont), TRUE);
            SendMessageW(hCopy, WM_SETFONT, reinterpret_cast<WPARAM>(g_hAboutSmallFont), TRUE);
            return 0;
        }
        case WM_CTLCOLORSTATIC: {
            HDC hdc = reinterpret_cast<HDC>(wParam);
            HWND hCtrl = reinterpret_cast<HWND>(lParam);
            if (hCtrl == GetDlgItem(hwnd, IDC_ABOUT_URL)) {
                SetTextColor(hdc, RGB(0, 102, 204));
                SetBkMode(hdc, TRANSPARENT);
                return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_BTNFACE));
            }
            if (hCtrl == GetDlgItem(hwnd, IDC_ABOUT_COPYRIGHT)) {
                SetTextColor(hdc, GetSysColor(COLOR_GRAYTEXT));
                SetBkMode(hdc, TRANSPARENT);
                return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_BTNFACE));
            }
            break;
        }
        case WM_SETCURSOR: {
            HWND hCtrl = reinterpret_cast<HWND>(wParam);
            if (hCtrl == GetDlgItem(hwnd, IDC_ABOUT_URL)) {
                SetCursor(LoadCursorW(nullptr, IDC_HAND));
                return TRUE;
            }
            break;
        }
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == IDC_ABOUT_URL && code == STN_CLICKED) {
                ShellExecuteW(nullptr, L"open", kProjectUrlW, nullptr, nullptr, SW_SHOWNORMAL);
            } else if (id == IDC_BTN_CHECK_UPD) {
                if (g_isCheckingUpdate) return 0;
                g_isCheckingUpdate = true;
                HWND hBtn = GetDlgItem(hwnd, IDC_BTN_CHECK_UPD);
                EnableWindow(hBtn, FALSE);
                SetWindowTextW(hBtn, L"正在检查...");
                std::thread([]() {
                    auto* res = new UpdateCheckResult(FetchLatestGithubRelease());
                    PostMessageW(g_hMainWnd, WM_UPDATE_CHECK_DONE, 0, reinterpret_cast<LPARAM>(res));
                }).detach();
            } else if (id == IDCANCEL || id == IDOK) {
                DestroyWindow(hwnd);
            }
            return 0;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            g_hAboutWnd = nullptr;
            SetOtherSubWindowsEnabled(true);
            if (g_hSettingsWnd && IsWindow(g_hSettingsWnd) && IsWindowVisible(g_hSettingsWnd)) {
                SetForegroundWindow(g_hSettingsWnd);
            } else if (g_hConnectWnd && IsWindow(g_hConnectWnd) && IsWindowVisible(g_hConnectWnd)) {
                SetForegroundWindow(g_hConnectWnd);
            }
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 6. 托盘菜单与主消息循环 ====================
    std::vector<PeerInfo> g_menuConnectedPeers;

    void ShowTrayContextMenu(HWND hwnd) {
        HMENU hMenu = CreatePopupMenu();
        g_menuConnectedPeers = NetworkEngine::Instance().GetConnectedPeers();

        std::wstring header = L"本机配对码：" + Utf8ToWide(NetworkEngine::Instance().GetIdentity().pairCode) +
            L"（已连接 " + std::to_wstring(g_menuConnectedPeers.size()) + L" 台）";
        AppendMenuW(hMenu, MF_STRING | MF_DISABLED, 0, header.c_str());
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_CONNECT, L"连接与设备管理(&C)...");

        if (!g_menuConnectedPeers.empty()) {
            HMENU hDisconnSub = CreatePopupMenu();
            for (size_t i = 0; i < g_menuConnectedPeers.size(); ++i) {
                std::wstring prefix = (i < 9) ? (L"(&" + std::to_wstring(i + 1) + L") ") : L"";
                std::wstring label = L"断开 " + prefix + Utf8ToWide(g_menuConnectedPeers[i].name + " (" + g_menuConnectedPeers[i].ip + ")");
                AppendMenuW(hDisconnSub, MF_STRING, IDM_DISCONNECT_BASE + i, label.c_str());
            }
            AppendMenuW(hMenu, MF_POPUP, reinterpret_cast<UINT_PTR>(hDisconnSub), L"手动断开连接(&D)");
        }

        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_SEND_FILES, L"传送文件(&F)...");
        AppendMenuW(hMenu, MF_STRING, IDM_SEND_CLIP, L"传送剪贴板(&V)");
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_OPEN_RECV_DIR, L"打开接收目录(&O)");
        AppendMenuW(hMenu, MF_STRING, IDM_HISTORY, L"传输历史(&H)...");
        AppendMenuW(hMenu, MF_STRING, IDM_SETTINGS, L"设置(&S)...");
        AppendMenuW(hMenu, MF_STRING, IDM_ABOUT, L"关于(&A)...");
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_EXIT, L"退出应用(&X)");

        POINT pt{};
        GetCursorPos(&pt);
        SetForegroundWindow(hwnd);
        TrackPopupMenu(hMenu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0, g_hMainWnd, nullptr);
        DestroyMenu(hMenu);
    }

    void OpenMultiFileDialogAndSend(HWND hwnd) {
        std::vector<wchar_t> fileBuf(65536, L'\0');
        OPENFILENAMEW ofn{};
        ofn.lStructSize = sizeof(ofn);
        HWND ownerWnd = ResolveForegroundDialogOwner(hwnd);
        if (ownerWnd && IsWindow(ownerWnd)) {
            SetForegroundWindow(ownerWnd);
        }
        ofn.hwndOwner = ownerWnd;
        ofn.lpstrFilter = L"所有文件 (*.*)\0*.*\0";
        ofn.lpstrFile = fileBuf.data();
        ofn.nMaxFile = static_cast<DWORD>(fileBuf.size());
        ofn.Flags = OFN_EXPLORER | OFN_ALLOWMULTISELECT | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
        if (!GetOpenFileNameW(&ofn)) return;

        std::vector<std::wstring> selectedFiles;
        const wchar_t* p = fileBuf.data();
        std::wstring first = p;
        p += first.size() + 1;
        if (*p == L'\0') {
            selectedFiles.push_back(first);
        } else {
            while (*p != L'\0') {
                std::wstring name = p;
                selectedFiles.push_back(first + L"\\" + name);
                p += name.size() + 1;
            }
        }
        DispatchFilesWithTargetCheck(selectedFiles);
    }

    LRESULT CALLBACK MainWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            std::string initClip;
            if (GetClipboardUtf8Text(hwnd, initClip)) {
                g_lastKnownClipNorm = NormalizeClipText(initClip);
            }
            g_lastClipSeq = GetClipboardSequenceNumber();
            AddClipboardFormatListener(hwnd);
            return 0;
        }

        case WM_CLIPBOARDUPDATE: {
            DWORD seq = GetClipboardSequenceNumber();
            if (seq == g_lastClipSeq) return 0;
            g_lastClipSeq = seq;

            std::string rawClip;
            if (!GetClipboardUtf8Text(hwnd, rawClip) || rawClip.empty()) {
                return 0;
            }
            std::string norm = NormalizeClipText(rawClip);
            if (!AppConfig::Instance().GetAutoSendClipboard()) {
                g_lastKnownClipNorm = norm;
                return 0;
            }
            if (GetTickCount64() < g_ignoreClipUntilTick || norm == g_lastKnownClipNorm) {
                g_lastKnownClipNorm = norm;
                return 0;
            }
            g_lastKnownClipNorm = norm;
            DispatchClipboardWithTargetCheck(rawClip, false);
            return 0;
        }

        case WM_TIMER:
            if (wParam == 9001) {
                KillTimer(hwnd, 9001);
                UpdateTrayAppearance();
            }
            return 0;

        case WM_TRAYICON:
            if (lParam == WM_RBUTTONUP) {
                ShowTrayContextMenu(hwnd);
            } else if (lParam == WM_LBUTTONDBLCLK) {
                SendMessageW(hwnd, WM_COMMAND, IDM_CONNECT, 0);
                PostMessageW(hwnd, WM_COMMAND, IDM_CONNECT, 0); // 确保双击松开后窗口置前
            }
            return 0;

        case WM_COMMAND: {
            UINT id = LOWORD(wParam);
            if (id == IDM_CONNECT) {
                HideTrayBalloon();
                if (g_hAboutWnd && IsWindow(g_hAboutWnd)) {
                    SetForegroundWindow(g_hAboutWnd);
                    return 0;
                }
                if (!g_hConnectWnd || !IsWindow(g_hConnectWnd)) {
                    UINT dpi = GetWindowDpiSafe(hwnd);
                    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_CLIPCHILDREN | WS_VISIBLE;
                    RECT wrc = CalcWindowRectForClient(kConnectMinClientW, kConnectMinClientH, style, WS_EX_TOPMOST, dpi);
                    int minW = wrc.right - wrc.left;
                    int minH = wrc.bottom - wrc.top;
                    int x = 0, y = 0, w = minW, h = minH;

                    int savedLogX = 0, savedLogY = 0, savedLogW = 0, savedLogH = 0;
                    bool hasSavedIni = LoadConnectWindowRectLogical(savedLogX, savedLogY, savedLogW, savedLogH);
                    if (hasSavedIni) {
                        w = std::max(minW, MulDiv(savedLogW, static_cast<int>(dpi), 96));
                        h = std::max(minH, MulDiv(savedLogH, static_cast<int>(dpi), 96));
                        x = MulDiv(savedLogX, static_cast<int>(dpi), 96);
                        y = MulDiv(savedLogY, static_cast<int>(dpi), 96);

                        POINT centerPt{ x + w / 2, y + h / 2 };
                        HMONITOR hMon = MonitorFromPoint(centerPt, MONITOR_DEFAULTTONEAREST);
                        MONITORINFO mi{ sizeof(mi) };
                        if (GetMonitorInfoW(hMon, &mi)) {
                            const RECT& wa = mi.rcWork;
                            int waW = wa.right - wa.left;
                            int waH = wa.bottom - wa.top;
                            if (w > waW) w = waW;
                            if (h > waH) h = waH;
                            if (x + w > wa.right) x = wa.right - w;
                            if (y + h > wa.bottom) y = wa.bottom - h;
                            if (x < wa.left) x = wa.left;
                            if (y < wa.top) y = wa.top;
                        }
                    } else {
                        RECT wa{};
                        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
                        int waW = wa.right - wa.left;
                        int waH = wa.bottom - wa.top;
                        if (w > waW) w = waW;
                        if (h > waH) h = waH;
                        x = wa.left + (waW - w) / 2;
                        y = wa.top + (waH - h) / 2;
                    }

                    // hWndParent 传 nullptr，确保最小化到任务栏而非任务栏上方小标题栏条
                    g_hConnectWnd = CreateWindowExW(WS_EX_TOPMOST, L"MFilesConnectClass", L"传送门 - 连接与设备管理",
                        style, x, y, w, h,
                        nullptr, nullptr, g_hInst, nullptr);
                    RefreshConnectHeaderAndQr(g_hConnectWnd);
                    RefreshConnectWindowLists(g_hConnectWnd);
                    RefreshConnectLogs(g_hConnectWnd);
                }
                if (IsIconic(g_hConnectWnd)) {
                    ShowWindow(g_hConnectWnd, SW_RESTORE);
                    OpenIcon(g_hConnectWnd);
                }
                SetWindowPos(g_hConnectWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
                SetForegroundWindow(g_hConnectWnd);
            } else if (id == IDM_SEND_FILES) {
                OpenMultiFileDialogAndSend(hwnd);
            } else if (id == IDM_SEND_CLIP) {
                auto peers = NetworkEngine::Instance().GetConnectedPeers();
                if (peers.empty()) {
                    ShowForegroundMessageBox(hwnd, BuildNoPeerPromptWithLocalInfo(), L"传送门", MB_ICONINFORMATION);
                    return 0;
                }
                std::string clip;
                if (!GetClipboardUtf8Text(hwnd, clip) || clip.empty()) {
                    ShowForegroundMessageBox(hwnd, L"当前剪贴板中没有文本内容。", L"传送门", MB_ICONINFORMATION);
                } else {
                    g_lastKnownClipNorm = NormalizeClipText(clip);
                    DispatchClipboardWithTargetCheck(clip, true);
                }
            } else if (id == IDM_OPEN_RECV_DIR) {
                ShellExecuteW(nullptr, L"open", AppConfig::Instance().GetSaveDir().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
            } else if (id == IDM_HISTORY) {
                if (g_hAboutWnd && IsWindow(g_hAboutWnd)) {
                    SetForegroundWindow(g_hAboutWnd);
                    return 0;
                }
                HistoryWindow::Instance().ShowOrActivate(g_hInst, nullptr);
            } else if (id == IDM_SETTINGS) {
                if (g_hAboutWnd && IsWindow(g_hAboutWnd)) {
                    SetForegroundWindow(g_hAboutWnd);
                    return 0;
                }
                if (!g_hSettingsWnd || !IsWindow(g_hSettingsWnd)) {
                    UINT dpi = GetWindowDpiSafe(hwnd);
                    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE;
                    RECT wrc = CalcWindowRectForClient(464, 204, style, 0, dpi);
                    int w = wrc.right - wrc.left;
                    int h = wrc.bottom - wrc.top;
                    RECT wa{};
                    SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
                    g_hSettingsWnd = CreateWindowExW(WS_EX_TOPMOST, L"MFilesSettingsClass", L"传送门 - 设置",
                        style, (wa.left + wa.right - w) / 2, (wa.top + wa.bottom - h) / 2, w, h,
                        hwnd, nullptr, g_hInst, nullptr);
                }
                if (IsIconic(g_hSettingsWnd)) {
                    ShowWindow(g_hSettingsWnd, SW_RESTORE);
                }
                SetForegroundWindow(g_hSettingsWnd);
            } else if (id == IDM_ABOUT) {
                if (!g_hAboutWnd || !IsWindow(g_hAboutWnd)) {
                    UINT dpi = GetWindowDpiSafe(hwnd);
                    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE;
                    RECT wrc = CalcWindowRectForClient(340, 334, style, WS_EX_TOPMOST, dpi);
                    int w = wrc.right - wrc.left;
                    int h = wrc.bottom - wrc.top;
                    RECT wa{};
                    SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
                    g_hAboutWnd = CreateWindowExW(WS_EX_TOPMOST, L"MFilesAboutClass", L"关于",
                        style, (wa.left + wa.right - w) / 2, (wa.top + wa.bottom - h) / 2, w, h,
                        hwnd, nullptr, g_hInst, nullptr);
                }
                SetOtherSubWindowsEnabled(false);
                if (IsIconic(g_hAboutWnd)) {
                    ShowWindow(g_hAboutWnd, SW_RESTORE);
                }
                SetWindowPos(g_hAboutWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
                SetForegroundWindow(g_hAboutWnd);
            } else if (id == IDM_EXIT) {
                auto peers = NetworkEngine::Instance().GetConnectedPeers();
                if (!peers.empty()) {
                    std::wstring warn = L"当前仍有 " + std::to_wstring(peers.size()) + L" 台设备处于连接状态，确定要退出 传送门 吗？";
                    if (ShowForegroundMessageBox(hwnd, warn.c_str(), L"退出确认", MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) != IDYES) {
                        return 0;
                    }
                }
                DestroyWindow(hwnd);
            } else if (id >= IDM_DISCONNECT_BASE && id < IDM_DISCONNECT_BASE + g_menuConnectedPeers.size()) {
                NetworkEngine::Instance().DisconnectPeer(g_menuConnectedPeers[id - IDM_DISCONNECT_BASE].deviceId);
            }
            return 0;
        }

        case WM_UPDATE_CHECK_DONE: {
            g_isCheckingUpdate = false;
            if (g_hAboutWnd && IsWindow(g_hAboutWnd)) {
                HWND hBtn = GetDlgItem(g_hAboutWnd, IDC_BTN_CHECK_UPD);
                if (hBtn) {
                    EnableWindow(hBtn, TRUE);
                    SetWindowTextW(hBtn, L"检查更新");
                }
            }
            auto* res = reinterpret_cast<UpdateCheckResult*>(lParam);
            if (res) {
                HWND owner = (g_hAboutWnd && IsWindow(g_hAboutWnd)) ? g_hAboutWnd : hwnd;
                if (!res->success) {
                    ShowForegroundMessageBox(owner, L"检查更新失败：" + Utf8ToWide(res->errorMsg), L"传送门", MB_ICONWARNING);
                } else if (res->hasNewVersion) {
                    std::wstring prompt = L"发现新版本：" + Utf8ToWide(res->latestVersion) +
                        L"\n当前版本：" + Utf8ToWide(MFILES_VERSION_STR) +
                        L"\n\n是否立即前往下载页面更新？";
                    if (ShowForegroundMessageBox(owner, prompt, L"发现新版本", MB_YESNO | MB_ICONINFORMATION) == IDYES) {
                        ShellExecuteW(nullptr, L"open", Utf8ToWide(res->htmlUrl).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                    }
                } else {
                    ShowForegroundMessageBox(owner, L"已是最新版", L"传送门", MB_ICONINFORMATION);
                }
                delete res;
            }
            return 0;
        }

        case WM_UPDATE_PEERS:
            UpdateTrayAppearance();
            RefreshConnectWindowLists(g_hConnectWnd);
            return 0;

        case WM_UPDATE_DISCOVERY:
            RefreshConnectWindowLists(g_hConnectWnd);
            return 0;

        case WM_UPDATE_LOGS:
            RefreshConnectLogs(g_hConnectWnd);
            return 0;

        case WM_SHOW_BALLOON: {
            auto* pPair = reinterpret_cast<std::pair<std::wstring, std::wstring>*>(lParam);
            if (pPair) {
                ShowTrayBalloon(pPair->first, pPair->second);
                delete pPair;
            }
            return 0;
        }

        case WM_UPDATE_PROGRESS:
            RefreshProgressUI();
            return 0;

        case WM_RECV_CLIPBOARD: {
            auto* pText = reinterpret_cast<std::string*>(lParam);
            if (pText) {
                g_ignoreClipUntilTick = GetTickCount64() + 1500;
                g_lastKnownClipNorm = NormalizeClipText(*pText);
                SetClipboardUtf8Text(hwnd, *pText);
                g_lastClipSeq = GetClipboardSequenceNumber();
                delete pText;
            }
            return 0;
        }

        case WM_SHOW_ALERT: {
            auto* pMsg = reinterpret_cast<std::wstring*>(lParam);
            if (pMsg) {
                ShowForegroundMessageBox(g_hConnectWnd ? g_hConnectWnd : hwnd, pMsg->c_str(), L"传送门 提示", MB_ICONWARNING);
                delete pMsg;
            }
            return 0;
        }

        case WM_PEER_CONNECTED: {
            if (g_hConnectWnd && IsWindow(g_hConnectWnd) && g_qrZoomed) {
                ToggleQrZoom(g_hConnectWnd, false);
            }
            return 0;
        }

        case WM_DESTROY:
            RemoveClipboardFormatListener(hwnd);
            HideTrayBalloon();
            Shell_NotifyIconW(NIM_DELETE, &g_nid);
            NetworkEngine::Instance().Stop();
            if (g_hCachedQrBmp) {
                DeleteObject(g_hCachedQrBmp);
                g_hCachedQrBmp = nullptr;
            }
            PostQuitMessage(0);
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR, int) {
    HANDLE hMutex = CreateMutexW(nullptr, TRUE, L"Local\\MFiles_CrossLayer_SingleInstance");
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        if (!HasSilentArg()) {
            HWND hFirstMain = FindWindowW(L"MFilesMainClass", L"传送门");
            if (!hFirstMain) {
                hFirstMain = FindWindowW(L"MFilesMainClass", nullptr);
            }
            if (hFirstMain && IsWindow(hFirstMain)) {
                DWORD firstPid = 0;
                GetWindowThreadProcessId(hFirstMain, &firstPid);
                if (firstPid != 0) {
                    AllowSetForegroundWindow(firstPid);
                }
                DWORD_PTR dwResult = 0;
                SendMessageTimeoutW(hFirstMain, WM_COMMAND, IDM_CONNECT, 0,
                    SMTO_ABORTIFHUNG | SMTO_NORMAL, 1500, &dwResult);
            }
        }
        if (hMutex) CloseHandle(hMutex);
        return 0;
    }

    g_hInst = hInstance;
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    INITCOMMONCONTROLSEX icc{ sizeof(icc), ICC_PROGRESS_CLASS };
    InitCommonControlsEx(&icc);

    CryptoEngine::Instance().Init(MFilesConst::PSK_SECRET);
    AppConfig::Instance().Load();

    g_hColorIcon = LoadIconW(hInstance, MAKEINTRESOURCEW(IDI_APPICON));
    if (!g_hColorIcon) g_hColorIcon = LoadIconW(nullptr, IDI_APPLICATION);
    g_hGrayIcon  = CreateGrayscaleIcon(g_hColorIcon);

    auto regClass = [&](const wchar_t* name, WNDPROC proc) {
        WNDCLASSEXW wc{ sizeof(wc) };
        wc.lpfnWndProc = proc;
        wc.hInstance = hInstance;
        wc.hIcon = g_hColorIcon;
        wc.hIconSm = g_hColorIcon;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_BTNFACE + 1);
        wc.lpszClassName = name;
        RegisterClassExW(&wc);
    };
    regClass(L"MFilesMainClass", MainWndProc);
    regClass(L"MFilesConnectClass", ConnectWndProc);
    regClass(L"MFilesSplitterClass", PeerSplitterWndProc);
    regClass(L"MFilesSettingsClass", SettingsWndProc);
    regClass(L"MFilesAboutClass", AboutWndProc);
    regClass(L"MFilesTargetSelectClass", TargetSelectProc);
    regClass(L"MFilesProgressClass", ProgressWndProc);

    g_hMainWnd = CreateWindowExW(0, L"MFilesMainClass", L"传送门", WS_OVERLAPPEDWINDOW,
        0, 0, 0, 0, nullptr, nullptr, hInstance, nullptr);

    bool isSilent = HasSilentArg();

    g_nid.cbSize = sizeof(g_nid);
    g_nid.hWnd = g_hMainWnd;
    g_nid.uID = 1;
    g_nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    g_nid.uCallbackMessage = WM_TRAYICON;
    g_nid.hIcon = isSilent ? (g_hGrayIcon ? g_hGrayIcon : g_hColorIcon) : g_hColorIcon;
    wcscpy_s(g_nid.szTip, L"传送门");
    Shell_NotifyIconW(NIM_ADD, &g_nid);

    auto& net = NetworkEngine::Instance();
    net.onPeersChanged      = []() { PostMessageW(g_hMainWnd, WM_UPDATE_PEERS, 0, 0); };
    net.onDiscoveryChanged  = []() { PostMessageW(g_hMainWnd, WM_UPDATE_DISCOVERY, 0, 0); };
    net.onProgressChanged   = []() { PostMessageW(g_hMainWnd, WM_UPDATE_PROGRESS, 0, 0); };
    net.onLogsChanged       = []() { PostMessageW(g_hMainWnd, WM_UPDATE_LOGS, 0, 0); };
    net.onPeerConnected     = []() { PostMessageW(g_hMainWnd, WM_PEER_CONNECTED, 0, 0); };
    net.onTrayNotify        = [](const std::wstring& title, const std::wstring& msg) {
        auto* pPair = new std::pair<std::wstring, std::wstring>(title, msg);
        PostMessageW(g_hMainWnd, WM_SHOW_BALLOON, 0, reinterpret_cast<LPARAM>(pPair));
    };
    net.onClipboardReceived = [](const std::string& t) {
        PostMessageW(g_hMainWnd, WM_RECV_CLIPBOARD, 0, reinterpret_cast<LPARAM>(new std::string(t)));
    };
    net.onAlert = [](const std::wstring& m) {
        PostMessageW(g_hMainWnd, WM_SHOW_ALERT, 0, reinterpret_cast<LPARAM>(new std::wstring(m)));
    };

    if (!net.Start(AppConfig::Instance().GetListenPort())) {
        ShowForegroundMessageBox(nullptr, L"监听端口绑定失败，请在设置中更换端口。", L"传送门", MB_ICONERROR);
    } else if (!isSilent) {
        ShowTrayBalloon(L"传送门 已启动", L"本机固定配对码：" + Utf8ToWide(net.GetIdentity().pairCode));
    } else {
        UpdateTrayAppearance();
    }

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0)) {
        HWND hActive = GetActiveWindow();
        if (g_hConnectWnd && IsWindow(g_hConnectWnd) && hActive == g_hConnectWnd) {
            if (msg.message == WM_KEYDOWN && msg.wParam == VK_RETURN) {
                HWND hFocus = GetFocus();
                HWND hEditCode = GetDlgItem(g_hConnectWnd, IDC_EDIT_CODE);
                HWND hBtnConn  = GetDlgItem(g_hConnectWnd, IDC_BTN_CONNECT);
                if (hFocus == hEditCode) {
                    if (hBtnConn && IsWindowEnabled(hBtnConn)) {
                        SendMessageW(g_hConnectWnd, WM_COMMAND,
                            MAKEWPARAM(IDC_BTN_CONNECT, BN_CLICKED),
                            reinterpret_cast<LPARAM>(hBtnConn));
                    }
                    continue;
                }
            }
            if (msg.message == WM_KEYDOWN && msg.wParam == VK_F1) {
                if (g_qrZoomed) {
                    ToggleQrZoom(g_hConnectWnd, false);
                }
                PostMessageW(g_hMainWnd, WM_COMMAND, IDM_SEND_FILES, 0);
                continue;
            }
            if (msg.message == WM_KEYDOWN && msg.wParam == 'V') {
                bool ctrlDown  = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                bool shiftDown = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                bool altDown   = (GetKeyState(VK_MENU) & 0x8000) != 0;
                if (ctrlDown && !shiftDown && !altDown) {
                    HWND hFocus = GetFocus();
                    HWND hEditIp   = GetDlgItem(g_hConnectWnd, IDC_EDIT_IP);
                    HWND hEditCode = GetDlgItem(g_hConnectWnd, IDC_EDIT_CODE);
                    HWND hEditLog  = GetDlgItem(g_hConnectWnd, IDC_LOG_EDIT);
                    if (hFocus != hEditIp && hFocus != hEditCode && hFocus != hEditLog) {
                        SendMessageW(g_hMainWnd, WM_COMMAND, IDM_SEND_CLIP, 0);
                        continue;
                    }
                }
            }
        }
        if (hActive && (hActive == g_hConnectWnd || hActive == g_hSettingsWnd || hActive == g_hAboutWnd || hActive == g_hTargetWnd || hActive == g_hProgressWnd)) {
            if (IsDialogMessageW(hActive, &msg)) {
                continue;
            }
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_hGrayIcon) DestroyIcon(g_hGrayIcon);
    if (g_hAboutLargeIcon && g_hAboutLargeIcon != g_hColorIcon) DestroyIcon(g_hAboutLargeIcon);
    if (hMutex) CloseHandle(hMutex);
    CoUninitialize();
    return 0;
}
