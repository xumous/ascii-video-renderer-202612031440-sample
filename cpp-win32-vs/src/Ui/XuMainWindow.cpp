/* ============================================================================
 * XuMainWindow.cpp —— 徐某 Win32 版主窗口实现
 *
 * 结构说明：
 *   1) 窗口类注册与消息分发（主窗口 + 自绘画布两个类）；
 *   2) 菜单、右侧原生控件、状态栏的创建与布局；
 *   3) 打开媒体（视频走 ffmpeg 解码，图片走 GDI+）、播放控制、保存/导出；
 *   4) 定时器拉帧 + 画布自绘（黑底、等比最大填充、空状态提示）。
 *
 * 为什么画布单独注册窗口类：Win32 里“自绘区域”最自然的做法就是子窗口 + WM_PAINT，
 * 这样窗口缩放时子窗口自动收到重绘消息，不必在主窗口里裁剪区域手工计算。
 * ==========================================================================*/
#include "XuMainWindow.h"
#include "XuExportDialog.h"

#include "../Media/XuFfmpeg.h"
#include "../Media/XuImage.h"
#include "../Media/XuUtil.h"

// Win32 头：窗口、控件、状态栏、拖放、通用对话框。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>    // TRACKBAR / UPDOWN / STATUS / PROGRESS
#include <commdlg.h>     // GetOpenFileName / GetSaveFileName
#include <shellapi.h>    // DragAcceptFiles / HDROP

#include <algorithm>     // std::min / std::max
#include <cstdio>        // printf（截图模式） / memcpy
#include <cstdlib>       // _wtoi
#include <cstring>       // memcpy

namespace xu
{
    namespace
    {
        // 主窗口类名。
        const wchar_t* kMainClass = L"XuMouAsciiWin32Main";
        // 画布子窗口类名。
        const wchar_t* kCanvasClass = L"XuMouAsciiWin32Canvas";
        // 右侧控制面板宽度（像素）。
        const int kPanelWidth = 300;
        // 定时器 ID（只用一个）。
        const UINT_PTR kTickTimer = 1;
        // 定时器周期（毫秒）：30ms ≈ 33fps，足够顺滑，CPU 占用也低。
        const UINT kTickPeriod = 30;
        // 截图模式：约 1.5 秒后截图（30ms × 50）。
        const int kSnapshotTicks = 50;

        /* 取系统消息字体（跟随系统缩放，中文显示正常）。
 * 用 NONCLIENTMETRICS 里的 lfMessageFont，比 GetStockObject 更贴近原生样式。 */
        HFONT uiFont()
        {
            // 静态缓存，全进程只创建一次。
            static HFONT font = nullptr;
            // 第一次调用时创建。
            if (!font)
            {
                // 非客户区度量结构。
                NONCLIENTMETRICSW ncm;
                // 必须填 cbSize。
                ncm.cbSize = sizeof(ncm);
                // 取系统参数（失败也能拿到默认值）。
                SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0);
                // 按消息字体创建 HFONT。
                font = CreateFontIndirectW(&ncm.lfMessageFont);
            }
            // 返回字体。
            return font;
        }

        /* 给控件设置字体。 */
        void applyFont(HWND h)
        {
            // WM_SETFONT：第二个参数 TRUE 表示立即重绘。
            SendMessageW(h, WM_SETFONT, (WPARAM)uiFont(), TRUE);
        }

        /* 取窗口文本。 */
        std::wstring getText(HWND h)
        {
            // 先取长度（不含结尾 0）。
            int n = GetWindowTextLengthW(h);
            // 空文本直接返回。
            if (n <= 0) return std::wstring();
            // 开缓冲（+1 放结尾 0）。
            std::wstring s(size_t(n) + 1, L'\0');
            // 真正读取。
            GetWindowTextW(h, &s[0], n + 1);
            // 截掉多余结尾。
            s.resize(size_t(n));
            // 返回。
            return s;
        }

        /* 写文本文件（UTF-8，无 BOM），返回是否完整写入。 */
        bool writeTextFileUtf8(const std::wstring& path, const std::string& text)
        {
            // 创建/覆盖目标文件。
            HANDLE h = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                                   CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
            // 打不开就失败（权限/路径问题）。
            if (h == INVALID_HANDLE_VALUE) return false;
            // 已写字节数。
            DWORD wrote = 0;
            // 一次写入（TXT 一般几百 KB，不用分块）。
            BOOL ok = WriteFile(h, text.data(), DWORD(text.size()), &wrote, nullptr);
            // 关闭文件。
            CloseHandle(h);
            // 必须全部写完才算成功（防止磁盘满造成静默截断）。
            return ok && wrote == DWORD(text.size());
        }

        /* 判断扩展名是否属于“视频”。 */
        bool isVideoExt(const std::wstring& ext)
        {
            // 常见视频容器，与 SPEC 第 1 节第 1 条一致。
            static const wchar_t* kVideo[] = {
                L"mp4", L"avi", L"mkv", L"mov", L"wmv", L"flv", L"webm",
                L"m4v", L"ts", L"mpg", L"mpeg", L"3gp", L"rmvb", L"m2ts"
            };
            // 逐个比较。
            for (const wchar_t* v : kVideo)
            {
                // 命中就是视频。
                if (ext == v) return true;
            }
            // 不是视频。
            return false;
        }

        /* 判断扩展名是否属于“图片”。 */
        bool isImageExt(const std::wstring& ext)
        {
            // GDI+ 能读的常见格式。
            static const wchar_t* kImage[] = {
                L"bmp", L"png", L"jpg", L"jpeg", L"gif", L"webp", L"tif", L"tiff", L"ico"
            };
            // 逐个比较。
            for (const wchar_t* v : kImage)
            {
                // 命中就是图片。
                if (ext == v) return true;
            }
            // 不是图片。
            return false;
        }

        /* 画布窗口过程：把绘制转发给 XuMainWindow。
 * 为什么用 GWLP_USERDATA 存 this：Win32 的窗口过程是 C 函数指针，没有捕获能力，
 * 用窗口附加数据存放对象指针是最标准、最不容易出错的做法。 */
LRESULT CALLBACK canvasProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
        {
            // 取回对象指针。
            XuMainWindow* self = reinterpret_cast<XuMainWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
            // 按消息分派。
            switch (msg)
            {
            case WM_CREATE:
                {
                    // 创建时把 this 存进窗口附加数据（lpCreateParams 由 CreateWindowEx 传入）。
                    CREATESTRUCTW* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
                    // 保存对象指针。
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)cs->lpCreateParams);
                    // 处理完毕。
                    return 0;
                }
            case WM_ERASEBKGND:
                // 背景全部在 paintCanvas 里绘制，这里返回 1 消除闪烁。
                return 1;
            case WM_PAINT:
                {
                    // 标准绘制流程。
                    PAINTSTRUCT ps;
                    // 开始绘制。
                    HDC hdc = BeginPaint(hwnd, &ps);
                    // 有对象就画字符画。
                    if (self) self->paintCanvas(hdc);
                    // 结束绘制。
                    EndPaint(hwnd, &ps);
                    // 已处理。
                    return 0;
                }
            case WM_SIZE:
                // 尺寸变化时整块重绘（黑底会被擦掉，必须重画）。
                InvalidateRect(hwnd, nullptr, FALSE);
                // 已处理。
                return 0;
            default:
                // 其余交给系统默认处理。
                break;
            }
            // 默认窗口过程。
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        /* 主窗口过程：把消息转发给 XuMainWindow::handleMessage。 */
LRESULT CALLBACK mainProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
        {
            // WM_NCCREATE 时窗口附加数据还没设置，需要从 CREATESTRUCT 里取。
            if (msg == WM_NCCREATE)
            {
                // 取出创建参数。
                CREATESTRUCTW* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
                // 存对象指针。
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)cs->lpCreateParams);
            }
            // 取回对象指针。
            XuMainWindow* self = reinterpret_cast<XuMainWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
            // 有对象就交给它处理。
            if (self)
            {
                // 结果值。
                long long result = 0;
                // handleMessage 返回 true 表示已处理。
                if (self->handleMessage(hwnd, msg, (unsigned long long)wp, (long long)lp, result))
                {
                    // 返回处理结果。
                    return (LRESULT)result;
                }
            }
            // 默认处理。
            return DefWindowProcW(hwnd, msg, wp, lp);
        }
    } // namespace

    // 构造：只做数据初始化，不创建窗口。
    XuMainWindow::XuMainWindow()
    {
        // 默认值：列数 300、帧率 24、音量 50、背景填充开、面板可见。
        columns_ = 300;
        // 默认帧率 24（原版一致）。
        fps_ = 24;
        // 默认音量 50。
        volume_ = 50;
        // 背景填充默认开。
        fill_ = true;
        // 面板默认显示。
        panelVisible_ = true;
    }

    // 析构：释放位图资源。
    XuMainWindow::~XuMainWindow()
    {
        // 有缓存位图就删掉，避免 GDI 泄漏。
        if (bitmap_)
        {
            // 删除位图对象。
            DeleteObject((HBITMAP)bitmap_);
            // 置空。
            bitmap_ = nullptr;
        }
        // 快捷键表也要删（由本对象创建）。
        if (accel_)
        {
            // 销毁加速键表。
            DestroyAcceleratorTable((HACCEL)accel_);
            // 置空。
            accel_ = nullptr;
        }
    }

    // 注册两个窗口类。
    bool XuMainWindow::registerClasses(void* hInstance)
    {
        // 模块实例。
        HINSTANCE inst = (HINSTANCE)hInstance;
        // ---- 主窗口类 ----
        WNDCLASSEXW wc;
        // 清零。
        ZeroMemory(&wc, sizeof(wc));
        // 结构大小。
        wc.cbSize = sizeof(wc);
        // CS_HREDRAW|CS_VREDRAW：宽高变化时整窗重绘，布局才不会留残影。
        wc.style = CS_HREDRAW | CS_VREDRAW;
        // 窗口过程。
        wc.lpfnWndProc = mainProc;
        // 实例句柄。
        wc.hInstance = inst;
        // 图标取资源 ID 1（由 res/app1.rc 或 app2.rc 编入）。
        wc.hIcon = LoadIconW(inst, MAKEINTRESOURCEW(1));
        // 小图标同一份。
        wc.hIconSm = wc.hIcon;
        // 标准箭头光标。
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        // 背景用系统按钮灰，右侧面板看起来才像原生程序。
        wc.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
        // 类名。
        wc.lpszClassName = kMainClass;
        // 注册（已注册会失败，但同样可用）。
        if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
        // ---- 画布类 ----
        WNDCLASSEXW cc;
        // 清零。
        ZeroMemory(&cc, sizeof(cc));
        // 结构大小。
        cc.cbSize = sizeof(cc);
        // 尺寸变化重绘。
        cc.style = CS_HREDRAW | CS_VREDRAW;
        // 画布过程。
        cc.lpfnWndProc = canvasProc;
        // 实例句柄。
        cc.hInstance = inst;
        // 无光标（黑底上不需要）。
        cc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        // 黑底：空状态时也是黑画布。
        cc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
        // 类名。
        cc.lpszClassName = kCanvasClass;
        // 注册。
        if (!RegisterClassExW(&cc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
        // 两个类都注册成功。
        return true;
    }

    // 创建主窗口。
    bool XuMainWindow::create(void* hInstance, int nCmdShow,
                              const std::wstring& snapshotImage, const std::wstring& snapshotOut)
    {
        // 保存实例句柄。
        hInst_ = hInstance;
        // 记录截图模式的目标路径。
        snapshotPath_ = snapshotOut;
        // 标题带上署名。
        const std::wstring title = L"徐某 ASCII 字符视频播放器 - C++17/Win32 - 徐某";
        // 创建窗口（默认系统样式：可缩放边框 + 标题栏 + 最小化/最大化）。
        hwnd_ = CreateWindowExW(0, kMainClass, title.c_str(),
                                WS_OVERLAPPEDWINDOW,
                                CW_USEDEFAULT, CW_USEDEFAULT, 1500, 900,
                                nullptr, nullptr, (HINSTANCE)hInstance, this);
        // 创建失败返回。
        if (!hwnd_) return false;
        // 允许把文件拖进窗口。
        DragAcceptFiles((HWND)hwnd_, TRUE);
        // 显示窗口。
        ShowWindow((HWND)hwnd_, nCmdShow);
        // 首次绘制。
        UpdateWindow((HWND)hwnd_);
        // 状态栏初始提示。
        updateStatus(L"就绪：打开视频/图片（Ctrl+O）或直接把文件拖进窗口");
        // 截图模式：加载指定图片（若有）并启动定时器，稍后自动截图退出。
        if (!snapshotPath_.empty())
        {
            // 有图片就先打开，让截图里能看到真实的字符画。
            if (!snapshotImage.empty()) openPath(snapshotImage);
            // 启动定时器计数。
            SetTimer((HWND)hwnd_, kTickTimer, kTickPeriod, nullptr);
            // 让窗口置顶，保证截图不被别的窗口盖住。
            SetWindowPos((HWND)hwnd_, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
            // 完成。
            return true;
        }
        // 正常模式：启动轮询定时器。
        SetTimer((HWND)hwnd_, kTickTimer, kTickPeriod, nullptr);
        // 成功。
        return true;
    }

    // 创建菜单栏。
    void XuMainWindow::buildMenu()
    {
        // 菜单栏主句柄。
        HMENU bar = CreateMenu();
        // ---- 文件 ----
        HMENU fileMenu = CreatePopupMenu();
        // 打开（Ctrl+O）。
        AppendMenuW(fileMenu, MF_STRING, IDM_FILE_OPEN, L"打开视频/图片(&O)\tCtrl+O");
        // 保存当前字符画（Ctrl+S）。
        AppendMenuW(fileMenu, MF_STRING, IDM_FILE_SAVE, L"保存当前字符画(&S)...\tCtrl+S");
        // 分隔线。
        AppendMenuW(fileMenu, MF_SEPARATOR, 0, nullptr);
        // 导出视频（Ctrl+E）。
        AppendMenuW(fileMenu, MF_STRING, IDM_FILE_EXPORT_VIDEO, L"导出字符视频(&E)...\tCtrl+E");
        // 导出 TXT（Ctrl+T）。
        AppendMenuW(fileMenu, MF_STRING, IDM_FILE_EXPORT_TEXT, L"导出当前为 TXT(&X)\tCtrl+T");
        // 分隔线。
        AppendMenuW(fileMenu, MF_SEPARATOR, 0, nullptr);
        // 退出（Ctrl+Q）。
        AppendMenuW(fileMenu, MF_STRING, IDM_FILE_EXIT, L"退出(&Q)\tCtrl+Q");
        // 挂到菜单栏。
        AppendMenuW(bar, MF_POPUP, (UINT_PTR)fileMenu, L"文件(&F)");
        // ---- 播放 ----
        HMENU playMenu = CreatePopupMenu();
        // 播放/暂停（空格）。
        AppendMenuW(playMenu, MF_STRING, IDM_PLAY_TOGGLE, L"播放 / 暂停(&P)\tSpace");
        // 停止。
        AppendMenuW(playMenu, MF_STRING, IDM_PLAY_STOP, L"停止(&T)");
        // 挂到菜单栏。
        AppendMenuW(bar, MF_POPUP, (UINT_PTR)playMenu, L"播放(&P)");
        // ---- 视图 ----
        HMENU viewMenu = CreatePopupMenu();
        // 面板显隐（带勾选标记）。
        AppendMenuW(viewMenu, MF_STRING | MF_CHECKED, IDM_VIEW_PANEL, L"控制面板(&D)");
        // 挂到菜单栏。
        AppendMenuW(bar, MF_POPUP, (UINT_PTR)viewMenu, L"视图(&V)");
        // ---- 帮助 ----
        HMENU helpMenu = CreatePopupMenu();
        // 关于。
        AppendMenuW(helpMenu, MF_STRING, IDM_HELP_ABOUT, L"关于(&A)");
        // 挂到菜单栏。
        AppendMenuW(bar, MF_POPUP, (UINT_PTR)helpMenu, L"帮助(&H)");
        // 设为主窗口菜单。
        SetMenu((HWND)hwnd_, bar);
        // 保存句柄（切换勾选状态时用）。
        menu_ = bar;

        // ---- 快捷键表 ----
        ACCEL acc[6];
        // Ctrl+O 打开。
        acc[0].fVirt = FVIRTKEY | FCONTROL;
        acc[0].key = 'O';
        acc[0].cmd = IDM_FILE_OPEN;
        // Ctrl+S 保存。
        acc[1].fVirt = FVIRTKEY | FCONTROL;
        acc[1].key = 'S';
        acc[1].cmd = IDM_FILE_SAVE;
        // Ctrl+E 导出视频。
        acc[2].fVirt = FVIRTKEY | FCONTROL;
        acc[2].key = 'E';
        acc[2].cmd = IDM_FILE_EXPORT_VIDEO;
        // Ctrl+T 导出 TXT。
        acc[3].fVirt = FVIRTKEY | FCONTROL;
        acc[3].key = 'T';
        acc[3].cmd = IDM_FILE_EXPORT_TEXT;
        // 空格 播放/暂停。
        acc[4].fVirt = FVIRTKEY;
        acc[4].key = VK_SPACE;
        acc[4].cmd = IDM_PLAY_TOGGLE;
        // Ctrl+Q 退出。
        acc[5].fVirt = FVIRTKEY | FCONTROL;
        acc[5].key = 'Q';
        acc[5].cmd = IDM_FILE_EXIT;
        // 创建加速键表。
        accel_ = CreateAcceleratorTableW(acc, 6);
    }

    // 创建画布、状态栏与右侧全部控件。
    void XuMainWindow::createChildren()
    {
        // 实例句柄。
        HINSTANCE inst = (HINSTANCE)hInst_;
        // ---- 状态栏 ----
        status_ = CreateWindowExW(0, STATUSCLASSNAMEW, nullptr,
                                  WS_CHILD | WS_VISIBLE | SBARS_SIZEGRIP,
                                  0, 0, 0, 0, (HWND)hwnd_, (HMENU)IDC_STATUS, inst, nullptr);
        // 状态栏字体。
        applyFont((HWND)status_);
        // ---- 画布 ----
        canvas_ = CreateWindowExW(0, kCanvasClass, nullptr,
                                  WS_CHILD | WS_VISIBLE,
                                  0, 0, 10, 10, (HWND)hwnd_, nullptr, inst, this);
        // ---- 右侧面板控件 ----
        // 统一用 WS_CHILD|WS_VISIBLE + BS_PUSHBUTTON 的普通按钮，保持系统默认样式。
        btnOpen_ = CreateWindowExW(0, L"BUTTON", L"打开视频",
                                   WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_OPEN, inst, nullptr);
        // 播放/暂停。
        btnPlay_ = CreateWindowExW(0, L"BUTTON", L"播放 / 暂停",
                                   WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_PLAY, inst, nullptr);
        // 停止。
        btnStop_ = CreateWindowExW(0, L"BUTTON", L"停止",
                                   WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_STOP, inst, nullptr);
        // 保存 PNG/JPEG。
        btnSave_ = CreateWindowExW(0, L"BUTTON", L"保存当前字符画 PNG",
                                   WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_SAVE, inst, nullptr);
        // 导出字符视频。
        btnExportVideo_ = CreateWindowExW(0, L"BUTTON", L"导出字符视频...",
                                          WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                          0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_EXPORT_VIDEO, inst, nullptr);
        // 导出 TXT。
        btnExportText_ = CreateWindowExW(0, L"BUTTON", L"导出当前为 TXT",
                                         WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                         0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_EXPORT_TEXT, inst, nullptr);
        // 列数标签。
        lblColumns_ = CreateWindowExW(0, L"STATIC", L"字符列数（10-800，默认 300）：",
                                      WS_CHILD | WS_VISIBLE | SS_LEFT,
                                      0, 0, 10, 10, (HWND)hwnd_, (HMENU)nullptr, inst, nullptr);
        // 列数滑块：范围 10~800，默认 300。
        barColumns_ = CreateWindowExW(0, TRACKBAR_CLASSW, nullptr,
                                      WS_CHILD | WS_VISIBLE | TBS_HORZ | TBS_AUTOTICKS,
                                      0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_COLUMNS_BAR, inst, nullptr);
        // 滑块范围（TBM_SETRANGE 的 lParam 低字是下限、高字是上限）。
        SendMessageW((HWND)barColumns_, TBM_SETRANGE, TRUE, MAKELPARAM(kMinColumns, kMaxColumns));
        // 刻度间隔。
        SendMessageW((HWND)barColumns_, TBM_SETTICFREQ, 50, 0);
        // 初始位置 300。
        SendMessageW((HWND)barColumns_, TBM_SETPOS, TRUE, columns_);
        // 列数数值显示（只读 EDIT）。
        edColumns_ = CreateWindowExW(0, L"EDIT", L"300",
                                     WS_CHILD | WS_VISIBLE | ES_READONLY | ES_CENTER | WS_BORDER,
                                     0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_COLUMNS_EDIT, inst, nullptr);
        // 帧率标签。
        lblFps_ = CreateWindowExW(0, L"STATIC", L"播放帧率（默认 24，范围 1-60）：",
                                  WS_CHILD | WS_VISIBLE | SS_LEFT,
                                  0, 0, 10, 10, (HWND)hwnd_, (HMENU)nullptr, inst, nullptr);
        // 帧率输入框（EDIT）。
        edFps_ = CreateWindowExW(0, L"EDIT", L"24",
                                 WS_CHILD | WS_VISIBLE | ES_NUMBER | ES_CENTER | WS_BORDER,
                                 0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_FPS_EDIT, inst, nullptr);
        // 帧率 Spin（UPDOWN，必须紧贴 EDIT 放右侧）。
        spinFps_ = CreateWindowExW(0, UPDOWN_CLASSW, nullptr,
                                   WS_CHILD | WS_VISIBLE | UDS_SETBUDDYINT | UDS_ALIGNRIGHT
                                   | UDS_ARROWKEYS | UDS_NOTHOUSANDS,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_FPS_SPIN, inst, nullptr);
        // 绑定伙伴控件。
        SendMessageW((HWND)spinFps_, UDM_SETBUDDY, (WPARAM)edFps_, 0);
        // 范围 1~60。
        SendMessageW((HWND)spinFps_, UDM_SETRANGE32, 1, 60);
        // 初始值 24。
        SendMessageW((HWND)spinFps_, UDM_SETPOS32, 0, fps_);
        // 音量标签。
        lblVolume_ = CreateWindowExW(0, L"STATIC", L"音量（默认 50）：",
                                     WS_CHILD | WS_VISIBLE | SS_LEFT,
                                     0, 0, 10, 10, (HWND)hwnd_, (HMENU)nullptr, inst, nullptr);
        // 音量滑块 0~100。
        barVolume_ = CreateWindowExW(0, TRACKBAR_CLASSW, nullptr,
                                     WS_CHILD | WS_VISIBLE | TBS_HORZ | TBS_AUTOTICKS,
                                     0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_VOLUME_BAR, inst, nullptr);
        // 范围 0~100。
        SendMessageW((HWND)barVolume_, TBM_SETRANGE, TRUE, MAKELPARAM(0, 100));
        // 刻度间隔 10。
        SendMessageW((HWND)barVolume_, TBM_SETTICFREQ, 10, 0);
        // 初始音量 50。
        SendMessageW((HWND)barVolume_, TBM_SETPOS, TRUE, volume_);
        // 音量数值显示。
        edVolume_ = CreateWindowExW(0, L"EDIT", L"50",
                                    WS_CHILD | WS_VISIBLE | ES_READONLY | ES_CENTER | WS_BORDER,
                                    0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_VOLUME_EDIT, inst, nullptr);
        // 背景填充复选框（默认勾选）。
        chkFill_ = CreateWindowExW(0, L"BUTTON", L"背景颜色填充",
                                   WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_FILL_CHECK, inst, nullptr);
        // 默认勾选。
        SendMessageW((HWND)chkFill_, BM_SETCHECK, BST_CHECKED, 0);
        // 循环播放复选框。
        chkLoop_ = CreateWindowExW(0, L"BUTTON", L"循环播放",
                                   WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)IDC_LOOP_CHECK, inst, nullptr);
        // 版本说明（多行 STATIC）。
        lblVersion_ = CreateWindowExW(0, L"STATIC", L"",
                                      WS_CHILD | WS_VISIBLE | SS_LEFT,
                                      0, 0, 10, 10, (HWND)hwnd_, (HMENU)nullptr, inst, nullptr);
        // 提示文字。
        lblHint_ = CreateWindowExW(0, L"STATIC",
                                   L"提示：视频可直接拖入窗口；Ctrl+O 打开，空格播放/暂停，"
                                   L"Ctrl+S 保存 PNG，Ctrl+E 导出视频，Ctrl+T 导出 TXT。",
                                   WS_CHILD | WS_VISIBLE | SS_LEFT,
                                   0, 0, 10, 10, (HWND)hwnd_, (HMENU)nullptr, inst, nullptr);
        // 版本说明内容：能力介绍 + 署名。
        {
            // 组装文本（UTF-8 常量转宽字符）。
            std::wstring ver = xuWiden(xuStyleName());
            // 换行。
            ver += L"\r\n";
            // 详细说明（把 \n 换成 \r\n 让 STATIC 正常换行）。
            std::wstring detail = xuWiden(xuStyleDetail());
            // 逐字符替换换行符。
            for (size_t i = 0; i < detail.size(); ++i)
            {
                // 单个 \n 前面补 \r。
                if (detail[i] == L'\n' && (i == 0 || detail[i - 1] != L'\r')) ver += L'\r';
                // 追加字符。
                ver += detail[i];
            }
            // 结尾署名。
            ver += L"\r\n—— 徐某";
            // 写到标签。
            SetWindowTextW((HWND)lblVersion_, ver.c_str());
        }
        // 所有控件统一字体，避免部分控件用系统默认大小字体而显得突兀。
        HWND all[] = {
            (HWND)btnOpen_, (HWND)btnPlay_, (HWND)btnStop_, (HWND)btnSave_,
            (HWND)btnExportVideo_, (HWND)btnExportText_,
            (HWND)lblColumns_, (HWND)barColumns_, (HWND)edColumns_,
            (HWND)lblFps_, (HWND)edFps_, (HWND)spinFps_,
            (HWND)lblVolume_, (HWND)barVolume_, (HWND)edVolume_,
            (HWND)chkFill_, (HWND)chkLoop_, (HWND)lblVersion_, (HWND)lblHint_
        };
        // 逐个设置字体。
        for (HWND h : all) applyFont(h);
        // 记录面板控件列表（整体显隐用）。
        panelCtrls_.assign(all, all + sizeof(all) / sizeof(all[0]));
        // 菜单要在窗口创建后设置。
        buildMenu();
        // 首次布局。
        layout();
        // 同步数值框。
        syncEditors();
    }

    // 布局：画布自适应，面板固定宽度，右侧控件纵向排列。
    void XuMainWindow::layout()
    {
        // 客户区尺寸。
        RECT rc;
        // 取客户区。
        GetClientRect((HWND)hwnd_, &rc);
        // 状态栏先自己调整（StatusBar 会处理 WM_SIZE 把自身放到最底部并返回新高度）。
        SendMessageW((HWND)status_, WM_SIZE, 0, 0);
        // 状态栏实际高度。
        RECT sbr;
        // 取状态栏矩形。
        GetWindowRect((HWND)status_, &sbr);
        // 高度。
        const int statusH = sbr.bottom - sbr.top;
        // 面板可见时预留宽度，否则画布占满。
        const int panelW = panelVisible_ ? kPanelWidth : 0;
        // 画布宽度。
        const int canvasW = std::max(0, int(rc.right) - panelW);
        // 画布高度（扣掉状态栏）。
        const int canvasH = std::max(0, int(rc.bottom) - statusH);
        // 摆放画布。
        MoveWindow((HWND)canvas_, 0, 0, canvasW, canvasH, TRUE);
        // 状态栏两段：左边提示自适应，右边固定 460 像素放尺寸信息。
        int parts[2];
        // 第一段结束位置。
        parts[0] = std::max(120, int(rc.right) - 470);
        // 第二段到最右。
        parts[1] = -1;
        // 设置分段。
        SendMessageW((HWND)status_, SB_SETPARTS, 2, (LPARAM)parts);
        // 面板隐藏时不用摆控件。
        if (!panelVisible_) return;
        // 面板内边距。
        const int pad = 14;
        // 面板起点 X。
        const int px = int(rc.right) - kPanelWidth + pad;
        // 控件宽度。
        const int cw = kPanelWidth - pad * 2;
        // 纵向游标。
        int y = 10;
        // 半宽（两个按钮并排时的宽度）。
        const int halfW = (cw - 8) / 2;
        // 打开视频按钮。
        MoveWindow((HWND)btnOpen_, px, y, cw, 34, TRUE);
        // 下移。
        y += 34 + 8;
        // 播放/暂停（左半）。
        MoveWindow((HWND)btnPlay_, px, y, halfW, 32, TRUE);
        // 停止（右半）。
        MoveWindow((HWND)btnStop_, px + halfW + 8, y, halfW, 32, TRUE);
        // 下移。
        y += 32 + 8;
        // 保存 PNG。
        MoveWindow((HWND)btnSave_, px, y, cw, 32, TRUE);
        // 下移。
        y += 32 + 8;
        // 导出视频。
        MoveWindow((HWND)btnExportVideo_, px, y, cw, 34, TRUE);
        // 下移。
        y += 34 + 8;
        // 导出 TXT。
        MoveWindow((HWND)btnExportText_, px, y, cw, 32, TRUE);
        // 下移。
        y += 32 + 12;
        // 列数标签。
        MoveWindow((HWND)lblColumns_, px, y, cw, 18, TRUE);
        // 下移。
        y += 18;
        // 列数滑块。
        MoveWindow((HWND)barColumns_, px, y, cw, 30, TRUE);
        // 下移。
        y += 30;
        // 列数数值（放在滑块下方，宽度 90）。
        MoveWindow((HWND)edColumns_, px + cw - 90, y, 90, 22, TRUE);
        // 下移。
        y += 22 + 8;
        // 帧率标签。
        MoveWindow((HWND)lblFps_, px, y, cw, 18, TRUE);
        // 下移。
        y += 18;
        // 帧率输入框（UPDOWN 会自动贴到它右边）。
        MoveWindow((HWND)edFps_, px + cw - 90, y, 90, 22, TRUE);
        // Spin 控件需要显式定位（UDS_ALIGNRIGHT 只在创建时依赖父窗口尺寸，这里重新摆一次）。
        MoveWindow((HWND)spinFps_, px + cw - 16, y, 16, 22, TRUE);
        // 下移。
        y += 22 + 8;
        // 音量标签。
        MoveWindow((HWND)lblVolume_, px, y, cw, 18, TRUE);
        // 下移。
        y += 18;
        // 音量滑块。
        MoveWindow((HWND)barVolume_, px, y, cw, 30, TRUE);
        // 下移。
        y += 30;
        // 音量数值。
        MoveWindow((HWND)edVolume_, px + cw - 90, y, 90, 22, TRUE);
        // 下移。
        y += 22 + 8;
        // 背景填充复选框。
        MoveWindow((HWND)chkFill_, px, y, cw, 22, TRUE);
        // 下移。
        y += 22 + 6;
        // 循环播放复选框。
        MoveWindow((HWND)chkLoop_, px, y, cw, 22, TRUE);
        // 下移。
        y += 22 + 10;
        // 版本说明：剩下的高度减去提示区，最少 120。
        const int hintH = 54;
        // 版本区高度。
        int verH = canvasH - y - hintH - 10;
        // 保底高度。
        if (verH < 120) verH = 120;
        // 版本说明。
        MoveWindow((HWND)lblVersion_, px, y, cw, verH, TRUE);
        // 提示文字贴底。
        MoveWindow((HWND)lblHint_, px, canvasH - hintH - 6, cw, hintH, TRUE);
    }

    // 刷新状态栏。
    void XuMainWindow::updateStatus(const std::wstring& tip)
    {
        // 记住提示（窗口尺寸变化重新布局时还要用）。
        tipText_ = tip;
        // 左侧提示。
        SendMessageW((HWND)status_, SB_SETTEXTW, 0, (LPARAM)tipText_.c_str());
        // 当前列数与行数。
        int rows = 0;
        // 图片模式用图片尺寸换算。
        if (imageMode_ && !image_.empty()) rows = xuRowCount(image_.width, image_.height, columns_, kCellW, kCellH);
            // 视频模式用播放引擎算好的行数。
        else if (!imageMode_) rows = playback_.rows();
        // 右下角信息：列×行 · 字符 4×8 px · 输出 W×H · 徐某。
        std::wstring right = std::to_wstring(columns_) + L"×" + std::to_wstring(rows)
            + L" · 字符 4×8 px · 输出 "
            + std::to_wstring(columns_ * kCellW) + L"×"
            + std::to_wstring(rows * kCellH) + L" · 徐某";
        // 写到状态栏第二段。
        SendMessageW((HWND)status_, SB_SETTEXTW, 1, (LPARAM)right.c_str());
    }

    // 打开任意文件。
    void XuMainWindow::openPath(const std::wstring& path)
    {
        // 空路径直接返回。
        if (path.empty()) return;
        // 取小写扩展名。
        const std::wstring ext = xuExtLower(path);
        // 视频走播放路径。
        if (isVideoExt(ext))
        {
            // 打开视频。
            openVideo(path);
            // 完成。
            return;
        }
        // 图片走静态预览。
        if (isImageExt(ext))
        {
            // 打开图片。
            openImage(path);
            // 完成。
            return;
        }
        // 其它扩展名：先尝试当图片读（GDI+ 兜底），失败再试视频。
        XuImage probe;
        // 能读出图片就当图片。
        if (xuLoadImage(path, probe))
        {
            // 关闭播放（切换到图片模式）。
            playback_.close();
            // 记录图片。
            image_ = probe;
            // 标记图片模式。
            imageMode_ = true;
            // 渲染一次。
            renderCurrent();
            // 更新状态栏。
            updateStatus(L"已打开图片：" + xuFileNameOf(path));
            // 完成。
            return;
        }
        // 都失败就提示用户。
        MessageBoxW((HWND)hwnd_,
                    L"无法打开这个文件：\r\n支持的视频：mp4/avi/mkv/mov/wmv/flv/webm 等\r\n"
                    L"支持的图片：bmp/png/jpg/jpeg/gif/webp",
                    L"徐某 ASCII", MB_ICONWARNING | MB_OK);
    }

    // 打开图片。
    void XuMainWindow::openImage(const std::wstring& path)
    {
        // 读图片（失败直接提示）。
        XuImage img;
        // 调用 GDI+ 读取。
        if (!xuLoadImage(path, img))
        {
            // 提示失败原因。
            MessageBoxW((HWND)hwnd_, L"无法读取这张图片（格式不支持或文件已损坏）。",
                        L"徐某 ASCII", MB_ICONERROR | MB_OK);
            // 返回。
            return;
        }
        // 停掉正在播放的视频（同一时间只显示一个媒体）。
        playback_.close();
        // 保存图片。
        image_ = img;
        // 进入图片模式。
        imageMode_ = true;
        // 清掉旧帧序号，防止定时器误判。
        lastSeq_ = 0;
        // 重新渲染。
        renderCurrent();
        // 状态栏提示。
        updateStatus(L"已打开图片：" + xuFileNameOf(path) + L"（"
            + std::to_wstring(img.width) + L"×" + std::to_wstring(img.height) + L"）");
    }

    // 打开视频。
    void XuMainWindow::openVideo(const std::wstring& path)
    {
        // 先探测并打开。
        const MediaInfo info = playback_.open(path, columns_, fps_, volume_);
        // 没有视频流就提示。
        if (info.width <= 0)
        {
            // 错误提示（带探测阶段的英文原因）。
            std::wstring msg = L"无法打开视频：" + xuFileNameOf(path);
            // 追加原因。
            if (!info.error.empty()) msg += L"\r\n原因：" + xuWiden(info.error);
            // 弹窗。
            MessageBoxW((HWND)hwnd_, msg.c_str(), L"徐某 ASCII", MB_ICONERROR | MB_OK);
            // 返回。
            return;
        }
        // 切换到视频模式。
        imageMode_ = false;
        // 清空图片数据。
        image_ = XuImage();
        // 清空旧字符画。
        art_ = XuImage();
        // 重建位图（会删除旧的）。
        rebuildBitmap();
        // 旧帧序号清零。
        lastSeq_ = 0;
        // 循环播放设置跟随复选框。
        playback_.setLoop(SendMessageW((HWND)chkLoop_, BM_GETCHECK, 0, 0) == BST_CHECKED);
        // 从头开始播放。
        playback_.start(0.0);
        // 状态栏提示带分辨率、时长、是否有声音。
        std::wstring tip = L"正在播放：" + xuFileNameOf(path) + L"（"
            + std::to_wstring(info.width) + L"×" + std::to_wstring(info.height)
            + L"，" + xuFormatDouble(info.duration, 1) + L" 秒"
            + (info.hasAudio ? L"，含音频" : L"，无音频") + L"）";
        // 更新状态栏。
        updateStatus(tip);
    }

    // 播放/暂停切换。
    void XuMainWindow::onPlayPause()
    {
        // 图片模式没有“播放”，提示一下即可（不打断用户的预览）。
        if (imageMode_)
        {
            // 状态栏提示。
            updateStatus(L"当前是静态图片，没有可播放的帧；请打开视频");
            // 返回。
            return;
        }
        // 没有打开任何视频。
        if (playback_.path().empty())
        {
            // 直接打开对话框。
            onCommand(IDM_FILE_OPEN, 0);
            // 返回。
            return;
        }
        // 正在播放 → 暂停。
        if (playback_.playing())
        {
            // 记住位置。
            const double pos = playback_.pause();
            // 状态栏提示位置。
            updateStatus(L"已暂停于 " + xuFormatDouble(pos, 2) + L" 秒（空格继续）");
            // 完成。
            return;
        }
        // 已播完则从头开始。
        if (playback_.finished())
        {
            // 从头播。
            playback_.start(0.0);
            // 状态栏。
            updateStatus(L"从头开始播放");
            // 完成。
            return;
        }
        // 暂停状态：从上次位置继续。
        const double pos = playback_.state() == PlayState::Paused ? playback_.position() : 0.0;
        // 启动。
        if (playback_.start(pos))
        {
            // 状态栏提示。
            updateStatus(L"正在播放（空格暂停）");
        }
        else
        {
            // 启动失败提示。
            MessageBoxW((HWND)hwnd_, L"无法启动播放（ffmpeg 可能不可用）。",
                        L"徐某 ASCII", MB_ICONERROR | MB_OK);
        }
    }

    // 停止播放。
    void XuMainWindow::onStop()
    {
        // 图片模式只需清空画面。
        if (imageMode_)
        {
            // 清空字符画。
            art_ = XuImage();
            // 重建位图（画布会回到空状态提示）。
            rebuildBitmap();
            // 重绘画布。
            InvalidateRect((HWND)canvas_, nullptr, FALSE);
            // 状态栏。
            updateStatus(L"已清空画面");
            // 完成。
            return;
        }
        // 停止播放（位置归零）。
        playback_.stop();
        // 清空当前帧显示。
        art_ = XuImage();
        // 重建位图。
        rebuildBitmap();
        // 重绘。
        InvalidateRect((HWND)canvas_, nullptr, FALSE);
        // 状态栏。
        updateStatus(L"已停止播放");
    }

    // 保存当前字符画。
    void XuMainWindow::onSaveImage()
    {
        // 没有画面就没得保存。
        if (art_.empty())
        {
            // 提示。
            MessageBoxW((HWND)hwnd_, L"当前还没有可保存的字符画，请先打开视频或图片。",
                        L"徐某 ASCII", MB_ICONINFORMATION | MB_OK);
            // 返回。
            return;
        }
        // 默认文件名：媒体名 + _ascii.png。
        std::wstring base = imageMode_ ? L"image" : xuFileNameOf(xuStripExt(playback_.path()));
        // 空名字兜底。
        if (base.empty()) base = L"ascii";
        // 默认文件名。
        const std::wstring defaultName = base + L"_ascii.png";
        // 通用对话框结构。
        OPENFILENAMEW ofn;
        // 清零。
        ZeroMemory(&ofn, sizeof(ofn));
        // 结构大小。
        ofn.lStructSize = sizeof(ofn);
        // 属主窗口。
        ofn.hwndOwner = (HWND)hwnd_;
        // 过滤器：PNG 与 JPEG（GDI+ 两种编码器都自带）。
        ofn.lpstrFilter = L"PNG 图片 (*.png)\0*.png\0JPEG 图片 (*.jpg;*.jpeg)\0*.jpg;*.jpeg\0所有文件\0*.*\0\0";
        // 文件名缓冲。
        wchar_t fileBuf[1024];
        // 手工复制默认文件名（不用 MSVC 专有的 wcscpy_s，保证 MinGW/VS 都能编）。
        {
            // 逐字符复制，保证越界安全。
            size_t i = 0;
            // 复制到缓冲上限。
            for (; i < 1023 && i < defaultName.size(); ++i) fileBuf[i] = defaultName[i];
            // 结尾 0。
            fileBuf[i] = L'\0';
        }
        // 指定缓冲。
        ofn.lpstrFile = fileBuf;
        // 缓冲大小。
        ofn.nMaxFile = 1024;
        // 默认扩展名。
        ofn.lpstrDefExt = L"png";
        // 必须选择已存在目录、覆盖时询问。
        ofn.Flags = OFN_PATHMUSTEXIST | OFN_OVERWRITEPROMPT | OFN_EXPLORER;
        // 弹保存对话框。
        if (!GetSaveFileNameW(&ofn)) return;
        // 保存（按扩展名决定 PNG/JPEG）。
        if (xuSaveImage(art_, fileBuf))
        {
            // 状态栏提示成功。
            updateStatus(std::wstring(L"已保存字符画：") + fileBuf);
        }
        else
        {
            // 失败提示。
            MessageBoxW((HWND)hwnd_, L"保存失败：目录不可写或磁盘空间不足。",
                        L"徐某 ASCII", MB_ICONERROR | MB_OK);
        }
    }

    // 导出 TXT。
    void XuMainWindow::onExportText()
    {
        // 生成当前画面的文本字符画。
        std::string text;
        // 图片模式直接用原图。
        if (imageMode_ && !image_.empty())
        {
            // 按当前列数生成。
            text = xuTextArt(image_, columns_, kCellW, kCellH);
        }
        else
        {
            // 视频模式取最新一帧网格。
            std::vector<unsigned char> grid;
            // 列数/行数/序号。
            int c = 0, r = 0;
            // 序号变量。
            unsigned long long seq = 0;
            // 拉取最新帧。
            if (playback_.fetchLatest(grid, c, r, seq) && !grid.empty())
            {
                // 网格直接转文本，避免二次缩放。
                text = xuTextArtGrid(grid.data(), c, r);
            }
        }
        // 没有内容就提示。
        if (text.empty())
        {
            // 提示。
            MessageBoxW((HWND)hwnd_, L"当前还没有可导出的画面，请先打开视频或图片。",
                        L"徐某 ASCII", MB_ICONINFORMATION | MB_OK);
            // 返回。
            return;
        }
        // 默认文件名。
        std::wstring base = imageMode_ ? L"image" : xuFileNameOf(xuStripExt(playback_.path()));
        // 空名兜底。
        if (base.empty()) base = L"ascii";
        // 默认名。
        const std::wstring defaultName = base + L"_ascii.txt";
        // 保存对话框。
        OPENFILENAMEW ofn;
        // 清零。
        ZeroMemory(&ofn, sizeof(ofn));
        // 结构大小。
        ofn.lStructSize = sizeof(ofn);
        // 属主。
        ofn.hwndOwner = (HWND)hwnd_;
        // 过滤器。
        ofn.lpstrFilter = L"文本文件 (*.txt)\0*.txt\0所有文件\0*.*\0\0";
        // 文件名缓冲。
        wchar_t fileBuf[1024];
        // 手工复制默认名。
        {
            // 下标。
            size_t i = 0;
            // 逐字符复制。
            for (; i < 1023 && i < defaultName.size(); ++i) fileBuf[i] = defaultName[i];
            // 结尾 0。
            fileBuf[i] = L'\0';
        }
        // 指定缓冲。
        ofn.lpstrFile = fileBuf;
        // 缓冲大小。
        ofn.nMaxFile = 1024;
        // 默认扩展名。
        ofn.lpstrDefExt = L"txt";
        // 目录必须存在、覆盖询问。
        ofn.Flags = OFN_PATHMUSTEXIST | OFN_OVERWRITEPROMPT | OFN_EXPLORER;
        // 弹对话框。
        if (!GetSaveFileNameW(&ofn)) return;
        // 写文件（UTF-8）。
        if (writeTextFileUtf8(fileBuf, text))
        {
            // 状态栏提示（带上字符数）。
            updateStatus(std::wstring(L"已导出 TXT：") + fileBuf + L"（"
                + std::to_wstring(text.size()) + L" 字符）");
        }
        else
        {
            // 失败提示。
            MessageBoxW((HWND)hwnd_, L"写入 TXT 失败：目录不可写或磁盘空间不足。",
                        L"徐某 ASCII", MB_ICONERROR | MB_OK);
        }
    }

    // 打开导出视频对话框。
    void XuMainWindow::onExportVideo()
    {
        // 必须已经打开视频。
        if (imageMode_ || playback_.path().empty())
        {
            // 提示。
            MessageBoxW((HWND)hwnd_, L"请先打开一个视频再导出字符视频（图片只能保存 PNG 或导出 TXT）。",
                        L"徐某 ASCII", MB_ICONINFORMATION | MB_OK);
            // 返回。
            return;
        }
        // 弹出模态对话框（内部自带消息循环，返回时导出已结束或已取消）。
        XuExportDialog::show(hInst_, hwnd_, playback_.path(), columns_, fps_, fill_);
        // 对话框关闭后刷新状态栏（用户可能在对话框里改了 ffmpeg 路径）。
        updateStatus(L"导出对话框已关闭");
    }

    // 关于对话框。
    void XuMainWindow::onAbout()
    {
        // 正文：名称 + 版本 + 说明 + 署名。
        std::wstring text = L"徐某 ASCII 字符视频播放器\r\n";
        // 版本名。
        text += xuWiden(xuStyleName()) + L"\r\n\r\n";
        // 详细说明（\n 转 \r\n）。
        std::wstring detail = xuWiden(xuStyleDetail());
        // 逐字符转换换行。
        for (size_t i = 0; i < detail.size(); ++i)
        {
            // 单个 \n 前补 \r。
            if (detail[i] == L'\n' && (i == 0 || detail[i - 1] != L'\r')) text += L'\r';
            // 追加。
            text += detail[i];
        }
        // 技术信息与署名。
        text += L"\r\n\r\n技术路线：C++17 + Win32 API（原生控件），GDI+ 编解码图片，"
            L"静态链接零 DLL 依赖，ffmpeg/ffprobe/ffplay 随程序分发。\r\n"
            L"作者：徐某";
        // 弹消息框（标题栏也署名）。
        MessageBoxW((HWND)hwnd_, text.c_str(), L"关于 - 徐某 ASCII 字符视频播放器 - 徐某",
                    MB_ICONINFORMATION | MB_OK);
    }

    // 视图菜单：控制面板显隐。
    void XuMainWindow::togglePanel()
    {
        // 取反。
        panelVisible_ = !panelVisible_;
        // 逐个控件显示/隐藏。
        for (void* p : panelCtrls_)
        {
            // 按状态显示或隐藏。
            ShowWindow((HWND)p, panelVisible_ ? SW_SHOW : SW_HIDE);
        }
        // 更新菜单勾选状态。
        CheckMenuItem((HMENU)menu_, IDM_VIEW_PANEL, MF_BYCOMMAND | (panelVisible_ ? MF_CHECKED : MF_UNCHECKED));
        // 重新布局（画布会占满整个宽度）。
        layout();
        // 重绘画布（尺寸变了）。
        InvalidateRect((HWND)canvas_, nullptr, TRUE);
    }

    // 重新渲染当前字符画。
    void XuMainWindow::renderCurrent()
    {
        // 图片模式：直接按当前列数与填充设置渲染。
        if (imageMode_)
        {
            // 空图不渲染。
            if (image_.empty()) return;
            // 渲染（双线性缩放 + 图集查表）。
            art_ = xuRender(image_, columns_, kCellW, kCellH, fill_);
        }
        else
        {
            // 视频模式：取最新网格帧。
            std::vector<unsigned char> grid;
            // 列数、行数、序号。
            int c = 0, r = 0;
            // 序号。
            unsigned long long seq = 0;
            // 没有新帧就不重绘（省 CPU）。
            if (!playback_.fetchLatest(grid, c, r, seq)) return;
            // 同一帧不重复渲染。
            if (seq == lastSeq_ && !art_.empty()) return;
            // 记住序号。
            lastSeq_ = seq;
            // 网格转字符画（背景填充开关可以实时切换，不需要重启解码）。
            art_ = xuRenderGrid(grid.data(), c, r, kCellW, kCellH, fill_);
        }
        // 更新位图缓存。
        rebuildBitmap();
        // 请求重绘画布。
        InvalidateRect((HWND)canvas_, nullptr, FALSE);
    }

    // 把 art_ 转成 HBITMAP。
    void XuMainWindow::rebuildBitmap()
    {
        // 旧位图先释放，避免 GDI 对象泄漏。
        if (bitmap_)
        {
            // 删除。
            DeleteObject((HBITMAP)bitmap_);
            // 置空。
            bitmap_ = nullptr;
        }
        // 空图无需位图。
        if (art_.empty()) return;
        // 位图信息：24 位 DIB，高度取负表示自上而下存储（与我们的行顺序一致）。
        BITMAPINFO bi;
        // 清零。
        ZeroMemory(&bi, sizeof(bi));
        // 结构大小。
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        // 宽。
        bi.bmiHeader.biWidth = art_.width;
        // 高（负数 = 顶朝下）。
        bi.bmiHeader.biHeight = -art_.height;
        // 平面数固定 1。
        bi.bmiHeader.biPlanes = 1;
        // 每像素 24 位。
        bi.bmiHeader.biBitCount = 24;
        // 不压缩。
        bi.bmiHeader.biCompression = BI_RGB;
        // 像素指针。
        void* bits = nullptr;
        // 创建 DIB 段（可由 GDI 直接绘制）。
        HBITMAP bmp = CreateDIBSection(nullptr, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
        // 创建失败就放弃（画布会显示空状态）。
        if (!bmp || !bits) return;
        // DIB 每行按 4 字节对齐，必须逐行拷贝。
        const size_t srcStride = size_t(art_.width) * 3;
        // 目标行步长（4 字节对齐）。
        const size_t dstStride = ((srcStride + 3) / 4) * 4;
        // 逐行复制。
        for (int y = 0; y < art_.height; ++y)
        {
            // 目标行地址。
            unsigned char* dst = reinterpret_cast<unsigned char*>(bits) + size_t(y) * dstStride;
            // 源行地址。
            const unsigned char* src = art_.rgb.data() + size_t(y) * srcStride;
            // 拷贝一行有效像素。
            memcpy(dst, src, srcStride);
        }
        // 保存句柄。
        bitmap_ = bmp;
    }

    // 画布绘制。
    void XuMainWindow::paintCanvas(void* hdcV)
    {
        // 转成 HDC。
        HDC hdc = (HDC)hdcV;
        // 画布客户区。
        RECT rc;
        // 取尺寸。
        GetClientRect((HWND)canvas_, &rc);
        // 宽高。
        const int cw = rc.right - rc.left;
        // 高。
        const int chh = rc.bottom - rc.top;
        // 先铺满黑色（空状态与留白都是黑的，符合原版观感）。
        FillRect(hdc, &rc, (HBRUSH)GetStockObject(BLACK_BRUSH));
        // 没有画面时显示空状态提示。
        if (!bitmap_)
        {
            // 提示文字（两行，说明支持格式）。
            const wchar_t* line1 = L"把视频 / 图片拖到这里，或点击右侧“打开视频”";
            // 第二行。
            const wchar_t* line2 = L"视频：mp4 avi mkv mov wmv flv webm　图片：bmp png jpg jpeg gif webp";
            // 文字颜色：中灰，在黑底上不刺眼。
            SetTextColor(hdc, RGB(150, 150, 150));
            // 透明背景。
            SetBkMode(hdc, TRANSPARENT);
            // 用系统消息字体。
            HGDIOBJ oldFont = SelectObject(hdc, uiFont());
            // 第一行居中。
            RECT r1 = rc;
            // 垂直居中偏上。
            r1.top = chh / 2 - 26;
            // 高度给够。
            r1.bottom = r1.top + 26;
            // 单行居中绘制。
            DrawTextW(hdc, line1, -1, &r1, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
            // 第二行。
            RECT r2 = rc;
            // 紧接第一行。
            r2.top = chh / 2 + 2;
            // 高度。
            r2.bottom = r2.top + 24;
            // 灰色小字提示。
            SetTextColor(hdc, RGB(110, 110, 110));
            // 绘制。
            DrawTextW(hdc, line2, -1, &r2, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
            // 恢复字体。
            SelectObject(hdc, oldFont);
            // 结束。
            return;
        }
        // 取位图尺寸。
        BITMAP bm;
        // 查询。
        GetObjectW((HBITMAP)bitmap_, sizeof(bm), &bm);
        // 位图宽高为 0 时直接返回。
        if (bm.bmWidth <= 0 || bm.bmHeight <= 0) return;
        // 等比最大填充：取宽高缩放比例中较小的那个。
        const double sx = double(cw) / double(bm.bmWidth);
        // 高度比例。
        const double sy = double(chh) / double(bm.bmHeight);
        // 取较小者，保证完整显示且不变形。
        const double s = (sx < sy) ? sx : sy;
        // 目标宽。
        const int dw = std::max(1, int(bm.bmWidth * s));
        // 目标高。
        const int dh = std::max(1, int(bm.bmHeight * s));
        // 居中 X。
        const int dx = (cw - dw) / 2;
        // 居中 Y。
        const int dy = (chh - dh) / 2;
        // 内存 DC。
        HDC mem = CreateCompatibleDC(hdc);
        // 选入位图。
        HGDIOBJ oldBmp = SelectObject(mem, (HBITMAP)bitmap_);
        // HALFTONE 让缩放平滑（字符画本身很小，放大后靠它才不锯齿）。
        SetStretchBltMode(hdc, HALFTONE);
        // 复位画刷原点，HALFTONE 模式下必须，否则会出现条纹。
        SetBrushOrgEx(hdc, 0, 0, nullptr);
        // 拉伸绘制。
        StretchBlt(hdc, dx, dy, dw, dh, mem, 0, 0, bm.bmWidth, bm.bmHeight, SRCCOPY);
        // 恢复内存 DC。
        SelectObject(mem, oldBmp);
        // 删除内存 DC。
        DeleteDC(mem);
    }

    // 定时器处理。
    void XuMainWindow::onTimer()
    {
        // 截图模式：等约 1.5 秒让界面画完再抓图。
        if (!snapshotPath_.empty())
        {
            // 计数。
            ++snapshotTicks_;
            // 达到阈值就截图。
            if (snapshotTicks_ == kSnapshotTicks) takeSnapshot();
            // 截图模式不需要拉帧以外的其它处理。
            if (imageMode_) return;
        }
        // 视频模式：把最新帧渲染出来。
        if (!imageMode_ && !playback_.path().empty())
        {
            // 拉取并渲染（内部会判断有没有新帧）。
            renderCurrent();
            // 播放结束后给出提示并处理循环。
            if (playback_.finished())
            {
                // 是否勾选了循环播放。
                const bool loop = SendMessageW((HWND)chkLoop_, BM_GETCHECK, 0, 0) == BST_CHECKED;
                // 循环：重启播放。
                if (loop)
                {
                    // 从头再播。
                    playback_.start(0.0);
                    // 状态栏提示。
                    updateStatus(L"循环播放中（已从头开始）");
                }
                else
                {
                    // 不循环：只是提示一次（靠 finished 标志去重）。
                    updateStatus(L"播放结束（空格或点“播放”可重播）");
                }
            }
        }
    }

    // 滑块消息。
    void XuMainWindow::onHScroll(int id, int code)
    {
        // 只有拖动/点击滑块才处理。
        if (code != TB_THUMBTRACK && code != TB_THUMBPOSITION && code != TB_LINEUP
            && code != TB_LINEDOWN && code != TB_PAGEUP && code != TB_PAGEDOWN
            && code != TB_TOP && code != TB_BOTTOM && code != TB_ENDTRACK)
        {
            // 其它通知忽略。
            return;
        }
        // 列数滑块。
        if (id == IDC_COLUMNS_BAR)
        {
            // 取当前位置。
            const int v = int(SendMessageW((HWND)barColumns_, TBM_GETPOS, 0, 0));
            // 应用列数。
            setColumns(v, true);
            // 完成。
            return;
        }
        // 音量滑块。
        if (id == IDC_VOLUME_BAR)
        {
            // 取当前位置。
            const int v = int(SendMessageW((HWND)barVolume_, TBM_GETPOS, 0, 0));
            // 应用音量。
            setVolume(v, true);
            // 完成。
            return;
        }
    }

    // 设置列数。
    void XuMainWindow::setColumns(int columns, bool fromUi)
    {
        // 限制范围。
        columns_ = std::clamp(columns, kMinColumns, kMaxColumns);
        // 从界面来的需要回写滑块位置（代码调用时不要动，避免拖动跳动）。
        if (fromUi)
        {
            // 只有值变了才回写，减少消息。
            if (int(SendMessageW((HWND)barColumns_, TBM_GETPOS, 0, 0)) != columns_)
            {
                // 回写位置。
                SendMessageW((HWND)barColumns_, TBM_SETPOS, TRUE, columns_);
            }
        }
        // 同步数值框。
        syncEditors();
        // 视频模式且正在播放：解码时的缩放尺寸变了，必须重启解码。
        if (!imageMode_ && playback_.playing())
        {
            // 记住当前位置。
            const double pos = playback_.pause();
            // 更新引擎参数。
            playback_.setColumns(columns_);
            // 帧率一并同步。
            playback_.setFps(fps_);
            // 从原位置继续。
            playback_.start(pos);
        }
        else if (!imageMode_)
        {
            // 没在播放也要同步，下次播放才用新列数。
            playback_.setColumns(columns_);
        }
        // 图片模式：按新列数重渲染。
        if (imageMode_) renderCurrent();
        // 刷新状态栏右侧信息。
        updateStatus(tipText_);
    }

    // 设置帧率。
    void XuMainWindow::setFps(int fps, bool fromUi)
    {
        // 限制 1~60。
        fps_ = std::clamp(fps, 1, 60);
        // 回写输入框。
        if (fromUi) syncEditors();
        // 播放中改帧率也要重启解码（抽帧参数变了）。
        if (!imageMode_ && playback_.playing())
        {
            // 记住位置。
            const double pos = playback_.pause();
            // 更新参数。
            playback_.setFps(fps_);
            // 继续播放。
            playback_.start(pos);
        }
        else if (!imageMode_)
        {
            // 同步到引擎。
            playback_.setFps(fps_);
        }
        // 状态栏提示。
        updateStatus(tipText_);
    }

    // 设置音量。
    void XuMainWindow::setVolume(int volume, bool fromUi)
    {
        // 限制 0~100。
        volume_ = std::clamp(volume, 0, 100);
        // 回写滑块与数值框。
        if (fromUi)
        {
            // 滑块位置同步。
            if (int(SendMessageW((HWND)barVolume_, TBM_GETPOS, 0, 0)) != volume_)
            {
                // 设置位置。
                SendMessageW((HWND)barVolume_, TBM_SETPOS, TRUE, volume_);
            }
            // 数值框同步。
            syncEditors();
        }
        // 传给播放引擎（播放中会实时重启 ffplay 生效）。
        playback_.setVolume(volume_);
        // 状态栏提示。
        updateStatus(tipText_);
    }

    // 同步数值输入框。
    void XuMainWindow::syncEditors()
    {
        // 重入保护：SetWindowText 会触发 EN_CHANGE，避免无限递归。
        if (syncing_) return;
        // 置标志。
        syncing_ = true;
        // 列数。
        SetWindowTextW((HWND)edColumns_, std::to_wstring(columns_).c_str());
        // 音量。
        SetWindowTextW((HWND)edVolume_, std::to_wstring(volume_).c_str());
        // 帧率（用户正在输入时不要覆盖，交给 EN_CHANGE 自己维护）。
        const std::wstring fpsText = getText((HWND)edFps_);
        // 与当前值不同才写回。
        if (fpsText != std::to_wstring(fps_))
        {
            // 写回帧率。
            SetWindowTextW((HWND)edFps_, std::to_wstring(fps_).c_str());
        }
        // 清标志。
        syncing_ = false;
    }

    // 截图：抓主窗口并保存 PNG。
    void XuMainWindow::takeSnapshot()
    {
        // 主窗口矩形（含标题栏与边框）。
        RECT wr;
        // 取窗口矩形。
        GetWindowRect((HWND)hwnd_, &wr);
        // 宽。
        const int w = wr.right - wr.left;
        // 高。
        const int h = wr.bottom - wr.top;
        // 窗口 DC。
        HDC wdc = GetWindowDC((HWND)hwnd_);
        // 内存 DC。
        HDC mdc = CreateCompatibleDC(wdc);
        // 兼容位图。
        HBITMAP bmp = CreateCompatibleBitmap(wdc, w, h);
        // 选入。
        HGDIOBJ oldBmp = SelectObject(mdc, bmp);
        // PrintWindow 抓的是窗口自身内容（即使被其它窗口遮挡也能抓对）。
        if (!PrintWindow((HWND)hwnd_, mdc, 2 /* PW_RENDERFULLCONTENT */))
        {
            // 退化方案：直接从窗口 DC 复制。
            BitBlt(mdc, 0, 0, w, h, wdc, 0, 0, SRCCOPY);
        }
        // 准备取像素：24 位 DIB。
        // 注意：GetDIBits 对正数高度总是按“自下而上”返回（即使 bitCount 相同），
        // 所以这里用正高度取，再自己上下翻转，才能得到正常的正立截图。
        BITMAPINFO bi;
        // 清零。
        ZeroMemory(&bi, sizeof(bi));
        // 结构大小。
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        // 宽。
        bi.bmiHeader.biWidth = w;
        // 正高度 = 自下而上存储。
        bi.bmiHeader.biHeight = h;
        // 平面数。
        bi.bmiHeader.biPlanes = 1;
        // 24 位。
        bi.bmiHeader.biBitCount = 24;
        // 不压缩。
        bi.bmiHeader.biCompression = BI_RGB;
        // 输出图。
        XuImage shot;
        // 记录尺寸。
        shot.width = w;
        // 高。
        shot.height = h;
        // DIB 行步长（4 字节对齐）。
        const size_t stride = ((size_t(w) * 3 + 3) / 4) * 4;
        // 分配缓冲。
        shot.rgb.assign(size_t(w) * size_t(h) * 3, 0);
        // 逐行取像素，并按 (h-1-y) 写入，实现上下翻转。
        for (int y = 0; y < h; ++y)
        {
            // 临时行缓冲。
            std::vector<unsigned char> row(stride);
            // 取一行（y = 0 是图像最下面一行）。
            if (GetDIBits(mdc, bmp, UINT(y), 1, row.data(), &bi, DIB_RGB_COLORS) == 0) break;
            // 拷到目标紧凑缓冲的对称行。
            memcpy(shot.rgb.data() + size_t(h - 1 - y) * size_t(w) * 3, row.data(), size_t(w) * 3);
        }
        // 恢复并释放 GDI 对象。
        SelectObject(mdc, oldBmp);
        // 删位图。
        DeleteObject(bmp);
        // 删内存 DC。
        DeleteDC(mdc);
        // 释放窗口 DC。
        ReleaseDC((HWND)hwnd_, wdc);
        // 保存 PNG。
        if (xuSaveImage(shot, snapshotPath_))
        {
            // 命令行模式下也能看到结果（stdout 可能不可用，这里只尽力输出）。
            printf("snapshot %s %dx%d\n", xuNarrow(snapshotPath_).c_str(), w, h);
        }
        // 退出程序。
        PostMessageW((HWND)hwnd_, WM_CLOSE, 0, 0);
    }

    // 命令分派。
    void XuMainWindow::onCommand(int id, int code)
    {
        // 按钮/菜单：只处理“点击”和“改变”两种通知。
        switch (id)
        {
        case IDC_OPEN: // 打开视频
        case IDM_FILE_OPEN: // 菜单：打开
            // 弹打开对话框并打开选中的文件。
            {
                // 通用对话框结构。
                OPENFILENAMEW ofn;
                // 清零。
                ZeroMemory(&ofn, sizeof(ofn));
                // 结构大小。
                ofn.lStructSize = sizeof(ofn);
                // 属主。
                ofn.hwndOwner = (HWND)hwnd_;
                // 过滤器：视频 + 图片 + 所有文件。
                ofn.lpstrFilter =
                    L"媒体文件\0*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.ts;*.mpg;*.mpeg;*.3gp;*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp\0"
                    L"视频文件\0*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v\0"
                    L"图片文件\0*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp\0"
                    L"所有文件\0*.*\0\0";
                // 文件名缓冲。
                wchar_t fileBuf[1024];
                // 初始为空。
                fileBuf[0] = L'\0';
                // 指定缓冲。
                ofn.lpstrFile = fileBuf;
                // 缓冲大小。
                ofn.nMaxFile = 1024;
                // 必须选已存在文件。
                ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_EXPLORER;
                // 弹对话框。
                if (GetOpenFileNameW(&ofn)) openPath(fileBuf);
            }
            // 完成。
            return;
        case IDC_PLAY: // 播放/暂停按钮
        case IDM_PLAY_TOGGLE: // 菜单/空格
            // 切换播放状态。
            onPlayPause();
            // 完成。
            return;
        case IDC_STOP: // 停止按钮
        case IDM_PLAY_STOP: // 菜单停止
            // 停止。
            onStop();
            // 完成。
            return;
        case IDC_SAVE: // 保存按钮
        case IDM_FILE_SAVE: // 菜单保存
            // 保存图片。
            onSaveImage();
            // 完成。
            return;
        case IDC_EXPORT_VIDEO: // 导出视频按钮
        case IDM_FILE_EXPORT_VIDEO: // 菜单导出视频
            // 弹导出对话框。
            onExportVideo();
            // 完成。
            return;
        case IDC_EXPORT_TEXT: // 导出 TXT 按钮
        case IDM_FILE_EXPORT_TEXT: // 菜单导出 TXT
            // 导出文本。
            onExportText();
            // 完成。
            return;
        case IDM_FILE_EXIT: // 退出
            // 关窗口（走正常销毁流程，确保子进程被回收）。
            PostMessageW((HWND)hwnd_, WM_CLOSE, 0, 0);
            // 完成。
            return;
        case IDM_VIEW_PANEL: // 面板显隐
            // 切换。
            togglePanel();
            // 完成。
            return;
        case IDM_HELP_ABOUT: // 关于
            // 弹关于框。
            onAbout();
            // 完成。
            return;
        case IDC_FPS_EDIT: // 帧率输入框内容变化
            // 只处理 EN_CHANGE。
            if (code == EN_CHANGE && !syncing_)
            {
                // 读文本转整数。
                const int v = _wtoi(getText((HWND)edFps_).c_str());
                // 合法范围才应用（输入过程中可能为空）。
                if (v >= 1 && v <= 60) setFps(v, false);
            }
            // 完成。
            return;
        case IDC_FILL_CHECK: // 背景填充复选框
            // 读勾选状态。
            fill_ = (SendMessageW((HWND)chkFill_, BM_GETCHECK, 0, 0) == BST_CHECKED);
            // 重新渲染（不用重启解码，切换是实时的）。
            if (imageMode_) renderCurrent();
                // 视频模式清掉序号，让下一帧强制重绘。
            else if (!art_.empty())
            {
                // 用最新一帧重画。
                lastSeq_ = 0;
                // 立即渲染。
                renderCurrent();
            }
            // 状态栏提示。
            updateStatus(fill_ ? L"已开启背景颜色填充" : L"已关闭背景填充（纯黑底 + 彩色笔画）");
            // 完成。
            return;
        case IDC_LOOP_CHECK: // 循环播放复选框
            // 传给播放引擎（下一轮 start 生效）。
            playback_.setLoop(SendMessageW((HWND)chkLoop_, BM_GETCHECK, 0, 0) == BST_CHECKED);
            // 状态栏提示。
            updateStatus(playback_.finished() ? L"循环设置已更新" : L"循环播放设置已更新");
            // 完成。
            return;
        default:
            // 其它命令忽略。
            break;
        }
        // 未处理的命令。
        (void)code;
    }

    // 拖入文件。
    void XuMainWindow::onDropFiles(void* hdrop)
    {
        // 转成 HDROP。
        HDROP drop = (HDROP)hdrop;
        // 取第一个文件名的长度。
        const UINT len = DragQueryFileW(drop, 0, nullptr, 0);
        // 没有文件就返回。
        if (len == 0 || len > 1023)
        {
            // 释放拖放结构。
            DragFinish(drop);
            // 完成。
            return;
        }
        // 文件名缓冲。
        wchar_t path[1024];
        // 取第一个文件（一次只打开一个）。
        DragQueryFileW(drop, 0, path, 1024);
        // 释放拖放结构。
        DragFinish(drop);
        // 打开文件。
        openPath(path);
    }

    // 消息处理总入口。
    bool XuMainWindow::handleMessage(void* hwnd, unsigned int msg, unsigned long long wParam,
                                     long long lParam, long long& result)
    {
        // 统一转换句柄。
        HWND h = (HWND)hwnd;
        // 结果默认 0。
        result = 0;
        // 按消息处理。
        switch (msg)
        {
        case WM_CREATE:
            // 保存主窗口句柄（此时才真正可用）。
            hwnd_ = h;
            // 创建所有子窗口。
            createChildren();
            // 已处理。
            return true;
        case WM_SIZE:
            // 窗口尺寸变化时重新布局。
            layout();
            // 刷新状态栏右段（输出尺寸可能没变，但分段位置变了）。
            updateStatus(tipText_);
            // 已处理。
            return true;
        case WM_COMMAND:
            // 低字是控件/菜单 ID，高字是通知码。
            onCommand(int(LOWORD(wParam)), int(HIWORD(wParam)));
            // 已处理。
            return true;
        case WM_HSCROLL:
            // 滑块通知：lParam 就是滑块句柄，用它取控件 ID。
            onHScroll(GetDlgCtrlID((HWND)lParam), int(LOWORD(wParam)));
            // 已处理。
            return true;
        case WM_TIMER:
            // 只处理自己的定时器。
            if (wParam == kTickTimer) onTimer();
            // 已处理。
            return true;
        case WM_DROPFILES:
            // 拖放文件。
            onDropFiles((void*)wParam);
            // 已处理。
            return true;
        case WM_CTLCOLORSTATIC:
            // STATIC 控件背景跟随面板灰色，文字透明，避免白底突兀。
            SetBkMode((HDC)wParam, TRANSPARENT);
            // 返回灰刷。
            result = (long long)GetSysColorBrush(COLOR_BTNFACE);
            // 已处理。
            return true;
        case WM_GETMINMAXINFO:
            {
                // 限制最小尺寸，保证右侧面板控件不被压没。
                MINMAXINFO* mmi = reinterpret_cast<MINMAXINFO*>(lParam);
                // 最小宽。
                mmi->ptMinTrackSize.x = 900;
                // 最小高。
                mmi->ptMinTrackSize.y = 640;
                // 已处理。
                return true;
            }
        case WM_CLOSE:
            // 先停播（回收 ffmpeg/ffplay 子进程），再销毁窗口。
            playback_.close();
            // 销毁窗口。
            DestroyWindow(h);
            // 已处理。
            return true;
        case WM_DESTROY:
            // 停掉定时器。
            KillTimer(h, kTickTimer);
            // 关闭 GDI+（图片编解码用）。
            xuGdiplusShutdown();
            // 退出消息循环。
            PostQuitMessage(0);
            // 已处理。
            return true;
        default:
            // 其它交给默认处理。
            break;
        }
        // 未处理。
        return false;
    }
} // namespace xu