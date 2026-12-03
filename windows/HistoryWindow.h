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
#include <cwchar>
#include <string>
#include <vector>
#include <algorithm>
#include "HistoryDatabase.h"

#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "uxtheme.lib")
#pragma comment(lib, "shell32.lib")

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
            if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
                SetForegroundWindow(hDetailWnd_);
            }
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

        HWND hRef = (hOwner && IsWindow(hOwner)) ? hOwner : FindWindowW(L"MFilesMainClass", nullptr);
        UINT initDpi = GetDpiForHwnd(hRef);
        DWORD style = WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN;

        RECT defRc = CalcWindowRectForClientDpi(kInitClientW, kInitClientH, style, 0, initDpi);
        RECT minRc = CalcWindowRectForClientDpi(kMinClientW, kMinClientH, style, 0, initDpi);
        int minW = minRc.right - minRc.left;
        int minH = minRc.bottom - minRc.top;
        int winW = defRc.right - defRc.left;
        int winH = defRc.bottom - defRc.top;

        RECT wa{};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        int waW = wa.right - wa.left;
        int waH = wa.bottom - wa.top;
        if (winW > waW) winW = waW;
        if (winH > waH) winH = waH;
        int posX = wa.left + (waW - winW) / 2;
        int posY = wa.top + (waH - winH) / 2;

        int savedLogicalX = 0, savedLogicalY = 0, savedLogicalW = 0, savedLogicalH = 0;
        bool hasSavedRect = LoadSavedWindowRectLogical(savedLogicalX, savedLogicalY, savedLogicalW, savedLogicalH);
        if (hasSavedRect) {
            winW = (std::max)(minW, ScaleDpi(savedLogicalW, initDpi));
            winH = (std::max)(minH, ScaleDpi(savedLogicalH, initDpi));
            posX = ScaleDpi(savedLogicalX, initDpi);
            posY = ScaleDpi(savedLogicalY, initDpi);

            POINT centerPt{ posX + winW / 2, posY + winH / 2 };
            HMONITOR hMon = MonitorFromPoint(centerPt, MONITOR_DEFAULTTONEAREST);
            MONITORINFO mi{ sizeof(mi) };
            if (GetMonitorInfoW(hMon, &mi)) {
                const RECT& mwa = mi.rcWork;
                int mwaW = mwa.right - mwa.left;
                int mwaH = mwa.bottom - mwa.top;
                if (winW > mwaW) winW = mwaW;
                if (winH > mwaH) winH = mwaH;
                if (posX + winW > mwa.right) posX = mwa.right - winW;
                if (posY + winH > mwa.bottom) posY = mwa.bottom - winH;
                if (posX < mwa.left) posX = mwa.left;
                if (posY < mwa.top) posY = mwa.top;
            }
        }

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
            UINT actualDpi = GetDpiForHwnd(hwnd_);
            if (actualDpi != initDpi) {
                dpi_ = actualDpi;
                RECT actMin = CalcWindowRectForClientDpi(kMinClientW, kMinClientH, style, 0, dpi_);
                int actMinW = actMin.right - actMin.left;
                int actMinH = actMin.bottom - actMin.top;
                int adjW = 0, adjH = 0, adjX = 0, adjY = 0;

                HMONITOR hMon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
                MONITORINFO mi{ sizeof(mi) };
                GetMonitorInfoW(hMon, &mi);
                const RECT& mwa = mi.rcWork;
                int mwaW = mwa.right - mwa.left;
                int mwaH = mwa.bottom - mwa.top;

                if (hasSavedRect) {
                    adjW = (std::min)(mwaW, (std::max)(actMinW, ScaleDpi(savedLogicalW, dpi_)));
                    adjH = (std::min)(mwaH, (std::max)(actMinH, ScaleDpi(savedLogicalH, dpi_)));
                    adjX = ScaleDpi(savedLogicalX, dpi_);
                    adjY = ScaleDpi(savedLogicalY, dpi_);
                    if (adjX + adjW > mwa.right) adjX = mwa.right - adjW;
                    if (adjY + adjH > mwa.bottom) adjY = mwa.bottom - adjH;
                    if (adjX < mwa.left) adjX = mwa.left;
                    if (adjY < mwa.top) adjY = mwa.top;
                } else {
                    RECT adj = CalcWindowRectForClientDpi(kInitClientW, kInitClientH, style, 0, dpi_);
                    adjW = (std::min)(mwaW, static_cast<int>(adj.right - adj.left));
                    adjH = (std::min)(mwaH, static_cast<int>(adj.bottom - adj.top));
                    adjX = mwa.left + (mwaW - adjW) / 2;
                    adjY = mwa.top + (mwaH - adjH) / 2;
                }

                SetWindowPos(hwnd_, nullptr, adjX, adjY, adjW, adjH, SWP_NOZORDER | SWP_NOACTIVATE);
                RebuildScaledFont();
                LayoutControls();
            }
            if (hIconBig_) SendMessageW(hwnd_, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(hIconBig_));
            if (hIconSmall_) SendMessageW(hwnd_, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(hIconSmall_));
            ShowWindow(hwnd_, SW_SHOW);
            UpdateWindow(hwnd_);
            SetForegroundWindow(hwnd_);
        }
    }

private:
    HistoryWindow() = default;

    static constexpr int kInitClientW = 740;
    static constexpr int kInitClientH = 500;
    static constexpr int kMinClientW  = 520;
    static constexpr int kMinClientH  = 340;

    static constexpr int kDetailClientW    = 500;
    static constexpr int kDetailClientH    = 340;
    static constexpr int kDetailMinClientW = 320;
    static constexpr int kDetailMinClientH = 200;

    static constexpr int kIdComboCategory = 3101;
    static constexpr int kIdEditSearch    = 3102;
    static constexpr int kIdBtnClearQuery = 3103;
    static constexpr int kIdBtnClearHist  = 3104;
    static constexpr int kIdListHistory   = 3105;
    static constexpr int kIdToastLabel    = 3106;
    static constexpr int kIdEditDetail    = 3201;

    static constexpr UINT_PTR kTimerSearch         = 1;
    static constexpr UINT_PTR kTimerToast          = 2;
    static constexpr UINT_PTR kTimerLeftLongPress  = 3;
    static constexpr UINT_PTR kTimerRightLongPress = 4;
    static constexpr UINT WM_APP_HISTORY_UPDATED   = WM_APP + 71;
    static constexpr UINT kWmDpiChanged            = 0x02E0;

    HINSTANCE hInst_ = nullptr;
    HWND hwnd_ = nullptr;
    HWND hCombo_ = nullptr;
    HWND hEditSearch_ = nullptr;
    HWND hBtnClearQuery_ = nullptr;
    HWND hBtnClearHist_ = nullptr;
    HWND hList_ = nullptr;
    HWND hToast_ = nullptr;
    HWND hDetailWnd_ = nullptr;
    HWND hDetailEdit_ = nullptr;
    HFONT hFont_ = nullptr;
    HBRUSH hBgBrush_ = nullptr;
    HBRUSH hToastBrush_ = nullptr;
    HBRUSH hDetailEditBrush_ = nullptr;
    HICON hIconBig_ = nullptr;
    HICON hIconSmall_ = nullptr;
    bool ownsExtractedIcons_ = false;
    bool placementSaved_ = false;
    bool detailPlacementSaved_ = false;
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

    static UINT GetDpiForHwnd(HWND hwnd) {
        using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
        static auto pGetDpiForWindow = reinterpret_cast<GetDpiForWindowFn>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow")
        );
        if (pGetDpiForWindow && hwnd && IsWindow(hwnd)) {
            UINT d = pGetDpiForWindow(hwnd);
            if (d > 0) return d;
        }
        HDC hdc = GetDC(hwnd);
        UINT d = 96;
        if (hdc) {
            int logX = GetDeviceCaps(hdc, LOGPIXELSX);
            if (logX > 0) d = static_cast<UINT>(logX);
            ReleaseDC(hwnd, hdc);
        }
        return d;
    }

    static int ScaleDpi(int px, UINT dpi) {
        return MulDiv(px, static_cast<int>(dpi), 96);
    }

    static int UnscaleDpi(int px, UINT dpi) {
        return (dpi > 0) ? MulDiv(px, 96, static_cast<int>(dpi)) : px;
    }

    static RECT CalcWindowRectForClientDpi(int clientW, int clientH, DWORD style, DWORD exStyle, UINT dpi) {
        RECT rc{ 0, 0, ScaleDpi(clientW, dpi), ScaleDpi(clientH, dpi) };
        using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
        static auto pAdjustForDpi = reinterpret_cast<AdjustWindowRectExForDpiFn>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi")
        );
        if (pAdjustForDpi) {
            pAdjustForDpi(&rc, style, FALSE, exStyle, dpi);
        } else {
            AdjustWindowRectEx(&rc, style, FALSE, exStyle);
        }
        return rc;
    }

    void RebuildScaledFont() {
        HFONT newFont = CreateFontW(
            -ScaleDpi(14, dpi_), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
            CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI"
        );
        if (!newFont) return;
        HFONT oldFont = hFont_;
        hFont_ = newFont;

        HWND ctrls[] = { hCombo_, hEditSearch_, hBtnClearQuery_, hBtnClearHist_, hList_, hToast_, hDetailEdit_ };
        for (HWND c : ctrls) {
            if (c) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(hFont_), TRUE);
        }
        if (hCombo_) {
            SendMessageW(hCombo_, CB_SETITEMHEIGHT, static_cast<WPARAM>(-1), ScaleDpi(22, dpi_));
            SendMessageW(hCombo_, CB_SETITEMHEIGHT, 0, ScaleDpi(22, dpi_));
        }
        if (oldFont) DeleteObject(oldFont);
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

    static bool LoadSavedWindowRectLogical(int& outX, int& outY, int& outW, int& outH) {
        std::wstring ini = GetIniPath();
        wchar_t bufX[32]{}, bufY[32]{}, bufW[32]{}, bufH[32]{};
        GetPrivateProfileStringW(L"History", L"WinX", L"", bufX, 31, ini.c_str());
        GetPrivateProfileStringW(L"History", L"WinY", L"", bufY, 31, ini.c_str());
        GetPrivateProfileStringW(L"History", L"WinW", L"", bufW, 31, ini.c_str());
        GetPrivateProfileStringW(L"History", L"WinH", L"", bufH, 31, ini.c_str());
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

    void SaveWindowRectLogical() {
        if (placementSaved_ || !hwnd_ || !IsWindow(hwnd_)) return;
        placementSaved_ = true;

        RECT rc{};
        if (!IsIconic(hwnd_) && !IsZoomed(hwnd_)) {
            if (!GetWindowRect(hwnd_, &rc)) return;
        } else {
            WINDOWPLACEMENT wp{ sizeof(wp) };
            if (!GetWindowPlacement(hwnd_, &wp)) return;
            rc = wp.rcNormalPosition;
            HMONITOR hMon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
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

        UINT curDpi = GetDpiForHwnd(hwnd_);
        int logicalX = UnscaleDpi(rc.left, curDpi);
        int logicalY = UnscaleDpi(rc.top, curDpi);
        int logicalW = UnscaleDpi(physW, curDpi);
        int logicalH = UnscaleDpi(physH, curDpi);

        std::wstring ini = GetIniPath();
        wchar_t buf[32]{};
        wsprintfW(buf, L"%d", logicalX);
        WritePrivateProfileStringW(L"History", L"WinX", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalY);
        WritePrivateProfileStringW(L"History", L"WinY", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalW);
        WritePrivateProfileStringW(L"History", L"WinW", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalH);
        WritePrivateProfileStringW(L"History", L"WinH", buf, ini.c_str());
    }

    static bool LoadSavedDetailWindowRectLogical(int& outX, int& outY, int& outW, int& outH) {
        std::wstring ini = GetIniPath();
        wchar_t bufX[32]{}, bufY[32]{}, bufW[32]{}, bufH[32]{};
        GetPrivateProfileStringW(L"HistoryDetail", L"WinX", L"", bufX, 31, ini.c_str());
        GetPrivateProfileStringW(L"HistoryDetail", L"WinY", L"", bufY, 31, ini.c_str());
        GetPrivateProfileStringW(L"HistoryDetail", L"WinW", L"", bufW, 31, ini.c_str());
        GetPrivateProfileStringW(L"HistoryDetail", L"WinH", L"", bufH, 31, ini.c_str());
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

    void SaveDetailWindowRectLogical() {
        if (detailPlacementSaved_ || !hDetailWnd_ || !IsWindow(hDetailWnd_)) return;
        detailPlacementSaved_ = true;

        RECT rc{};
        if (!IsIconic(hDetailWnd_) && !IsZoomed(hDetailWnd_)) {
            if (!GetWindowRect(hDetailWnd_, &rc)) return;
        } else {
            WINDOWPLACEMENT wp{ sizeof(wp) };
            if (!GetWindowPlacement(hDetailWnd_, &wp)) return;
            rc = wp.rcNormalPosition;
            HMONITOR hMon = MonitorFromWindow(hDetailWnd_, MONITOR_DEFAULTTONEAREST);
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

        UINT curDpi = GetDpiForHwnd(hDetailWnd_);
        int logicalX = UnscaleDpi(rc.left, curDpi);
        int logicalY = UnscaleDpi(rc.top, curDpi);
        int logicalW = UnscaleDpi(physW, curDpi);
        int logicalH = UnscaleDpi(physH, curDpi);

        std::wstring ini = GetIniPath();
        wchar_t buf[32]{};
        wsprintfW(buf, L"%d", logicalX);
        WritePrivateProfileStringW(L"HistoryDetail", L"WinX", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalY);
        WritePrivateProfileStringW(L"HistoryDetail", L"WinY", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalW);
        WritePrivateProfileStringW(L"HistoryDetail", L"WinW", buf, ini.c_str());
        wsprintfW(buf, L"%d", logicalH);
        WritePrivateProfileStringW(L"HistoryDetail", L"WinH", buf, ini.c_str());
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

    static std::wstring NormalizeNewlinesForEdit(const std::wstring& src) {
        std::wstring out;
        out.reserve(src.size() + 32);
        for (size_t i = 0; i < src.size(); ++i) {
            if (src[i] == L'\r') {
                out.push_back(L'\r');
                if (i + 1 < src.size() && src[i + 1] == L'\n') {
                    out.push_back(L'\n');
                    ++i;
                } else {
                    out.push_back(L'\n');
                }
            } else if (src[i] == L'\n') {
                out.push_back(L'\r');
                out.push_back(L'\n');
            } else {
                out.push_back(src[i]);
            }
        }
        return out;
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

        if (hDetailEditBrush_) DeleteObject(hDetailEditBrush_);
        hDetailEditBrush_ = CreateSolidBrush(isDark_ ? RGB(18, 18, 20) : RGB(255, 255, 255));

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
        if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
            DwmSetWindowAttribute(hDetailWnd_, 20, &darkAttr, sizeof(darkAttr));
            if (hDetailEdit_) {
                SetWindowTheme(hDetailEdit_, isDark_ ? L"DarkMode_Explorer" : L"Explorer", nullptr);
                InvalidateRect(hDetailEdit_, nullptr, TRUE);
            }
            InvalidateRect(hDetailWnd_, nullptr, TRUE);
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
        int clearHistW = ScaleDpi(92, dpi_);
        int clearSearchW = ScaleDpi(28, dpi_);
        int searchX = pad + comboW + gap;
        int searchW = (std::max)(ScaleDpi(120, dpi_), w - searchX - clearSearchW - gap - clearHistW - pad);

        if (hCombo_) MoveWindow(hCombo_, pad, pad, comboW, ScaleDpi(220, dpi_), TRUE);
        if (hEditSearch_) MoveWindow(hEditSearch_, searchX, pad, searchW, topH, TRUE);
        if (hBtnClearQuery_) MoveWindow(hBtnClearQuery_, searchX + searchW + ScaleDpi(2, dpi_), pad, clearSearchW, topH, TRUE);
        if (hBtnClearHist_) MoveWindow(hBtnClearHist_, w - pad - clearHistW, pad, clearHistW, topH, TRUE);

        int listY = pad + topH + gap;
        int listH = (std::max)(ScaleDpi(80, dpi_), h - listY - pad);
        if (hList_) {
            MoveWindow(hList_, pad, listY, w - pad * 2, listH, TRUE);
            int c0 = ScaleDpi(152, dpi_);
            int c1 = ScaleDpi(56, dpi_);
            int c2 = ScaleDpi(180, dpi_);
            int c3 = (std::max)(ScaleDpi(180, dpi_), (w - pad * 2) - c0 - c1 - c2 - ScaleDpi(24, dpi_));
            ListView_SetColumnWidth(hList_, 0, c0);
            ListView_SetColumnWidth(hList_, 1, c1);
            ListView_SetColumnWidth(hList_, 2, c2);
            ListView_SetColumnWidth(hList_, 3, c3);
        }

        if (hToast_) {
            int toastW = ScaleDpi(164, dpi_);
            int toastH = ScaleDpi(34, dpi_);
            MoveWindow(hToast_, (w - toastW) / 2, h - pad - toastH - ScaleDpi(18, dpi_), toastW, toastH, TRUE);
            SetWindowPos(hToast_, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        }
    }

    // ==================== 双击记录详细信息模态小窗口 ====================
    void LayoutDetailControls() {
        if (!hDetailWnd_ || !IsWindow(hDetailWnd_) || !hDetailEdit_) return;
        RECT rc{};
        GetClientRect(hDetailWnd_, &rc);
        UINT curDpi = GetDpiForHwnd(hDetailWnd_);
        int pad = ScaleDpi(12, curDpi);
        int editW = (std::max)(10, static_cast<int>(rc.right - rc.left) - pad * 2);
        int editH = (std::max)(10, static_cast<int>(rc.bottom - rc.top) - pad * 2);
        MoveWindow(hDetailEdit_, pad, pad, editW, editH, TRUE);
    }

    void CloseDetailDialog() {
        SaveDetailWindowRectLogical();
        if (hwnd_ && IsWindow(hwnd_)) {
            EnableWindow(hwnd_, TRUE);
        }
        if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
            DestroyWindow(hDetailWnd_);
        }
        if (hwnd_ && IsWindow(hwnd_)) {
            SetForegroundWindow(hwnd_);
        }
    }

    void ShowDetailDialog(const TransferHistoryRecord& rec) {
        if (!hwnd_ || !IsWindow(hwnd_)) return;

        KillTimer(hwnd_, kTimerLeftLongPress);
        KillTimer(hwnd_, kTimerRightLongPress);
        leftPressedRow_ = -1;
        rightPressedRow_ = -1;

        static bool detailClassRegistered = false;
        if (!detailClassRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.style = CS_HREDRAW | CS_VREDRAW;
            wc.lpfnWndProc = &HistoryWindow::StaticDetailWndProc;
            wc.hInstance = hInst_;
            wc.hIcon = hIconBig_ ? hIconBig_ : LoadIconW(nullptr, IDI_APPLICATION);
            wc.hIconSm = hIconSmall_ ? hIconSmall_ : wc.hIcon;
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
            wc.lpszClassName = L"MFilesHistoryDetailClass";
            RegisterClassExW(&wc);
            detailClassRegistered = true;
        }

        std::wstring wTime = Utf8ToWide(rec.created_at);
        std::wstring wDir = (rec.direction == HistoryDatabase::DIRECTION_RECEIVE)
            ? L"\u63A5\u6536"
            : L"\u53D1\u9001";
        std::wstring wPeer = Utf8ToWide(
            (!rec.peer_name.empty() && rec.peer_name != rec.peer_ip)
                ? (rec.peer_name + " (" + rec.peer_ip + ")")
                : rec.peer_ip
        );
        std::wstring wContent = NormalizeNewlinesForEdit(Utf8ToWide(rec.content));

        // 日期时间 / 方向 / 对端设备 / 详细信息
        std::wstring fullText =
            L"\u65E5\u671F\u65F6\u95F4\uFF1A" + wTime + L"\r\n" +
            L"\u65B9\u5411\uFF1A" + wDir + L"\r\n" +
            L"\u5BF9\u7AEF\u8BBE\u5907\uFF1A" + wPeer + L"\r\n" +
            L"\u8BE6\u7EC6\u5185\u5BB9\uFF1A\r\n" + wContent;

        if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
            EnableWindow(hwnd_, FALSE);
            if (hDetailEdit_) {
                SetWindowTextW(hDetailEdit_, fullText.c_str());
                SendMessageW(hDetailEdit_, EM_SETSEL, static_cast<WPARAM>(-1), 0);
            }
            ShowWindow(hDetailWnd_, SW_SHOW);
            SetForegroundWindow(hDetailWnd_);
            if (hDetailEdit_) SetFocus(hDetailEdit_);
            return;
        }

        UINT initDpi = GetDpiForHwnd(hwnd_);
        DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_CLIPCHILDREN;
        RECT defRc = CalcWindowRectForClientDpi(kDetailClientW, kDetailClientH, style, 0, initDpi);
        RECT minRc = CalcWindowRectForClientDpi(kDetailMinClientW, kDetailMinClientH, style, 0, initDpi);
        int minW = minRc.right - minRc.left;
        int minH = minRc.bottom - minRc.top;
        int winW = defRc.right - defRc.left;
        int winH = defRc.bottom - defRc.top;

        RECT ownerRc{};
        GetWindowRect(hwnd_, &ownerRc);
        int posX = ownerRc.left + ((ownerRc.right - ownerRc.left) - winW) / 2;
        int posY = ownerRc.top + ((ownerRc.bottom - ownerRc.top) - winH) / 2;

        HMONITOR hMon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi{ sizeof(mi) };
        if (GetMonitorInfoW(hMon, &mi)) {
            const RECT& mwa = mi.rcWork;
            int mwaW = mwa.right - mwa.left;
            int mwaH = mwa.bottom - mwa.top;
            if (winW > mwaW) winW = mwaW;
            if (winH > mwaH) winH = mwaH;
            if (posX + winW > mwa.right) posX = mwa.right - winW;
            if (posY + winH > mwa.bottom) posY = mwa.bottom - winH;
            if (posX < mwa.left) posX = mwa.left;
            if (posY < mwa.top) posY = mwa.top;
        }

        int savedLogicalX = 0, savedLogicalY = 0, savedLogicalW = 0, savedLogicalH = 0;
        bool hasSavedRect = LoadSavedDetailWindowRectLogical(savedLogicalX, savedLogicalY, savedLogicalW, savedLogicalH);
        if (hasSavedRect) {
            winW = (std::max)(minW, ScaleDpi(savedLogicalW, initDpi));
            winH = (std::max)(minH, ScaleDpi(savedLogicalH, initDpi));
            posX = ScaleDpi(savedLogicalX, initDpi);
            posY = ScaleDpi(savedLogicalY, initDpi);

            POINT centerPt{ posX + winW / 2, posY + winH / 2 };
            HMONITOR hTargetMon = MonitorFromPoint(centerPt, MONITOR_DEFAULTTONEAREST);
            MONITORINFO targetMi{ sizeof(targetMi) };
            if (GetMonitorInfoW(hTargetMon, &targetMi)) {
                const RECT& mwa = targetMi.rcWork;
                int mwaW = mwa.right - mwa.left;
                int mwaH = mwa.bottom - mwa.top;
                if (winW > mwaW) winW = mwaW;
                if (winH > mwaH) winH = mwaH;
                if (posX + winW > mwa.right) posX = mwa.right - winW;
                if (posY + winH > mwa.bottom) posY = mwa.bottom - winH;
                if (posX < mwa.left) posX = mwa.left;
                if (posY < mwa.top) posY = mwa.top;
            }
        }

        EnableWindow(hwnd_, FALSE);

        // 标题: "传输历史 - 详细信息"
        hDetailWnd_ = CreateWindowExW(
            0,
            L"MFilesHistoryDetailClass",
            L"\u4F20\u8F93\u5386\u53F2 - \u8BE6\u7EC6\u4FE1\u606F",
            style,
            posX, posY, winW, winH,
            hwnd_, nullptr, hInst_, this
        );

        if (!hDetailWnd_) {
            EnableWindow(hwnd_, TRUE);
            return;
        }

        UINT actualDpi = GetDpiForHwnd(hDetailWnd_);
        if (actualDpi != initDpi) {
            if (actualDpi != dpi_) {
                dpi_ = actualDpi;
                RebuildScaledFont();
            }
            RECT actMin = CalcWindowRectForClientDpi(kDetailMinClientW, kDetailMinClientH, style, 0, actualDpi);
            int actMinW = actMin.right - actMin.left;
            int actMinH = actMin.bottom - actMin.top;
            int adjW = 0, adjH = 0, adjX = 0, adjY = 0;

            HMONITOR hActualMon = MonitorFromWindow(hDetailWnd_, MONITOR_DEFAULTTONEAREST);
            MONITORINFO actualMi{ sizeof(actualMi) };
            GetMonitorInfoW(hActualMon, &actualMi);
            const RECT& mwa = actualMi.rcWork;
            int mwaW = mwa.right - mwa.left;
            int mwaH = mwa.bottom - mwa.top;

            if (hasSavedRect) {
                adjW = (std::min)(mwaW, (std::max)(actMinW, ScaleDpi(savedLogicalW, actualDpi)));
                adjH = (std::min)(mwaH, (std::max)(actMinH, ScaleDpi(savedLogicalH, actualDpi)));
                adjX = ScaleDpi(savedLogicalX, actualDpi);
                adjY = ScaleDpi(savedLogicalY, actualDpi);
                if (adjX + adjW > mwa.right) adjX = mwa.right - adjW;
                if (adjY + adjH > mwa.bottom) adjY = mwa.bottom - adjH;
                if (adjX < mwa.left) adjX = mwa.left;
                if (adjY < mwa.top) adjY = mwa.top;
            } else {
                RECT adj = CalcWindowRectForClientDpi(kDetailClientW, kDetailClientH, style, 0, actualDpi);
                adjW = (std::min)(mwaW, static_cast<int>(adj.right - adj.left));
                adjH = (std::min)(mwaH, static_cast<int>(adj.bottom - adj.top));
                adjX = mwa.left + (mwaW - adjW) / 2;
                adjY = mwa.top + (mwaH - adjH) / 2;
            }

            SetWindowPos(hDetailWnd_, nullptr, adjX, adjY, adjW, adjH, SWP_NOZORDER | SWP_NOACTIVATE);
            LayoutDetailControls();
        }

        if (hDetailEdit_) {
            SetWindowTextW(hDetailEdit_, fullText.c_str());
        }
        if (hIconBig_) SendMessageW(hDetailWnd_, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(hIconBig_));
        if (hIconSmall_) SendMessageW(hDetailWnd_, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(hIconSmall_));

        ShowWindow(hDetailWnd_, SW_SHOW);
        UpdateWindow(hDetailWnd_);
        SetForegroundWindow(hDetailWnd_);
        if (hDetailEdit_) {
            SetFocus(hDetailEdit_);
            SendMessageW(hDetailEdit_, EM_SETSEL, static_cast<WPARAM>(-1), 0);
        }
    }

    static LRESULT CALLBACK DetailEditSubclassProc(HWND hWnd, UINT msg, WPARAM wParam, LPARAM lParam, UINT_PTR uIdSubclass, DWORD_PTR dwRefData) {
        auto* self = reinterpret_cast<HistoryWindow*>(dwRefData);
        if (msg == WM_KEYDOWN && wParam == VK_ESCAPE) {
            if (self && self->hDetailWnd_ && IsWindow(self->hDetailWnd_)) {
                PostMessageW(self->hDetailWnd_, WM_CLOSE, 0, 0);
            }
            return 0;
        }
        if (msg == WM_CHAR && wParam == VK_ESCAPE) {
            return 0;
        }
        if (msg == WM_NCDESTROY) {
            RemoveWindowSubclass(hWnd, &HistoryWindow::DetailEditSubclassProc, uIdSubclass);
        }
        return DefSubclassProc(hWnd, msg, wParam, lParam);
    }

    static LRESULT CALLBACK StaticDetailWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        HistoryWindow* self = nullptr;
        if (msg == WM_NCCREATE) {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lParam);
            self = reinterpret_cast<HistoryWindow*>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->hDetailWnd_ = hwnd;
        } else {
            self = reinterpret_cast<HistoryWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }
        if (self) return self->HandleDetailMessage(msg, wParam, lParam);
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    LRESULT HandleDetailMessage(UINT msg, WPARAM wParam, LPARAM lParam) {
        switch (msg) {
        case WM_CREATE: {
            detailPlacementSaved_ = false;
            BOOL darkAttr = isDark_ ? TRUE : FALSE;
            DwmSetWindowAttribute(hDetailWnd_, 20, &darkAttr, sizeof(darkAttr));

            hDetailEdit_ = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL,
                0, 0, 400, 260,
                hDetailWnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdEditDetail)), hInst_, nullptr
            );
            if (hDetailEdit_) {
                if (hFont_) {
                    SendMessageW(hDetailEdit_, WM_SETFONT, reinterpret_cast<WPARAM>(hFont_), TRUE);
                }
                SetWindowTheme(hDetailEdit_, isDark_ ? L"DarkMode_Explorer" : L"Explorer", nullptr);
                SetWindowSubclass(hDetailEdit_, &HistoryWindow::DetailEditSubclassProc, 1, reinterpret_cast<DWORD_PTR>(this));
            }
            LayoutDetailControls();
            return 0;
        }

        case kWmDpiChanged: {
            UINT newDpi = HIWORD(wParam);
            if (newDpi > 0) {
                dpi_ = newDpi;
                RebuildScaledFont();
            }
            if (auto* suggested = reinterpret_cast<const RECT*>(lParam)) {
                SetWindowPos(hDetailWnd_, nullptr,
                             suggested->left, suggested->top,
                             suggested->right - suggested->left,
                             suggested->bottom - suggested->top,
                             SWP_NOZORDER | SWP_NOACTIVATE);
            }
            LayoutDetailControls();
            return 0;
        }

        case WM_GETMINMAXINFO: {
            auto* mmi = reinterpret_cast<MINMAXINFO*>(lParam);
            DWORD style = static_cast<DWORD>(GetWindowLongPtrW(hDetailWnd_, GWL_STYLE));
            if (style == 0) style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_CLIPCHILDREN;
            UINT d = (hDetailWnd_ && IsWindow(hDetailWnd_)) ? GetDpiForHwnd(hDetailWnd_) : dpi_;
            RECT minRc = CalcWindowRectForClientDpi(kDetailMinClientW, kDetailMinClientH, style, 0, d);
            mmi->ptMinTrackSize.x = minRc.right - minRc.left;
            mmi->ptMinTrackSize.y = minRc.bottom - minRc.top;
            return 0;
        }

        case WM_SIZE:
            LayoutDetailControls();
            return 0;

        case WM_KEYDOWN:
            if (wParam == VK_ESCAPE) {
                CloseDetailDialog();
                return 0;
            }
            break;

        case WM_COMMAND:
            if (LOWORD(wParam) == IDCANCEL) {
                CloseDetailDialog();
                return 0;
            }
            break;

        case WM_CTLCOLORSTATIC: {
            HWND hCtrl = reinterpret_cast<HWND>(lParam);
            HDC hdc = reinterpret_cast<HDC>(wParam);
            if (hCtrl == hDetailEdit_ && hDetailEditBrush_) {
                SetTextColor(hdc, isDark_ ? RGB(242, 242, 247) : RGB(24, 24, 27));
                SetBkColor(hdc, isDark_ ? RGB(18, 18, 20) : RGB(255, 255, 255));
                return reinterpret_cast<LRESULT>(hDetailEditBrush_);
            }
            break;
        }

        case WM_ERASEBKGND: {
            if (hBgBrush_) {
                HDC hdc = reinterpret_cast<HDC>(wParam);
                RECT rc{};
                GetClientRect(hDetailWnd_, &rc);
                FillRect(hdc, &rc, hBgBrush_);
                return 1;
            }
            break;
        }

        case WM_CLOSE:
            CloseDetailDialog();
            return 0;

        case WM_DESTROY:
            SaveDetailWindowRectLogical();
            if (hwnd_ && IsWindow(hwnd_)) {
                EnableWindow(hwnd_, TRUE);
            }
            hDetailWnd_ = nullptr;
            hDetailEdit_ = nullptr;
            return 0;
        }
        return DefWindowProcW(hDetailWnd_, msg, wParam, lParam);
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
            int slop = ScaleDpi(6, self->dpi_);
            if (self->leftPressedRow_ >= 0) {
                if (abs(x - self->leftPressPt_.x) > slop || abs(y - self->leftPressPt_.y) > slop) {
                    self->leftPressedRow_ = -1;
                    KillTimer(self->hwnd_, kTimerLeftLongPress);
                }
            }
            if (self->rightPressedRow_ >= 0) {
                if (abs(x - self->rightPressPt_.x) > slop || abs(y - self->rightPressPt_.y) > slop) {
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

            placementSaved_ = false;
            dpi_ = GetDpiForHwnd(hwnd_);
            currentCategory_ = LoadSavedCategory();
            hToastBrush_ = CreateSolidBrush(RGB(32, 32, 36));

            hCombo_ = CreateWindowExW(
                0, WC_COMBOBOXW, L"",
                WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST | WS_TABSTOP,
                0, 0, 120, 200, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdComboCategory)), hInst_, nullptr
            );
            // "文件历史", "剪贴板历史"
            SendMessageW(hCombo_, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\u6587\u4EF6\u5386\u53F2"));
            SendMessageW(hCombo_, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\u526A\u8D34\u677F\u5386\u53F2"));
            SendMessageW(hCombo_, CB_SETCURSEL, (currentCategory_ == HistoryDatabase::CATEGORY_CLIPBOARD) ? 1 : 0, 0);

            hEditSearch_ = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL | WS_TABSTOP,
                0, 0, 200, 28, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdEditSearch)), hInst_, nullptr
            );
            SendMessageW(hEditSearch_, EM_SETCUEBANNER, TRUE,
                         reinterpret_cast<LPARAM>(L"\u8F93\u5165\u5173\u952E\u5B57\u6A21\u7CCA\u641C\u7D22..."));

            hBtnClearQuery_ = CreateWindowExW(
                0, L"BUTTON", L"\u00D7",
                WS_CHILD | BS_PUSHBUTTON,
                0, 0, 28, 28, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdBtnClearQuery)), hInst_, nullptr
            );

            // "清空历史"
            hBtnClearHist_ = CreateWindowExW(
                0, L"BUTTON", L"\u6E05\u7A7A\u5386\u53F2",
                WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON | WS_TABSTOP,
                0, 0, 92, 28, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdBtnClearHist)), hInst_, nullptr
            );

            hList_ = CreateWindowExW(
                WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
                WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS | WS_TABSTOP,
                0, 0, 600, 400, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdListHistory)), hInst_, nullptr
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
            col.cx = ScaleDpi(360, dpi_);
            ListView_InsertColumn(hList_, 3, &col);

            // 已复制到剪贴板
            hToast_ = CreateWindowExW(
                0, L"STATIC", L"\u5DF2\u590D\u5236\u5230\u526A\u8D34\u677F",
                WS_CHILD | WS_CLIPSIBLINGS | WS_BORDER | SS_CENTER | SS_CENTERIMAGE,
                0, 0, 164, 34, hwnd_, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kIdToastLabel)), hInst_, nullptr
            );

            RebuildScaledFont();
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

        case kWmDpiChanged: {
            UINT newDpi = HIWORD(wParam);
            if (newDpi > 0) {
                dpi_ = newDpi;
            }
            RebuildScaledFont();
            if (auto* suggested = reinterpret_cast<const RECT*>(lParam)) {
                SetWindowPos(hwnd_, nullptr,
                             suggested->left, suggested->top,
                             suggested->right - suggested->left,
                             suggested->bottom - suggested->top,
                             SWP_NOZORDER | SWP_NOACTIVATE);
            }
            LayoutControls();
            return 0;
        }

        case WM_GETMINMAXINFO: {
            auto* mmi = reinterpret_cast<MINMAXINFO*>(lParam);
            DWORD style = static_cast<DWORD>(GetWindowLongPtrW(hwnd_, GWL_STYLE));
            DWORD exStyle = static_cast<DWORD>(GetWindowLongPtrW(hwnd_, GWL_EXSTYLE));
            if (style == 0) style = WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN;
            UINT d = (hwnd_ && IsWindow(hwnd_)) ? GetDpiForHwnd(hwnd_) : dpi_;
            RECT minRc = CalcWindowRectForClientDpi(kMinClientW, kMinClientH, style, exStyle, d);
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
            if (nm && nm->hwndFrom == hList_) {
                if (nm->code == NM_DBLCLK) {
                    auto* lpnmia = reinterpret_cast<NMITEMACTIVATE*>(lParam);
                    int row = lpnmia ? lpnmia->iItem : ListView_GetNextItem(hList_, -1, LVNI_SELECTED);
                    if (row >= 0 && row < static_cast<int>(filteredRecords_.size())) {
                        ShowDetailDialog(filteredRecords_[static_cast<size_t>(row)]);
                    }
                    return 0;
                }
                if (nm->code == NM_CUSTOMDRAW) {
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

        case WM_CLOSE:
            if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
                SaveDetailWindowRectLogical();
                DestroyWindow(hDetailWnd_);
            }
            SaveWindowRectLogical();
            DestroyWindow(hwnd_);
            return 0;

        case WM_DESTROY:
            if (hDetailWnd_ && IsWindow(hDetailWnd_)) {
                SaveDetailWindowRectLogical();
                DestroyWindow(hDetailWnd_);
            }
            SaveWindowRectLogical();
            HistoryDatabase::Instance().SetOnHistoryChanged(nullptr);
            KillTimer(hwnd_, kTimerSearch);
            KillTimer(hwnd_, kTimerToast);
            KillTimer(hwnd_, kTimerLeftLongPress);
            KillTimer(hwnd_, kTimerRightLongPress);
            if (hFont_) { DeleteObject(hFont_); hFont_ = nullptr; }
            if (hBgBrush_) { DeleteObject(hBgBrush_); hBgBrush_ = nullptr; }
            if (hToastBrush_) { DeleteObject(hToastBrush_); hToastBrush_ = nullptr; }
            if (hDetailEditBrush_) { DeleteObject(hDetailEditBrush_); hDetailEditBrush_ = nullptr; }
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
            hDetailWnd_ = nullptr;
            hDetailEdit_ = nullptr;
            return 0;
        }
        return DefWindowProcW(hwnd_, msg, wParam, lParam);
    }
};
