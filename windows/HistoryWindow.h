// HistoryWindow.h
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <commctrl.h>
#include <dwmapi.h>
#include <uxtheme.h>
#include <shellapi.h>
#include <string>
#include <vector>
#include <algorithm>
#include "HistoryDatabase.h"

#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "uxtheme.lib")
#pragma comment(lib, "shell32.lib")

#ifndef WM_DPICHANGED
#define WM_DPICHANGED 0x02E0
#endif

class HistoryWindow {
public:
    static HistoryWindow& Instance() {
        static HistoryWindow inst;
        return inst;
    }

    void ShowOrActivate(HINSTANCE hInst, HWND hOwner = nullptr) {
        if (hwnd_ && IsWindow(hwnd_)) {
            if (IsIconic(hwnd_)) ShowWindow(hwnd_, SW_RESTORE);
            ShowWindow(hwnd_, SW_SHOW);
            SetForegroundWindow(hwnd_);
            ReloadRecords();
            return;
        }

        hInst_ = hInst;
        ResolveMainIcons(hOwner);

        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.style = CS_HREDRAW | CS_VREDRAW;
            wc.lpfnWndProc = &HistoryWindow::StaticWndProc;
            wc.hInstance = hInst_;
            wc.hIcon = hIconBig_ ? hIconBig_ : LoadIconW(nullptr, IDI_APPLICATION);
            wc.hIconSm = hIconSmall_ ? hIconSmall_ : wc.hIcon;
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
            wc.lpszClassName = L"MFilesHistoryWindowClass";
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        UINT initDpi = QueryDpiForWindow(hOwner);
        dpi_ = initDpi;

        DWORD style = WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN;
        RECT wrc = CalcWindowRectForClientDpi(kDefaultClientW, kDefaultClientH, style, 0, initDpi);
        int winW = wrc.right - wrc.left;
        int winH = wrc.bottom - wrc.top;

        POINT ptCursor{};
        GetCursorPos(&ptCursor);
        HMONITOR hMon = (hOwner && IsWindow(hOwner))
            ? MonitorFromWindow(hOwner, MONITOR_DEFAULTTONEAREST)
            : MonitorFromPoint(ptCursor, MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi{ sizeof(mi) };
        RECT wa{};
        if (GetMonitorInfoW(hMon, &mi)) {
            wa = mi.rcWork;
        } else {
            SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        }

        int workW = wa.right - wa.left;
        int workH = wa.bottom - wa.top;
        if (winW > workW - 24) winW = (std::max)(ScaleDpi(480, initDpi), workW - 24);
        if (winH > workH - 24) winH = (std::max)(ScaleDpi(340, initDpi), workH - 24);
        int posX = wa.left + (workW - winW) / 2;
        int posY = wa.top + (workH - winH) / 2;

        // UTF-8 "传输历史": \u4F20\u8F93\u5386\u53F2
        hwnd_ = CreateWindowExW(
            0,
            L"MFilesHistoryWindowClass",
            L"\u4F20\u8F93\u5386\u53F2",
            style,
            posX, posY, winW, winH,
            hOwner, nullptr, hInst_, this
        );
        if (hwnd_) {
            if (hIconBig_) SendMessageW(hwnd_, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(hIconBig_));
            if (hIconSmall_) SendMessageW(hwnd_, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(hIconSmall_));
            ShowWindow(hwnd_, SW_SHOW);
            UpdateWindow(hwnd_);
            SetForegroundWindow(hwnd_);
        }
    }

private:
    HistoryWindow() = default;

    static constexpr int kDefaultClientW = 760;
    static constexpr int kDefaultClientH = 500;
    static constexpr int kMinClientW     = 540;
    static constexpr int kMinClientH     = 360;

    static constexpr int kIdComboCategory = 3101;
    static constexpr int kIdEditSearch    = 3102;
    static constexpr int kIdBtnClearQuery = 3103;
    static constexpr int kIdBtnClearHist  = 3104;
    static constexpr int kIdListHistory   = 3105;
    static constexpr int kIdToastLabel    = 3106;

    static constexpr UINT_PTR kTimerSearch         = 1;
    static constexpr UINT_PTR kTimerToast          = 2;
    static constexpr UINT_PTR kTimerLeftLongPress  = 3;
    static constexpr UINT_PTR kTimerRightLongPress = 4;
    static constexpr UINT WM_APP_HISTORY_UPDATED   = WM_APP + 71;

    HINSTANCE hInst_ = nullptr;
    HWND hwnd_ = nullptr;
    HWND hCombo_ = nullptr;
    HWND hEditSearch_ = nullptr;
    HWND hBtnClearQuery_ = nullptr;
    HWND hBtnClearHist_ = nullptr;
    HWND hList_ = nullptr;
    HWND hToast_ = nullptr;
    HFONT hFont_ = nullptr;
    HBRUSH hBgBrush_ = nullptr;
    HBRUSH hToastBrush_ = nullptr;
    HICON hIconBig_ = nullptr;
    HICON hIconSmall_ = nullptr;
    bool ownsExtractedIcons_ = false;
    UINT dpi_ = 96;

    bool isDark_ = false;
    int32_t currentCategory_ = HistoryDatabase::CATEGORY_FILE;
    std::vector<TransferHistoryRecord> categoryRecords_;
    std::vector<TransferHistoryRecord> filteredRecords_;

    // 左键/右键按住 450ms 状态
    int leftPressedRow_ = -1;
    POINT leftPressPt_{};
    bool leftLongPressTriggered_ = false;

    int rightPressedRow_ = -1;
    POINT rightPressPt_{};
    bool rightLongPressTriggered_ = false;

    static int ScaleDpi(int val, UINT dpi) {
        return MulDiv(val, static_cast<int>(dpi), 96);
    }

    static UINT QueryDpiForWindow(HWND hwnd) {
        using FnGetDpiForWindow = UINT(WINAPI*)(HWND);
        static auto pGetDpiForWindow = reinterpret_cast<FnGetDpiForWindow>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow")
        );
        if (pGetDpiForWindow && hwnd && IsWindow(hwnd)) {
            UINT d = pGetDpiForWindow(hwnd);
            if (d > 0) return d;
        }
        HDC hdc = GetDC(nullptr);
        UINT sysDpi = 96;
        if (hdc) {
            int px = GetDeviceCaps(hdc, LOGPIXELSX);
            if (px > 0) sysDpi = static_cast<UINT>(px);
            ReleaseDC(nullptr, hdc);
        }
        return sysDpi;
    }

    static RECT CalcWindowRectForClientDpi(int clientW96, int clientH96, DWORD style, DWORD exStyle, UINT dpi) {
        RECT rc{ 0, 0, ScaleDpi(clientW96, dpi), ScaleDpi(clientH96, dpi) };
        using FnAdjustWindowRectExForDpi = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
        static auto pAdjustForDpi = reinterpret_cast<FnAdjustWindowRectExForDpi>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi")
        );
        if (pAdjustForDpi) {
            pAdjustForDpi(&rc, style, FALSE, exStyle, dpi);
        } else {
            AdjustWindowRectEx(&rc, style, FALSE, exStyle);
        }
        return rc;
    }

    void RebuildAndApplyFont() {
        HFONT hNewFont = CreateFontW(
            -ScaleDpi(14, dpi_), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
            CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI"
        );
        if (!hNewFont) return;

        HWND ctrls[] = { hCombo_, hEditSearch_, hBtnClearQuery_, hBtnClearHist_, hList_, hToast_ };
        for (HWND c : ctrls) {
            if (c) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(hNewFont), TRUE);
        }
        if (hList_) {
            HWND hHeader = ListView_GetHeader(hList_);
            if (hHeader) {
                SendMessageW(hHeader, WM_SETFONT, reinterpret_cast<WPARAM>(hNewFont), TRUE);
            }
        }
        if (hFont_) DeleteObject(hFont_);
        hFont_ = hNewFont;
    }

    void ResolveMainIcons(HWND hOwner) {
        if (hIconBig_ || hIconSmall_) return;

        HWND hMain = hOwner;
        if (!hMain || !IsWindow(hMain)) {
            hMain = FindWindowW(L"MFilesMainClass", nullptr);
        }
        if (hMain && IsWindow(hMain)) {
            hIconBig_ = reinterpret_cast<HICON>(SendMessageW(hMain, WM_GETICON, ICON_BIG, 0));
            if (!hIconBig_) {
                hIconBig_ = reinterpret_cast<HICON>(GetClassLongPtrW(hMain, GCLP_HICON));
            }
            hIconSmall_ = reinterpret_cast<HICON>(SendMessageW(hMain, WM_GETICON, ICON_SMALL, 0));
            if (!hIconSmall_) {
                hIconSmall_ = reinterpret_cast<HICON>(GetClassLongPtrW(hMain, GCLP_HICONSM));
            }
        }

        if (!hIconBig_ || !hIconSmall_) {
            wchar_t exePath[MAX_PATH]{};
            if (GetModuleFileNameW(nullptr, exePath, MAX_PATH) > 0) {
                HICON hBig = nullptr;
                HICON hSmall = nullptr;
                if (ExtractIconExW(exePath, 0, &hBig, &hSmall, 1) > 0) {
                    if (!hIconBig_) hIconBig_ = hBig;
                    else if (hBig) DestroyIcon(hBig);

                    if (!hIconSmall_) hIconSmall_ = hSmall;
                    else if (hSmall) DestroyIcon(hSmall);

                    ownsExtractedIcons_ = true;
                }
            }
        }
    }

    static bool IsSystemDarkMode() {
        DWORD val = 1;
        DWORD sz = sizeof(val);
        if (RegGetValueW(HKEY_CURRENT_USER,
                         L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                         L"AppsUseLightTheme",
                         RRF_RT_REG_DWORD, nullptr, &val, &sz) == ERROR_SUCCESS) {
            return (val == 0);
        }
        return false;
    }

    static std::wstring GetIniPath() {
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

    static int32_t LoadSavedCategory() {
        std::wstring ini = GetIniPath();
        UINT val = GetPrivateProfileIntW(L"History", L"LastCategory", HistoryDatabase::CATEGORY_FILE, ini.c_str());
        return (val == static_cast<UINT>(HistoryDatabase::CATEGORY_CLIPBOARD))
            ? HistoryDatabase::CATEGORY_CLIPBOARD
            : HistoryDatabase::CATEGORY_FILE;
    }

    static void SaveCategory(int32_t cat) {
        std::wstring ini = GetIniPath();
        wchar_t buf[16]{};
        wsprintfW(buf, L"%d", cat);
        WritePrivateProfileStringW(L"History", L"LastCategory", buf, ini.c_str());
    }

    static std::wstring Utf8ToWide(const std::string& s) {
        if (s.empty()) return {};
        int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
        if (len <= 0) return {};
        std::wstring w(static_cast<size_t>(len), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &w[0], len);
        return w;
    }

    static std::wstring ToLowerWide(const std::wstring& s) {
        std::wstring out = s;
        if (!out.empty()) {
            CharLowerBuffW(&out[0], static_cast<DWORD>(out.size()));
        }
        return out;
    }

    static std::wstring SingleLinePreview(const std::string& utf8) {
        std::wstring w = Utf8ToWide(utf8);
        for (size_t i = 0; i < w.size(); ++i) {
            if (w[i] == L'\r' || w[i] == L'\n') {
                w[i] = L' ';
            }
        }
        return w;
    }

    void CopyUtf8ToClipboard(const std::string& utf8) {
        std::wstring w = Utf8ToWide(utf8);
        if (!OpenClipboard(hwnd_)) return;
        EmptyClipboard();
        size_t bytes = (w.size() + 1) * sizeof(wchar_t);
        HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (hMem) {
            void* ptr = GlobalLock(hMem);
            if (ptr) {
                memcpy(ptr, w.c_str(), bytes);
                GlobalUnlock(hMem);
                SetClipboardData(CF_UNICODETEXT, hMem);
            } else {
                GlobalFree(hMem);
            }
        }
        CloseClipboard();
        ShowToast(L"\u5DF2\u590D\u5236\u5230\u526A\u8D34\u677F");
    }

    void ShowToast(const wchar_t* text) {
        if (!hToast_) return;
        KillTimer(hwnd_, kTimerToast);
        SetWindowTextW(hToast_, text);
        LayoutControls();
        SetWindowPos(hToast_, HWND_TOP, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        RedrawWindow(hToast_, nullptr, nullptr, RDW_INVALIDATE | RDW_UPDATENOW);
        SetTimer(hwnd_, kTimerToast, 1600, nullptr);
    }

    void ApplyTheme() {
        isDark_ = IsSystemDarkMode();
        if (hBgBrush_) DeleteObject(hBgBrush_);
        hBgBrush_ = CreateSolidBrush(isDark_ ? RGB(24, 24, 27) : RGB(246, 246, 248));

        BOOL darkAttr = isDark_ ? TRUE : FALSE;
        DwmSetWindowAttribute(hwnd_, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &darkAttr, sizeof(darkAttr));

        if (hList_) {
            SetWindowTheme(hList_, isDark_ ? L"DarkMode_Explorer" : L"Explorer", nullptr);
            ListView_SetBkColor(hList_, isDark_ ? RGB(0, 0, 0) : RGB(255, 255, 255));
            ListView_SetTextBkColor(hList_, isDark_ ? RGB(0, 0, 0) : RGB(255, 255, 255));
            ListView_SetTextColor(hList_, isDark_ ? RGB(242, 242, 247) : RGB(24, 24, 27));
            InvalidateRect(hList_, nullptr, TRUE);
        }
        if (hCombo_) {
            SetWindowTheme(hCombo_, isDark_ ? L"DarkMode_CFD" : L"Explorer", nullptr);
        }
        if (hBtnClearHist_) {
            SetWindowTheme(hBtnClearHist_, isDark_ ? L"DarkMode_Explorer" : L"Explorer", nullptr);
        }
        if (hBtnClearQuery_) {
            SetWindowTheme(hBtnClearQuery_, isDark_ ? L"DarkMode_Explorer" : L"Explorer", nullptr);
        }
        InvalidateRect(hwnd_, nullptr, TRUE);
    }

    void ReloadRecords() {
        categoryRecords_ = HistoryDatabase::Instance().GetRecordsByCategory(currentCategory_);
        ApplyFilter();
    }

    void ApplyFilter() {
        wchar_t qBuf[256]{};
        if (hEditSearch_) {
            GetWindowTextW(hEditSearch_, qBuf, 255);
        }
        std::wstring kw = ToLowerWide(qBuf);
        size_t s = kw.find_first_not_of(L" \t\r\n");
        size_t e = kw.find_last_not_of(L" \t\r\n");
        if (s == std::wstring::npos) {
            kw.clear();
        } else {
            kw = kw.substr(s, e - s + 1);
        }

        if (hBtnClearQuery_) {
            ShowWindow(hBtnClearQuery_, kw.empty() ? SW_HIDE : SW_SHOW);
        }

        filteredRecords_.clear();
        if (kw.empty()) {
            filteredRecords_ = categoryRecords_;
        } else {
            for (const auto& r : categoryRecords_) {
                std::wstring dirW = (r.direction == HistoryDatabase::DIRECTION_RECEIVE) ? L"\u63A5\u6536" : L"\u53D1\u9001";
                std::wstring timeW = ToLowerWide(Utf8ToWide(r.created_at));
                std::wstring contentW = ToLowerWide(Utf8ToWide(r.content));
                std::wstring peerW = ToLowerWide(Utf8ToWide(r.peer_name));
                std::wstring ipW = ToLowerWide(Utf8ToWide(r.peer_ip));
                std::wstring pathW = ToLowerWide(Utf8ToWide(r.file_path));
                if (timeW.find(kw) != std::wstring::npos ||
                    contentW.find(kw) != std::wstring::npos ||
                    peerW.find(kw) != std::wstring::npos ||
                    ipW.find(kw) != std::wstring::npos ||
                    pathW.find(kw) != std::wstring::npos ||
                    dirW.find(kw) != std::wstring::npos) {
                    filteredRecords_.push_back(r);
                }
            }
        }

        if (!hList_) return;
        SendMessageW(hList_, WM_SETREDRAW, FALSE, 0);
        ListView_DeleteAllItems(hList_);

        for (int i = 0; i < static_cast<int>(filteredRecords_.size()); ++i) {
            const auto& r = filteredRecords_[static_cast<size_t>(i)];
            std::wstring wTime = Utf8ToWide(r.created_at);
            std::wstring wDir = (r.direction == HistoryDatabase::DIRECTION_RECEIVE) ? L"\u63A5\u6536" : L"\u53D1\u9001";
            std::wstring wPeer = Utf8ToWide(
                (!r.peer_name.empty() && r.peer_name != r.peer_ip)
                    ? (r.peer_name + " (" + r.peer_ip + ")")
                    : r.peer_ip
            );
            std::wstring wContent = SingleLinePreview(r.content);

            LVITEMW item{};
            item.mask = LVIF_TEXT;
            item.iItem = i;
            item.iSubItem = 0;
            item.pszText = const_cast<LPWSTR>(wTime.c_str());
            ListView_InsertItem(hList_, &item);

            ListView_SetItemText(hList_, i, 1, const_cast<LPWSTR>(wDir.c_str()));
            ListView_SetItemText(hList_, i, 2, const_cast<LPWSTR>(wPeer.c_str()));
            ListView_SetItemText(hList_, i, 3, const_cast<LPWSTR>(wContent.c_str()));
        }

        SendMessageW(hList_, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(hList_, nullptr, TRUE);
    }

    void LayoutControls() {
        if (!hwnd_) return;
        RECT rc{};
        GetClientRect(hwnd_, &rc);
        int w = rc.right - rc.left;
        int h = rc.bottom - rc.top;

        int pad = ScaleDpi(12, dpi_);
        int topH = ScaleDpi(28, dpi_);
        int gap = ScaleDpi(10, dpi_);

        int comboW = ScaleDpi(126, dpi_);
        int comboDropH = ScaleDpi(220, dpi_);
        int clearHistW = ScaleDpi(92, dpi_);
        int clearSearchW = ScaleDpi(28, dpi_);
        int searchX = pad + comboW + gap;
        int searchW = (std::max)(ScaleDpi(120, dpi_), w - searchX - clearSearchW - gap - clearHistW - pad);

        if (hCombo_) MoveWindow(hCombo_, pad, pad, comboW, comboDropH, TRUE);
        if (hEditSearch_) MoveWindow(hEditSearch_, searchX, pad, searchW, topH, TRUE);
        if (hBtnClearQuery_) MoveWindow(hBtnClearQuery_, searchX + searchW + ScaleDpi(2, dpi_), pad, clearSearchW, topH, TRUE);
        if (hBtnClearHist_) MoveWindow(hBtnClearHist_, w - pad - clearHistW, pad, clearHistW, topH, TRUE);

        int listY = pad + topH + gap;
        int listH = (std::max)(ScaleDpi(80, dpi_), h - listY - pad);
        if (hList_) {
            int listW = w - pad * 2;
            MoveWindow(hList_, pad, listY, listW, listH, TRUE);
            int c0 = ScaleDpi(152, dpi_);
            int c1 = ScaleDpi(56, dpi_);
            int c2 = ScaleDpi(180, dpi_);
            int c3 = (std::max)(ScaleDpi(180, dpi_), listW - c0 - c1 - c2 - ScaleDpi(24, dpi_));
            ListView_SetColumnWidth(hList_, 0, c0);
            ListView_SetColumnWidth(hList_, 1, c1);
            ListView_SetColumnWidth(hList_, 2, c2);
            ListView_SetColumnWidth(hList_, 3, c3);
        }

        if (hToast_) {
            int toastW = ScaleDpi(164, dpi_);
            int toastH = ScaleDpi(34, dpi_);
            int toastBottom = ScaleDpi(18, dpi_);
            MoveWindow(hToast_, (w - toastW) / 2, h - pad - toastH - toastBottom, toastW, toastH, TRUE);
            SetWindowPos(hToast_, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        }
    }

    static LRESULT CALLBACK ListSubclassProc(HWND hWnd, UINT msg, WPARAM wParam, LPARAM lParam, UINT_PTR uIdSubclass, DWORD_PTR dwRefData) {
        auto* self = reinterpret_cast<HistoryWindow*>(dwRefData);
        if (!self) return DefSubclassProc(hWnd, msg, wParam, lParam);

        switch (msg) {
        case WM_LBUTTONDOWN: {
            LVHITTESTINFO ht{};
            ht.pt.x = static_cast<short>(LOWORD(lParam));
            ht.pt.y = static_cast<short>(HIWORD(lParam));
            int row = ListView_HitTest(hWnd, &ht);
            self->leftLongPressTriggered_ = false;
            if (row >= 0 && row < static_cast<int>(self->filteredRecords_.size())) {
                self->leftPressedRow_ = row;
                self->leftPressPt_ = ht.pt;
                SetTimer(self->hwnd_, kTimerLeftLongPress, 450, nullptr);
            } else {
                self->leftPressedRow_ = -1;
                KillTimer(self->hwnd_, kTimerLeftLongPress);
            }
            break;
        }
        case WM_RBUTTONDOWN: {
            LVHITTESTINFO ht{};
            ht.pt.x = static_cast<short>(LOWORD(lParam));
            ht.pt.y = static_cast<short>(HIWORD(lParam));
            int row = ListView_HitTest(hWnd, &ht);
            self->rightLongPressTriggered_ = false;
            KillTimer(self->hwnd_, kTimerRightLongPress);

            if (row >= 0 && row < static_cast<int>(self->filteredRecords_.size())) {
                SetFocus(hWnd);
                int prevSel = ListView_GetNextItem(hWnd, -1, LVNI_SELECTED);
                if (prevSel >= 0 && prevSel != row) {
                    ListView_SetItemState(hWnd, prevSel, 0, LVIS_SELECTED | LVIS_FOCUSED);
                }
                ListView_SetItemState(hWnd, row, LVIS_SELECTED | LVIS_FOCUSED, LVIS_SELECTED | LVIS_FOCUSED);

                self->rightPressedRow_ = row;
                self->rightPressPt_ = ht.pt;
                SetTimer(self->hwnd_, kTimerRightLongPress, 450, nullptr);
            } else {
                self->rightPressedRow_ = -1;
            }
            // 阻止 ListView 进入内部右键拖拽追踪循环，确保 450ms 定时器准时触发
            return 0;
        }
        case WM_MOUSEMOVE: {
            int x = static_cast<short>(LOWORD(lParam));
            int y = static_cast<short>(HIWORD(lParam));
            int moveSlop = ScaleDpi(6, self->dpi_);
            if (self->leftPressedRow_ >= 0) {
                if (abs(x - self->leftPressPt_.x) > moveSlop || abs(y - self->leftPressPt_.y) > moveSlop) {
                    self->leftPressedRow_ = -1;
                    KillTimer(self->hwnd_, kTimerLeftLongPress);
                }
            }
            if (self->rightPressedRow_ >= 0) {
                if (abs(x - self->rightPressPt_.x) > moveSlop || abs(y - self->rightPressPt_.y) > moveSlop) {
                    self->rightPressedRow_ = -1;
                    KillTimer(self->hwnd_, kTimerRightLongPress);
                }
            }
            break;
        }
        case WM_LBUTTONUP: {
            KillTimer(self->hwnd_, kTimerLeftLongPress);
            self->leftPressedRow_ = -1;
            if (self->leftLongPressTriggered_) {
                self->leftLongPressTriggered_ = false;
                return 0;
            }
            break;
        }
        case WM_RBUTTONUP:
        case WM_CONTEXTMENU: {
            KillTimer(self->hwnd_, kTimerRightLongPress);
            self->rightPressedRow_ = -1;
            self->rightLongPressTriggered_ = false;
            return 0;
        }
        case WM_CAPTURECHANGED: {
            KillTimer(self->hwnd_, kTimerLeftLongPress);
            KillTimer(self->hwnd_, kTimerRightLongPress);
            self->leftPressedRow_ = -1;
            self->rightPressedRow_ = -1;
            break;
        }
        case WM_NCDESTROY:
            RemoveWindowSubclass(hWnd, &HistoryWindow::ListSubclassProc, uIdSubclass);
            break;
        }
        return DefSubclassProc(hWnd, msg, wParam, lParam);
    }

    static LRESULT CALLBACK StaticWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        HistoryWindow* self = nullptr;
        if (msg == WM_NCCREATE) {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lParam);
            self = reinterpret_cast<HistoryWindow*>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->hwnd_ = hwnd;
        } else {
            self = reinterpret_cast<HistoryWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }
        if (self) return self->HandleMessage(msg, wParam, lParam);
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    LRESULT HandleMessage(UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            INITCOMMONCONTROLSEX icex{ sizeof(icex), ICC_LISTVIEW_CLASSES | ICC_STANDARD_CLASSES };
            InitCommonControlsEx(&icex);

            dpi_ = QueryDpiForWindow(hwnd_);
            currentCategory_ = LoadSavedCategory();
            hToastBrush_ = CreateSolidBrush(RGB(32, 32, 36));

            hCombo_ = CreateWindowExW(
                0, WC_COMBOBOXW, L"",
                WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST | WS_TABSTOP,
                0, 0, ScaleDpi(126, dpi_), ScaleDpi(220, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdComboCategory)), hInst_, nullptr
            );
            // "文件历史", "剪贴板历史"
            SendMessageW(hCombo_, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\u6587\u4EF6\u5386\u53F2"));
            SendMessageW(hCombo_, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\u526A\u8D34\u677F\u5386\u53F2"));
            SendMessageW(hCombo_, CB_SETCURSEL, (currentCategory_ == HistoryDatabase::CATEGORY_CLIPBOARD) ? 1 : 0, 0);

            hEditSearch_ = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL | WS_TABSTOP,
                0, 0, ScaleDpi(200, dpi_), ScaleDpi(28, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdEditSearch)), hInst_, nullptr
            );
            SendMessageW(hEditSearch_, EM_SETCUEBANNER, TRUE,
                         reinterpret_cast<LPARAM>(L"\u8F93\u5165\u5173\u952E\u5B57\u6A21\u7CCA\u641C\u7D22..."));

            hBtnClearQuery_ = CreateWindowExW(
                0, L"BUTTON", L"\u00D7",
                WS_CHILD | BS_PUSHBUTTON,
                0, 0, ScaleDpi(28, dpi_), ScaleDpi(28, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdBtnClearQuery)), hInst_, nullptr
            );

            // "清空历史"
            hBtnClearHist_ = CreateWindowExW(
                0, L"BUTTON", L"\u6E05\u7A7A\u5386\u53F2",
                WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON | WS_TABSTOP,
                0, 0, ScaleDpi(92, dpi_), ScaleDpi(28, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdBtnClearHist)), hInst_, nullptr
            );

            hList_ = CreateWindowExW(
                WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
                WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS | WS_TABSTOP,
                0, 0, ScaleDpi(600, dpi_), ScaleDpi(400, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdListHistory)), hInst_, nullptr
            );
            ListView_SetExtendedListViewStyle(hList_, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER);
            SetWindowSubclass(hList_, &HistoryWindow::ListSubclassProc, 1, reinterpret_cast<DWORD_PTR>(this));

            LVCOLUMNW col{};
            col.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_FMT;
            col.fmt = LVCFMT_LEFT;

            col.pszText = const_cast<LPWSTR>(L"\u65E5\u671F\u65F6\u95F4"); // 日期时间
            col.cx = ScaleDpi(152, dpi_);
            ListView_InsertColumn(hList_, 0, &col);

            col.pszText = const_cast<LPWSTR>(L"\u65B9\u5411"); // 方向
            col.cx = ScaleDpi(56, dpi_);
            ListView_InsertColumn(hList_, 1, &col);

            col.pszText = const_cast<LPWSTR>(L"\u5BF9\u7AEF\u8BBE\u5907"); // 对端设备
            col.cx = ScaleDpi(180, dpi_);
            ListView_InsertColumn(hList_, 2, &col);

            col.pszText = const_cast<LPWSTR>(L"\u5185\u5BB9"); // 内容
            col.cx = ScaleDpi(320, dpi_);
            ListView_InsertColumn(hList_, 3, &col);

            // 已复制到剪贴板
            hToast_ = CreateWindowExW(
                0, L"STATIC", L"\u5DF2\u590D\u5236\u5230\u526A\u8D34\u677F",
                WS_CHILD | WS_CLIPSIBLINGS | WS_BORDER | SS_CENTER | SS_CENTERIMAGE,
                0, 0, ScaleDpi(164, dpi_), ScaleDpi(34, dpi_),
                hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdToastLabel)), hInst_, nullptr
            );

            RebuildAndApplyFont();
            ApplyTheme();
            LayoutControls();
            ReloadRecords();

            HWND targetHwnd = hwnd_;
            HistoryDatabase::Instance().SetOnHistoryChanged([targetHwnd]() {
                if (IsWindow(targetHwnd)) {
                    PostMessageW(targetHwnd, WM_APP_HISTORY_UPDATED, 0, 0);
                }
            });
            return 0;
        }

        case WM_DPICHANGED: {
            UINT newDpi = HIWORD(wParam);
            if (newDpi > 0) {
                dpi_ = newDpi;
                RebuildAndApplyFont();
                const auto* suggestedRect = reinterpret_cast<const RECT*>(lParam);
                if (suggestedRect) {
                    SetWindowPos(
                        hwnd_, nullptr,
                        suggestedRect->left, suggestedRect->top,
                        suggestedRect->right - suggestedRect->left,
                        suggestedRect->bottom - suggestedRect->top,
                        SWP_NOZORDER | SWP_NOACTIVATE
                    );
                }
                LayoutControls();
                InvalidateRect(hwnd_, nullptr, TRUE);
            }
            return 0;
        }

        case WM_GETMINMAXINFO: {
            UINT curDpi = hwnd_ ? dpi_ : QueryDpiForWindow(nullptr);
            DWORD style = hwnd_ ? static_cast<DWORD>(GetWindowLongPtrW(hwnd_, GWL_STYLE)) : (WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN);
            DWORD exStyle = hwnd_ ? static_cast<DWORD>(GetWindowLongPtrW(hwnd_, GWL_EXSTYLE)) : 0;
            RECT minRc = CalcWindowRectForClientDpi(kMinClientW, kMinClientH, style, exStyle, curDpi);
            auto* mmi = reinterpret_cast<MINMAXINFO*>(lParam);
            mmi->ptMinTrackSize.x = minRc.right - minRc.left;
            mmi->ptMinTrackSize.y = minRc.bottom - minRc.top;
            return 0;
        }

        case WM_SIZE:
            LayoutControls();
            return 0;

        case WM_SETTINGCHANGE:
            ApplyTheme();
            return 0;

        case WM_APP_HISTORY_UPDATED:
            ReloadRecords();
            return 0;

        case WM_TIMER: {
            if (wParam == kTimerSearch) {
                KillTimer(hwnd_, kTimerSearch);
                ApplyFilter();
                return 0;
            } else if (wParam == kTimerToast) {
                KillTimer(hwnd_, kTimerToast);
                if (hToast_) ShowWindow(hToast_, SW_HIDE);
                return 0;
            } else if (wParam == kTimerLeftLongPress) {
                KillTimer(hwnd_, kTimerLeftLongPress);
                if (leftPressedRow_ >= 0 && leftPressedRow_ < static_cast<int>(filteredRecords_.size())) {
                    leftLongPressTriggered_ = true;
                    CopyUtf8ToClipboard(filteredRecords_[static_cast<size_t>(leftPressedRow_)].content);
                }
                return 0;
            } else if (wParam == kTimerRightLongPress) {
                KillTimer(hwnd_, kTimerRightLongPress);
                if (rightPressedRow_ >= 0 && rightPressedRow_ < static_cast<int>(filteredRecords_.size())) {
                    rightLongPressTriggered_ = true;
                    CopyUtf8ToClipboard(filteredRecords_[static_cast<size_t>(rightPressedRow_)].content);
                }
                return 0;
            }
            break;
        }

        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == kIdComboCategory && code == CBN_SELCHANGE) {
                int sel = static_cast<int>(SendMessageW(hCombo_, CB_GETCURSEL, 0, 0));
                int32_t newCat = (sel == 1) ? HistoryDatabase::CATEGORY_CLIPBOARD : HistoryDatabase::CATEGORY_FILE;
                if (newCat != currentCategory_) {
                    currentCategory_ = newCat;
                    SaveCategory(newCat);
                    ReloadRecords();
                }
                return 0;
            } else if (id == kIdEditSearch && code == EN_CHANGE) {
                KillTimer(hwnd_, kTimerSearch);
                wchar_t buf[8]{};
                GetWindowTextW(hEditSearch_, buf, 4);
                if (buf[0] == L'\0') {
                    ApplyFilter();
                } else {
                    SetTimer(hwnd_, kTimerSearch, 250, nullptr);
                }
                return 0;
            } else if (id == kIdBtnClearQuery && code == BN_CLICKED) {
                SetWindowTextW(hEditSearch_, L"");
                return 0;
            } else if (id == kIdBtnClearHist && code == BN_CLICKED) {
                const wchar_t* catName = (currentCategory_ == HistoryDatabase::CATEGORY_CLIPBOARD)
                    ? L"\u526A\u8D34\u677F\u5386\u53F2"
                    : L"\u6587\u4EF6\u5386\u53F2";
                std::wstring msgText = std::wstring(L"\u786E\u5B9A\u8981\u6E05\u7A7A\u6240\u6709\u201C") +
                                       catName + L"\u201D\u8BB0\u5F55\u5417\uFF1F\u6B64\u64CD\u4F5C\u4E0D\u53EF\u6062\u590D\u3002";
                if (MessageBoxW(hwnd_, msgText.c_str(), L"\u6E05\u7A7A\u5386\u53F2", MB_YESNO | MB_ICONQUESTION) == IDYES) {
                    HistoryDatabase::Instance().ClearByCategory(currentCategory_);
                    ShowToast(L"\u5DF2\u6E05\u7A7A\u5386\u53F2\u8BB0\u5F55");
                }
                return 0;
            }
            break;
        }

        case WM_NOTIFY: {
            auto* nm = reinterpret_cast<NMHDR*>(lParam);
            if (nm && nm->hwndFrom == hList_ && nm->code == NM_CUSTOMDRAW) {
                auto* cd = reinterpret_cast<NMLVCUSTOMDRAW*>(lParam);
                if (cd->nmcd.dwDrawStage == CDDS_PREPAINT) {
                    return CDRF_NOTIFYITEMDRAW;
                }
                if (cd->nmcd.dwDrawStage == CDDS_ITEMPREPAINT) {
                    size_t row = static_cast<size_t>(cd->nmcd.dwItemSpec);
                    bool isEven = (row % 2 == 0);
                    if (isDark_) {
                        cd->clrTextBk = isEven ? RGB(0, 0, 0) : RGB(16, 42, 26);
                        cd->clrText = RGB(242, 242, 247);
                    } else {
                        cd->clrTextBk = isEven ? RGB(255, 255, 255) : RGB(234, 247, 238);
                        cd->clrText = RGB(24, 24, 27);
                    }
                    return CDRF_NEWFONT;
                }
            }
            break;
        }

        case WM_CTLCOLORSTATIC: {
            HWND hCtrl = reinterpret_cast<HWND>(lParam);
            HDC hdc = reinterpret_cast<HDC>(wParam);
            if (hCtrl == hToast_) {
                SetTextColor(hdc, RGB(255, 255, 255));
                SetBkColor(hdc, RGB(32, 32, 36));
                return reinterpret_cast<LRESULT>(hToastBrush_);
            }
            SetTextColor(hdc, isDark_ ? RGB(242, 242, 247) : RGB(24, 24, 27));
            SetBkColor(hdc, isDark_ ? RGB(24, 24, 27) : RGB(246, 246, 248));
            return reinterpret_cast<LRESULT>(hBgBrush_);
        }

        case WM_ERASEBKGND: {
            HDC hdc = reinterpret_cast<HDC>(wParam);
            RECT rc{};
            GetClientRect(hwnd_, &rc);
            FillRect(hdc, &rc, hBgBrush_);
            return 1;
        }

        case WM_DESTROY:
            HistoryDatabase::Instance().SetOnHistoryChanged(nullptr);
            KillTimer(hwnd_, kTimerSearch);
            KillTimer(hwnd_, kTimerToast);
            KillTimer(hwnd_, kTimerLeftLongPress);
            KillTimer(hwnd_, kTimerRightLongPress);
            if (hFont_) { DeleteObject(hFont_); hFont_ = nullptr; }
            if (hBgBrush_) { DeleteObject(hBgBrush_); hBgBrush_ = nullptr; }
            if (hToastBrush_) { DeleteObject(hToastBrush_); hToastBrush_ = nullptr; }
            if (ownsExtractedIcons_) {
                if (hIconBig_) { DestroyIcon(hIconBig_); hIconBig_ = nullptr; }
                if (hIconSmall_) { DestroyIcon(hIconSmall_); hIconSmall_ = nullptr; }
                ownsExtractedIcons_ = false;
            }
            hwnd_ = nullptr;
            hCombo_ = nullptr;
            hEditSearch_ = nullptr;
            hBtnClearQuery_ = nullptr;
            hBtnClearHist_ = nullptr;
            hList_ = nullptr;
            hToast_ = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd_, msg, wParam, lParam);
    }
};
