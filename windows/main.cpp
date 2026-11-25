#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>
#include <shellapi.h>
#include <commctrl.h>
#include <commdlg.h>
#include <shlobj.h>
#include <objbase.h>
#include <string>
#include <vector>
#include <cstdio>
#include "Constants.h"
#include "Crypto.h"
#include "Config.h"
#include "NetworkEngine.h"
#include "resource.h"

#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "gdi32.lib")

namespace {
    constexpr UINT WM_TRAYICON          = WM_APP + 1;
    constexpr UINT WM_UPDATE_PEERS      = WM_APP + 2;
    constexpr UINT WM_UPDATE_DISCOVERY  = WM_APP + 3;
    constexpr UINT WM_UPDATE_PROGRESS   = WM_APP + 4;
    constexpr UINT WM_RECV_CLIPBOARD    = WM_APP + 5;
    constexpr UINT WM_SHOW_ALERT        = WM_APP + 6;

    enum MenuCmdId {
        IDM_CONNECT         = 1001,
        IDM_SEND_FILES      = 1002,
        IDM_SEND_CLIP       = 1003,
        IDM_OPEN_RECV_DIR   = 1004,
        IDM_SETTINGS        = 1005,
        IDM_EXIT            = 1006,
        IDM_DISCONNECT_BASE = 2000
    };

    HINSTANCE g_hInst = nullptr;
    HWND g_hMainWnd     = nullptr;
    HWND g_hConnectWnd  = nullptr;
    HWND g_hProgressWnd = nullptr;
    HICON g_hColorIcon  = nullptr;
    HICON g_hGrayIcon   = nullptr;
    NOTIFYICONDATAW g_nid{};

    // 剪贴板真实变更比对（彻底消除启动、连接、后台程序触碰剪贴板时的误发送）
    std::string g_lastKnownClipText;

    // 多设备发送确认上下文
    enum class PendingActionType { None, SendFiles, SendClipboard };
    struct PendingSendAction {
        PendingActionType type = PendingActionType::None;
        std::vector<std::wstring> files;
        std::string clipboardText;
        std::vector<PeerInfo> candidates;
    } g_pendingSend;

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

    HFONT GetUIFont() {
        static HFONT hFont = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei UI");
        return hFont;
    }

    void ApplyFontRecursive(HWND hParent) {
        EnumChildWindows(hParent, [](HWND hChild, LPARAM lParam) -> BOOL {
            SendMessageW(hChild, WM_SETFONT, lParam, TRUE);
            return TRUE;
        }, reinterpret_cast<LPARAM>(GetUIFont()));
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
            tip = L"MFiles 本机配对码：" + codeW;
            g_nid.hIcon = g_hGrayIcon ? g_hGrayIcon : g_hColorIcon;
        } else {
            tip = L"MFiles 本机配对码：" + codeW + L"（已连接 " + std::to_wstring(peers.size()) + L" 台）";
            g_nid.hIcon = g_hColorIcon;
        }
        g_nid.uFlags = NIF_ICON | NIF_TIP;
        wcsncpy_s(g_nid.szTip, tip.c_str(), _TRUNCATE);
        Shell_NotifyIconW(NIM_MODIFY, &g_nid);
    }

    void ShowTrayBalloon(const std::wstring& title, const std::wstring& msg) {
        g_nid.uFlags = NIF_INFO;
        wcsncpy_s(g_nid.szInfoTitle, title.c_str(), _TRUNCATE);
        wcsncpy_s(g_nid.szInfo, msg.c_str(), _TRUNCATE);
        g_nid.dwInfoFlags = NIIF_INFO;
        Shell_NotifyIconW(NIM_MODIFY, &g_nid);
        UpdateTrayAppearance();
    }

    std::string GetClipboardUtf8Text(HWND hOwner) {
        if (!OpenClipboard(hOwner)) return {};
        std::string res;
        HANDLE hData = GetClipboardData(CF_UNICODETEXT);
        if (hData) {
            auto* pText = static_cast<const wchar_t*>(GlobalLock(hData));
            if (pText) {
                res = WideToUtf8(pText);
                GlobalUnlock(hData);
            }
        }
        CloseClipboard();
        return res;
    }

    void SetClipboardUtf8Text(HWND hOwner, const std::string& utf8) {
        std::wstring w = Utf8ToWide(utf8);
        if (!OpenClipboard(hOwner)) return;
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

    // ==================== 1. 多设备发送确认小窗口 ====================
    constexpr int IDC_TARGET_LIST   = 301;
    constexpr int IDC_TARGET_OK     = 302;
    constexpr int IDC_TARGET_CANCEL = 303;

    LRESULT CALLBACK TargetSelectProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            CreateWindowExW(0, L"STATIC", L"当前连接了多台设备，请选择要发送的目标设备（可多选）：",
                WS_CHILD | WS_VISIBLE, 14, 12, 340, 22, hwnd, nullptr, g_hInst, nullptr);
            HWND hList = CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_MULTIPLESEL | LBS_NOINTEGRALHEIGHT,
                14, 40, 340, 140, hwnd, reinterpret_cast<HMENU>(IDC_TARGET_LIST), g_hInst, nullptr);
            for (size_t i = 0; i < g_pendingSend.candidates.size(); ++i) {
                const auto& p = g_pendingSend.candidates[i];
                std::wstring item = Utf8ToWide(p.name + " (" + p.ip + ")");
                SendMessageW(hList, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
                SendMessageW(hList, LB_SETSEL, TRUE, static_cast<LPARAM>(i)); // 默认全选
            }
            CreateWindowExW(0, L"BUTTON", L"确认发送", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                164, 192, 90, 28, hwnd, reinterpret_cast<HMENU>(IDC_TARGET_OK), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"取消", WS_CHILD | WS_VISIBLE,
                264, 192, 90, 28, hwnd, reinterpret_cast<HMENU>(IDC_TARGET_CANCEL), g_hInst, nullptr);
            ApplyFontRecursive(hwnd);
            return 0;
        }
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            if (id == IDC_TARGET_OK) {
                HWND hList = GetDlgItem(hwnd, IDC_TARGET_LIST);
                std::vector<std::string> selectedIds;
                for (size_t i = 0; i < g_pendingSend.candidates.size(); ++i) {
                    if (SendMessageW(hList, LB_GETSEL, i, 0) > 0) {
                        selectedIds.push_back(g_pendingSend.candidates[i].deviceId);
                    }
                }
                if (selectedIds.empty()) {
                    MessageBoxW(hwnd, L"请至少选择一台目标设备。", L"MFiles", MB_ICONINFORMATION);
                    return 0;
                }
                if (g_pendingSend.type == PendingActionType::SendFiles) {
                    NetworkEngine::Instance().SendFilesToTargets(g_pendingSend.files, selectedIds);
                } else if (g_pendingSend.type == PendingActionType::SendClipboard) {
                    NetworkEngine::Instance().SendClipboardToTargets(g_pendingSend.clipboardText, selectedIds);
                }
                g_pendingSend.type = PendingActionType::None;
                DestroyWindow(hwnd);
            } else if (id == IDC_TARGET_CANCEL) {
                g_pendingSend.type = PendingActionType::None;
                DestroyWindow(hwnd);
            }
            return 0;
        }
        case WM_CLOSE:
            g_pendingSend.type = PendingActionType::None;
            DestroyWindow(hwnd);
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    void OpenTargetSelectionDialog() {
        RECT rc{};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc, 0);
        int w = 384, h = 268;
        int x = (rc.left + rc.right - w) / 2;
        int y = (rc.top + rc.bottom - h) / 2;
        HWND hDlg = CreateWindowExW(WS_EX_TOPMOST | WS_EX_DLGMODALFRAME, L"MFilesTargetSelectClass", L"选择接收设备",
            WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_VISIBLE, x, y, w, h, g_hMainWnd, nullptr, g_hInst, nullptr);
        SetForegroundWindow(hDlg);
    }

    void DispatchFilesWithTargetCheck(const std::vector<std::wstring>& files) {
        if (files.empty()) return;
        auto peers = NetworkEngine::Instance().GetConnectedPeers();
        if (peers.empty()) {
            MessageBoxW(g_hMainWnd, L"当前没有已连接的设备，请先点击托盘菜单中的“连接与设备管理...”进行配对连接。", L"MFiles", MB_ICONINFORMATION);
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

    void DispatchClipboardWithTargetCheck(const std::string& text) {
        if (text.empty()) return;
        auto peers = NetworkEngine::Instance().GetConnectedPeers();
        if (peers.empty()) return;
        if (peers.size() == 1) {
            NetworkEngine::Instance().SendClipboardToTargets(text, { peers[0].deviceId });
            return;
        }
        g_pendingSend.type = PendingActionType::SendClipboard;
        g_pendingSend.clipboardText = text;
        g_pendingSend.candidates = peers;
        OpenTargetSelectionDialog();
    }

    // ==================== 2. 传送进度条窗口（支持中止） ====================
    constexpr int IDC_PROG_LABEL = 401;
    constexpr int IDC_PROG_BAR   = 402;
    constexpr int IDC_PROG_STAT  = 403;
    constexpr int IDC_PROG_ABORT = 404;

    void RefreshProgressUI() {
        auto snap = NetworkEngine::Instance().GetProgress();
        if (!snap.active) {
            if (g_hProgressWnd && IsWindow(g_hProgressWnd)) {
                DestroyWindow(g_hProgressWnd);
                g_hProgressWnd = nullptr;
            }
            return;
        }
        if (!g_hProgressWnd || !IsWindow(g_hProgressWnd)) {
            RECT rc{};
            SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc, 0);
            int w = 420, h = 175;
            g_hProgressWnd = CreateWindowExW(WS_EX_TOPMOST, L"MFilesProgressClass", L"MFiles 文件传输",
                WS_POPUP | WS_CAPTION | WS_VISIBLE,
                rc.right - w - 20, rc.bottom - h - 20, w, h, g_hMainWnd, nullptr, g_hInst, nullptr);
        }
        std::wstring title = (snap.isSending ? L"正在发送至 " : L"正在接收自 ") +
            Utf8ToWide(snap.peerName) + L"：" + Utf8ToWide(snap.currentFile);
        SetWindowTextW(GetDlgItem(g_hProgressWnd, IDC_PROG_LABEL), title.c_str());

        int pct = (snap.totalBytes > 0) ? static_cast<int>((snap.transferredBytes * 100ULL) / snap.totalBytes) : 0;
        SendMessageW(GetDlgItem(g_hProgressWnd, IDC_PROG_BAR), PBM_SETPOS, pct, 0);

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
            CreateWindowExW(0, L"STATIC", L"准备传输...", WS_CHILD | WS_VISIBLE | SS_PATHELLIPSIS,
                14, 12, 380, 22, hwnd, reinterpret_cast<HMENU>(IDC_PROG_LABEL), g_hInst, nullptr);
            HWND hBar = CreateWindowExW(0, PROGRESS_CLASSW, nullptr, WS_CHILD | WS_VISIBLE | PBS_SMOOTH,
                14, 42, 380, 22, hwnd, reinterpret_cast<HMENU>(IDC_PROG_BAR), g_hInst, nullptr);
            SendMessageW(hBar, PBM_SETRANGE, 0, MAKELPARAM(0, 100));
            CreateWindowExW(0, L"STATIC", L"进度：0%", WS_CHILD | WS_VISIBLE,
                14, 72, 270, 22, hwnd, reinterpret_cast<HMENU>(IDC_PROG_STAT), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"中止传送", WS_CHILD | WS_VISIBLE,
                304, 98, 90, 28, hwnd, reinterpret_cast<HMENU>(IDC_PROG_ABORT), g_hInst, nullptr);
            ApplyFontRecursive(hwnd);
            return 0;
        }
        case WM_COMMAND:
            if (LOWORD(wParam) == IDC_PROG_ABORT) {
                NetworkEngine::Instance().AbortCurrentTransfer();
                EnableWindow(GetDlgItem(hwnd, IDC_PROG_ABORT), FALSE);
                SetWindowTextW(GetDlgItem(hwnd, IDC_PROG_LABEL), L"正在中止传送...");
            }
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 3. 连接与设备管理窗口 ====================
    constexpr int IDC_DISC_LIST   = 501;
    constexpr int IDC_EDIT_IP     = 502;
    constexpr int IDC_EDIT_PORT   = 503;
    constexpr int IDC_EDIT_CODE   = 504;
    constexpr int IDC_BTN_CONNECT = 505;
    constexpr int IDC_PEER_LIST   = 506;
    constexpr int IDC_BTN_RECONN  = 507;
    constexpr int IDC_BTN_DISCONN = 508;
    constexpr int IDC_BTN_DELPEER = 509;

    std::vector<DiscoveredDevice> g_uiDiscovered;
    std::vector<PeerInfo>         g_uiMergedPeers;

    void RefreshConnectWindowLists() {
        if (!g_hConnectWnd || !IsWindow(g_hConnectWnd)) return;

        // 1. 刷新局域网扫描列表并保留用户当前选中项
        HWND hDisc = GetDlgItem(g_hConnectWnd, IDC_DISC_LIST);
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
            std::wstring item = Utf8ToWide(d.name + "  [" + d.ip + ":" + std::to_string(d.port) + "]");
            SendMessageW(hDisc, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
            if (!prevDiscId.empty() && d.deviceId == prevDiscId) {
                newDiscSel = static_cast<int>(i);
            }
        }
        if (newDiscSel >= 0) SendMessageW(hDisc, LB_SETCURSEL, newDiscSel, 0);
        SendMessageW(hDisc, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(hDisc, nullptr, TRUE);

        // 2. 刷新已配对/在线设备列表并保留用户当前选中项
        HWND hPeers = GetDlgItem(g_hConnectWnd, IDC_PEER_LIST);
        std::string prevPeerId;
        int prevPeerSel = static_cast<int>(SendMessageW(hPeers, LB_GETCURSEL, 0, 0));
        if (prevPeerSel >= 0 && prevPeerSel < static_cast<int>(g_uiMergedPeers.size())) {
            prevPeerId = g_uiMergedPeers[prevPeerSel].deviceId;
        }

        SendMessageW(hPeers, WM_SETREDRAW, FALSE, 0);
        SendMessageW(hPeers, LB_RESETCONTENT, 0, 0);
        g_uiMergedPeers = NetworkEngine::Instance().GetAllPeersMerged();
        int newPeerSel = -1;
        for (size_t i = 0; i < g_uiMergedPeers.size(); ++i) {
            const auto& p = g_uiMergedPeers[i];
            std::string status = p.connected ? "[已连接] " : "[未连接] ";
            std::wstring item = Utf8ToWide(status + p.name + "  (" + p.ip + ":" + std::to_string(p.port) + ")");
            SendMessageW(hPeers, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
            if (!prevPeerId.empty() && p.deviceId == prevPeerId) {
                newPeerSel = static_cast<int>(i);
            }
        }
        if (newPeerSel >= 0) SendMessageW(hPeers, LB_SETCURSEL, newPeerSel, 0);
        SendMessageW(hPeers, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(hPeers, nullptr, TRUE);
    }

    LRESULT CALLBACK ConnectWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            auto id = NetworkEngine::Instance().GetIdentity();
            auto ips = NetworkEngine::Instance().GetLocalIPv4s();
            std::string ipJoined;
            for (size_t i = 0; i < ips.size(); ++i) {
                if (i) ipJoined += " / ";
                ipJoined += ips[i];
            }
            if (ipJoined.empty()) ipJoined = "127.0.0.1";
            std::wstring infoLine = L"本机 IP：" + Utf8ToWide(ipJoined) +
                L"    监听端口：" + std::to_wstring(AppConfig::Instance().GetListenPort()) +
                L"    本机固定配对码：【 " + Utf8ToWide(id.pairCode) + L" 】";
            CreateWindowExW(0, L"STATIC", infoLine.c_str(), WS_CHILD | WS_VISIBLE,
                14, 12, 520, 22, hwnd, nullptr, g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"同层局域网扫描到的未连接设备（双击自动填入下方）：", WS_CHILD | WS_VISIBLE,
                14, 42, 450, 20, hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT,
                14, 66, 520, 95, hwnd, reinterpret_cast<HMENU>(IDC_DISC_LIST), g_hInst, nullptr);

            // 加宽“IP 地址：”标签至 72px，略微收窄 IP 输入框至 118px
            CreateWindowExW(0, L"STATIC", L"IP 地址：", WS_CHILD | WS_VISIBLE, 14, 174, 72, 22, hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
                88, 171, 118, 24, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_IP), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"端口：", WS_CHILD | WS_VISIBLE, 214, 174, 46, 22, hwnd, nullptr, g_hInst, nullptr);
            wchar_t portStr[16] = { 0 };
            wsprintfW(portStr, L"%u", MFilesConst::DEFAULT_PORT);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", portStr, WS_CHILD | WS_VISIBLE | ES_NUMBER,
                262, 171, 56, 24, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_PORT), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"配对码：", WS_CHILD | WS_VISIBLE, 326, 174, 60, 22, hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_VISIBLE | ES_NUMBER,
                388, 171, 74, 24, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_CODE), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"配对连接", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                468, 170, 66, 26, hwnd, reinterpret_cast<HMENU>(IDC_BTN_CONNECT), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"已配对 / 当前在线设备（一次配对永久直连，支持手动断开）：", WS_CHILD | WS_VISIBLE,
                14, 210, 450, 20, hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT,
                14, 234, 520, 115, hwnd, reinterpret_cast<HMENU>(IDC_PEER_LIST), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"连接选中设备", WS_CHILD | WS_VISIBLE,
                14, 358, 110, 28, hwnd, reinterpret_cast<HMENU>(IDC_BTN_RECONN), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"断开选中连接", WS_CHILD | WS_VISIBLE,
                134, 358, 110, 28, hwnd, reinterpret_cast<HMENU>(IDC_BTN_DISCONN), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"删除配对记录", WS_CHILD | WS_VISIBLE,
                254, 358, 110, 28, hwnd, reinterpret_cast<HMENU>(IDC_BTN_DELPEER), g_hInst, nullptr);

            ApplyFontRecursive(hwnd);
            RefreshConnectWindowLists();
            return 0;
        }
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == IDC_DISC_LIST && code == LBN_DBLCLK) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_DISC_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiDiscovered.size())) {
                    const auto& d = g_uiDiscovered[sel];
                    SetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_IP), Utf8ToWide(d.ip).c_str());
                    SetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_PORT), std::to_wstring(d.port).c_str());
                    PeerInfo saved;
                    if (AppConfig::Instance().FindSavedPeer(d.deviceId, saved) && !saved.pairCode.empty()) {
                        SetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_CODE), Utf8ToWide(saved.pairCode).c_str());
                    }
                    SetFocus(GetDlgItem(hwnd, IDC_EDIT_CODE));
                }
            } else if (id == IDC_BTN_CONNECT) {
                wchar_t ipW[64] = { 0 }, portW[16] = { 0 }, codeW[16] = { 0 };
                GetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_IP), ipW, 64);
                GetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_PORT), portW, 16);
                GetWindowTextW(GetDlgItem(hwnd, IDC_EDIT_CODE), codeW, 16);
                std::string ip = WideToUtf8(ipW);
                uint16_t port = static_cast<uint16_t>(_wtoi(portW));
                std::string pairCode = WideToUtf8(codeW);
                if (ip.empty() || port == 0 || pairCode.empty()) {
                    MessageBoxW(hwnd, L"请填写目标设备的 IP 地址、端口以及 6 位配对码。", L"MFiles", MB_ICONINFORMATION);
                    return 0;
                }
                NetworkEngine::Instance().ConnectToPeer(ip, port, pairCode);
            } else if (id == IDC_BTN_RECONN) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    const auto& p = g_uiMergedPeers[sel];
                    if (p.connected) {
                        MessageBoxW(hwnd, L"该设备当前已处于连接状态。", L"MFiles", MB_ICONINFORMATION);
                    } else {
                        NetworkEngine::Instance().ConnectToPeer(p.ip, p.port, p.pairCode);
                    }
                }
            } else if (id == IDC_BTN_DISCONN) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    NetworkEngine::Instance().DisconnectPeer(g_uiMergedPeers[sel].deviceId);
                }
            } else if (id == IDC_BTN_DELPEER) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, IDC_PEER_LIST), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_uiMergedPeers.size())) {
                    const auto& p = g_uiMergedPeers[sel];
                    NetworkEngine::Instance().DisconnectPeer(p.deviceId);
                    AppConfig::Instance().RemoveSavedPeer(p.deviceId);
                    RefreshConnectWindowLists();
                }
            }
            return 0;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            g_hConnectWnd = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 4. 极简设置窗口（仅保存目录 + 端口） ====================
    constexpr int IDC_SET_DIR    = 601;
    constexpr int IDC_SET_BROWSE = 602;
    constexpr int IDC_SET_PORT   = 603;
    constexpr int IDC_SET_SAVE   = 604;

    LRESULT CALLBACK SettingsWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            CreateWindowExW(0, L"STATIC", L"文件保存目录：", WS_CHILD | WS_VISIBLE, 14, 16, 100, 22, hwnd, nullptr, g_hInst, nullptr);
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", AppConfig::Instance().GetSaveDir().c_str(),
                WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL, 114, 13, 250, 24, hwnd, reinterpret_cast<HMENU>(IDC_SET_DIR), g_hInst, nullptr);
            CreateWindowExW(0, L"BUTTON", L"浏览...", WS_CHILD | WS_VISIBLE,
                372, 12, 68, 26, hwnd, reinterpret_cast<HMENU>(IDC_SET_BROWSE), g_hInst, nullptr);

            CreateWindowExW(0, L"STATIC", L"监听端口号：", WS_CHILD | WS_VISIBLE, 14, 52, 100, 22, hwnd, nullptr, g_hInst, nullptr);
            wchar_t portBuf[16] = { 0 };
            wsprintfW(portBuf, L"%u", AppConfig::Instance().GetListenPort());
            CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", portBuf,
                WS_CHILD | WS_VISIBLE | ES_NUMBER, 114, 49, 90, 24, hwnd, reinterpret_cast<HMENU>(IDC_SET_PORT), g_hInst, nullptr);

            CreateWindowExW(0, L"BUTTON", L"保存设置", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                350, 88, 90, 28, hwnd, reinterpret_cast<HMENU>(IDC_SET_SAVE), g_hInst, nullptr);
            ApplyFontRecursive(hwnd);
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
            } else if (id == IDC_SET_SAVE) {
                wchar_t dir[MAX_PATH] = { 0 }, portW[16] = { 0 };
                GetWindowTextW(GetDlgItem(hwnd, IDC_SET_DIR), dir, MAX_PATH);
                GetWindowTextW(GetDlgItem(hwnd, IDC_SET_PORT), portW, 16);
                int port = _wtoi(portW);
                if (wcslen(dir) == 0 || port <= 0 || port > 65535) {
                    MessageBoxW(hwnd, L"请输入有效的保存目录和端口号（1~65535）。", L"MFiles", MB_ICONWARNING);
                    return 0;
                }
                CreateDirectoryW(dir, nullptr);
                AppConfig::Instance().SetSaveDir(dir);
                AppConfig::Instance().SetListenPort(static_cast<uint16_t>(port));
                AppConfig::Instance().Save();
                if (!NetworkEngine::Instance().RestartListener(static_cast<uint16_t>(port))) {
                    MessageBoxW(hwnd, L"新端口绑定失败，可能已被占用。", L"MFiles", MB_ICONWARNING);
                }
                DestroyWindow(hwnd);
            }
            return 0;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    // ==================== 5. 托盘菜单与主消息循环 ====================
    std::vector<PeerInfo> g_menuConnectedPeers;

    void ShowTrayContextMenu(HWND hwnd) {
        HMENU hMenu = CreatePopupMenu();
        g_menuConnectedPeers = NetworkEngine::Instance().GetConnectedPeers();

        std::wstring header = L"本机配对码：" + Utf8ToWide(NetworkEngine::Instance().GetIdentity().pairCode) +
            L"（已连接 " + std::to_wstring(g_menuConnectedPeers.size()) + L" 台）";
        AppendMenuW(hMenu, MF_STRING | MF_DISABLED, 0, header.c_str());
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_CONNECT, L"连接与设备管理...");

        if (!g_menuConnectedPeers.empty()) {
            HMENU hDisconnSub = CreatePopupMenu();
            for (size_t i = 0; i < g_menuConnectedPeers.size(); ++i) {
                std::wstring label = L"断开 " + Utf8ToWide(g_menuConnectedPeers[i].name + " (" + g_menuConnectedPeers[i].ip + ")");
                AppendMenuW(hDisconnSub, MF_STRING, IDM_DISCONNECT_BASE + i, label.c_str());
            }
            AppendMenuW(hMenu, MF_POPUP, reinterpret_cast<UINT_PTR>(hDisconnSub), L"手动断开连接");
        }

        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_SEND_FILES, L"传送文件...");
        AppendMenuW(hMenu, MF_STRING, IDM_SEND_CLIP, L"传送剪贴板");
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_OPEN_RECV_DIR, L"打开接收目录");
        AppendMenuW(hMenu, MF_STRING, IDM_SETTINGS, L"设置（目录与端口）...");
        AppendMenuW(hMenu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(hMenu, MF_STRING, IDM_EXIT, L"退出应用");

        POINT pt{};
        GetCursorPos(&pt);
        SetForegroundWindow(hwnd);
        TrackPopupMenu(hMenu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, nullptr);
        DestroyMenu(hMenu);
    }

    void OpenMultiFileDialogAndSend(HWND hwnd) {
        std::vector<wchar_t> fileBuf(65536, L'\0');
        OPENFILENAMEW ofn{};
        ofn.lStructSize = sizeof(ofn);
        ofn.hwndOwner = hwnd;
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
        case WM_CREATE:
            // 记录启动时的初始剪贴板内容，避免后续任何非内容变更事件触发误发送
            g_lastKnownClipText = GetClipboardUtf8Text(hwnd);
            AddClipboardFormatListener(hwnd);
            return 0;

        case WM_CLIPBOARDUPDATE: {
            std::string clip = GetClipboardUtf8Text(hwnd);
            if (clip.empty() || clip == g_lastKnownClipText) {
                return 0;
            }
            g_lastKnownClipText = clip;
            DispatchClipboardWithTargetCheck(clip);
            return 0;
        }

        case WM_TRAYICON:
            if (lParam == WM_RBUTTONUP || lParam == WM_LBUTTONUP) {
                ShowTrayContextMenu(hwnd);
            }
            return 0;

        case WM_COMMAND: {
            UINT id = LOWORD(wParam);
            if (id == IDM_CONNECT) {
                if (!g_hConnectWnd || !IsWindow(g_hConnectWnd)) {
                    RECT rc{};
                    SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc, 0);
                    int w = 564, h = 438;
                    g_hConnectWnd = CreateWindowExW(0, L"MFilesConnectClass", L"MFiles - 连接与设备管理",
                        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
                        (rc.left + rc.right - w) / 2, (rc.top + rc.bottom - h) / 2, w, h,
                        hwnd, nullptr, g_hInst, nullptr);
                } else {
                    SetForegroundWindow(g_hConnectWnd);
                }
            } else if (id == IDM_SEND_FILES) {
                OpenMultiFileDialogAndSend(hwnd);
            } else if (id == IDM_SEND_CLIP) {
                std::string clip = GetClipboardUtf8Text(hwnd);
                if (clip.empty()) {
                    MessageBoxW(hwnd, L"当前剪贴板中没有文本内容。", L"MFiles", MB_ICONINFORMATION);
                } else {
                    g_lastKnownClipText = clip;
                    DispatchClipboardWithTargetCheck(clip);
                }
            } else if (id == IDM_OPEN_RECV_DIR) {
                ShellExecuteW(nullptr, L"open", AppConfig::Instance().GetSaveDir().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
            } else if (id == IDM_SETTINGS) {
                RECT rc{};
                SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc, 0);
                int w = 468, h = 165;
                CreateWindowExW(0, L"MFilesSettingsClass", L"MFiles 设置",
                    WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
                    (rc.left + rc.right - w) / 2, (rc.top + rc.bottom - h) / 2, w, h,
                    hwnd, nullptr, g_hInst, nullptr);
            } else if (id == IDM_EXIT) {
                auto peers = NetworkEngine::Instance().GetConnectedPeers();
                if (!peers.empty()) {
                    std::wstring warn = L"当前仍有 " + std::to_wstring(peers.size()) + L" 台设备处于连接状态，确定要退出 MFiles 吗？";
                    if (MessageBoxW(hwnd, warn.c_str(), L"MFiles 退出确认", MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) != IDYES) {
                        return 0;
                    }
                }
                DestroyWindow(hwnd);
            } else if (id >= IDM_DISCONNECT_BASE && id < IDM_DISCONNECT_BASE + g_menuConnectedPeers.size()) {
                NetworkEngine::Instance().DisconnectPeer(g_menuConnectedPeers[id - IDM_DISCONNECT_BASE].deviceId);
            }
            return 0;
        }

        case WM_UPDATE_PEERS:
            UpdateTrayAppearance();
            RefreshConnectWindowLists();
            return 0;

        case WM_UPDATE_DISCOVERY:
            RefreshConnectWindowLists();
            return 0;

        case WM_UPDATE_PROGRESS:
            RefreshProgressUI();
            return 0;

        case WM_RECV_CLIPBOARD: {
            auto* pText = reinterpret_cast<std::string*>(lParam);
            if (pText) {
                // 先更新 g_lastKnownClipText，再写入剪贴板，彻底防止触发回环发送
                g_lastKnownClipText = *pText;
                SetClipboardUtf8Text(hwnd, *pText);
                delete pText;
            }
            return 0;
        }

        case WM_SHOW_ALERT: {
            auto* pMsg = reinterpret_cast<std::wstring*>(lParam);
            if (pMsg) {
                MessageBoxW(g_hConnectWnd ? g_hConnectWnd : hwnd, pMsg->c_str(), L"MFiles 提示", MB_ICONWARNING);
                delete pMsg;
            }
            return 0;
        }

        case WM_DESTROY:
            RemoveClipboardFormatListener(hwnd);
            Shell_NotifyIconW(NIM_DELETE, &g_nid);
            NetworkEngine::Instance().Stop();
            PostQuitMessage(0);
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR, int) {
    HANDLE hMutex = CreateMutexW(nullptr, TRUE, L"Local\\MFiles_CrossLayer_SingleInstance");
    if (GetLastError() == ERROR_ALREADY_EXISTS) return 0;

    g_hInst = hInstance;
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    INITCOMMONCONTROLSEX icc{ sizeof(icc), ICC_PROGRESS_CLASS };
    InitCommonControlsEx(&icc);

    CryptoEngine::Instance().Init(MFilesConst::PSK_SECRET);
    AppConfig::Instance().Load();

    g_hColorIcon = LoadIconW(hInstance, MAKEINTRESOURCEW(IDI_MFILES));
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
    regClass(L"MFilesSettingsClass", SettingsWndProc);
    regClass(L"MFilesTargetSelectClass", TargetSelectProc);
    regClass(L"MFilesProgressClass", ProgressWndProc);

    g_hMainWnd = CreateWindowExW(0, L"MFilesMainClass", L"MFiles", WS_OVERLAPPEDWINDOW,
        0, 0, 0, 0, nullptr, nullptr, hInstance, nullptr);

    g_nid.cbSize = sizeof(g_nid);
    g_nid.hWnd = g_hMainWnd;
    g_nid.uID = 1;
    g_nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    g_nid.uCallbackMessage = WM_TRAYICON;
    g_nid.hIcon = g_hGrayIcon ? g_hGrayIcon : g_hColorIcon;
    wcscpy_s(g_nid.szTip, L"MFiles");
    Shell_NotifyIconW(NIM_ADD, &g_nid);

    auto& net = NetworkEngine::Instance();
    net.onPeersChanged      = []() { PostMessageW(g_hMainWnd, WM_UPDATE_PEERS, 0, 0); };
    net.onDiscoveryChanged  = []() { PostMessageW(g_hMainWnd, WM_UPDATE_DISCOVERY, 0, 0); };
    net.onProgressChanged   = []() { PostMessageW(g_hMainWnd, WM_UPDATE_PROGRESS, 0, 0); };
    net.onClipboardReceived = [](const std::string& t) {
        PostMessageW(g_hMainWnd, WM_RECV_CLIPBOARD, 0, reinterpret_cast<LPARAM>(new std::string(t)));
    };
    net.onAlert = [](const std::wstring& m) {
        PostMessageW(g_hMainWnd, WM_SHOW_ALERT, 0, reinterpret_cast<LPARAM>(new std::wstring(m)));
    };

    if (!net.Start(AppConfig::Instance().GetListenPort())) {
        MessageBoxW(nullptr, L"监听端口绑定失败，请在设置中更换端口。", L"MFiles", MB_ICONERROR);
    } else {
        UpdateTrayAppearance();
        ShowTrayBalloon(L"MFiles 已启动", L"本机固定配对码：" + Utf8ToWide(net.GetIdentity().pairCode));
    }

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0)) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_hGrayIcon) DestroyIcon(g_hGrayIcon);
    if (hMutex) CloseHandle(hMutex);
    CoUninitialize();
    return 0;
}
