/* ============================================================================
 * XuExportDialog.cpp —— 徐某 Win32 版导出对话框实现
 *
 * 界面全部用原生控件：
 *   COMBOBOX（编码/封装/质量/GPU）、EDIT + UPDOWN（帧率）、EDIT（列数/输出路径）、
 *   CHECKBOX（音频/背景填充）、PROGRESS（进度）、BUTTON（浏览/定位/开始/取消）。
 *
 * 线程模型：
 *   界面线程 ──创建──> 导出线程（xuExportVideo）
 *      ↑                    │
 *      └── PostMessage(WM_APP+1 进度 / WM_APP+2 完成) ──┘
 *   导出线程绝不直接调用任何窗口 API 改控件（Win32 的控件不是线程安全的）。
 * ==========================================================================*/
#include "XuExportDialog.h"
#include "XuMainWindow.h"          // 复用控件 ID 风格（这里只用自己的一套）

#include "../Engine/XuAsciiEngine.h"
#include "../Export/XuExport.h"
#include "../Media/XuFfmpeg.h"
#include "../Media/XuUtil.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>
#include <commdlg.h>

#include <algorithm>       // std::clamp
#include <atomic>
#include <cstdlib>
#include <vector>

namespace xu
{
    namespace
    {
        // 对话框窗口类名。
        const wchar_t* kDlgClass = L"XuMouAsciiExportDialog";

        // 自定义消息：导出进度（lParam 是 heap 上的 ProgressMsg）。
        const UINT WM_XU_PROGRESS = WM_APP + 1;
        // 自定义消息：导出完成（lParam 是 heap 上的 DoneMsg）。
        const UINT WM_XU_DONE = WM_APP + 2;

        // 对话框内的控件 ID（与主窗口的 ID 空间独立，因为窗口不同）。
        enum DlgId
        {
            IDD_OUT = 3001, // 输出路径
            IDD_BROWSE, // 浏览
            IDD_CODEC, // 编码格式
            IDD_CONTAINER, // 封装格式
            IDD_FPS, // 帧率输入
            IDD_FPS_SPIN, // 帧率 Spin
            IDD_COLUMNS, // 列数
            IDD_QUALITY, // 质量
            IDD_GPU, // GPU 加速
            IDD_AUDIO, // 保留音频
            IDD_FILL, // 背景填充
            IDD_LOCATE, // 定位 ffmpeg
            IDD_START, // 开始导出
            IDD_CANCEL, // 取消 / 关闭
            IDD_PROGRESS, // 进度条
            IDD_STATUS, // 状态文字
            IDD_SRCINFO, // 源信息
            IDD_FFMPEG, // ffmpeg 状态
            IDD_OUTINFO // 输出信息
        };

        /* 进度消息（堆上分配，主线程处理完负责 delete）。 */
        struct ProgressMsg
        {
            long long cur = 0; // 已写帧
            long long total = 0; // 期望帧
            std::wstring text; // 状态文字
        };

        /* 完成消息。 */
        struct DoneMsg
        {
            ExportStatus status = ExportStatus::Failed; // 结局
            ExportResult result; // 成功时的结果
            std::wstring error; // 失败原因
        };

        /* 取系统消息字体（与主窗口同款，保证观感一致）。 */
        HFONT dlgFont()
        {
            // 静态缓存。
            static HFONT font = nullptr;
            // 首次创建。
            if (!font)
            {
                // 非客户区度量。
                NONCLIENTMETRICSW ncm;
                // 结构大小。
                ncm.cbSize = sizeof(ncm);
                // 取系统参数。
                SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0);
                // 创建字体。
                font = CreateFontIndirectW(&ncm.lfMessageFont);
            }
            // 返回字体。
            return font;
        }

        /* 对话框实现类。 */
        class ExportDlgImpl
        {
        public:
            // 构造。
            ExportDlgImpl() = default;
            // 析构：确保线程已结束。
            ~ExportDlgImpl();

            // 创建窗口并跑模态循环。
            void run(void* hInstance, void* parent, const std::wstring& inputPath,
                     int columns, int fps, bool fill);

            // 窗口过程转发。
            bool onMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, LRESULT& result);

        private:
            // 注册窗口类。
            static bool registerClass(void* hInstance);
            // 静态窗口过程。
            static LRESULT CALLBACK wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
            // 创建所有子控件。
            void createChildren();
            // 初始化下拉框内容与默认值。
            void initValues();
            // 刷新 ffmpeg 状态文字。
            void refreshFfmpegLabel();
            // 刷新“输出预计尺寸”文字。
            void refreshOutputInfo();
            // 处理命令。
            void onCommand(int id, int code);
            // 开始导出。
            void startExport();
            // 浏览输出文件。
            void browseOutput();
            // 定位 ffmpeg。
            void locateFfmpeg();
            // 导出线程入口。
            static unsigned long __stdcall threadProc(void* self);
            // 导出线程主体。
            void exportThread();
            // 处理进度消息。
            void onProgress(ProgressMsg* msg);
            // 处理完成消息。
            void onDone(DoneMsg* msg);
            // 设置控件可用状态（导出中禁用输入）。
            void enableInputs(bool enabled);
            // 读取当前配置。
            ExportConfig makeConfig() const;
            // 取窗口文本。
            static std::wstring textOf(HWND h);

            // ---- 窗口与控件 ----
            HWND hwnd_ = nullptr; // 对话框窗口
            HWND parent_ = nullptr; // 主窗口
            HINSTANCE inst_ = nullptr; // 实例
            HWND lblSrc_ = nullptr; // 源文件说明
            HWND lblInfo_ = nullptr; // 源信息（分辨率/时长/音频）
            HWND lblOut_ = nullptr; // “输出文件：”标签
            HWND edOut_ = nullptr; // 输出路径
            HWND btnBrowse_ = nullptr; // 浏览按钮
            HWND lblCodec_ = nullptr; // “编码格式：”
            HWND cboCodec_ = nullptr; // 编码下拉框
            HWND lblContainer_ = nullptr; // “封装格式：”
            HWND cboContainer_ = nullptr; // 封装下拉框
            HWND lblFps_ = nullptr; // “帧率：”
            HWND edFps_ = nullptr; // 帧率输入
            HWND spinFps_ = nullptr; // 帧率 Spin
            HWND lblColumns_ = nullptr; // “列数：”
            HWND edColumns_ = nullptr; // 列数输入
            HWND lblQuality_ = nullptr; // “质量：”
            HWND cboQuality_ = nullptr; // 质量下拉框
            HWND lblGpu_ = nullptr; // “GPU 加速：”
            HWND cboGpu_ = nullptr; // GPU 下拉框
            HWND chkAudio_ = nullptr; // 保留音频
            HWND chkFill_ = nullptr; // 背景填充
            HWND lblFfmpeg_ = nullptr; // ffmpeg 状态
            HWND btnLocate_ = nullptr; // 定位 ffmpeg
            HWND prg_ = nullptr; // 进度条
            HWND lblStatus_ = nullptr; // 状态文字
            HWND btnStart_ = nullptr; // 开始导出
            HWND btnCancel_ = nullptr; // 取消/关闭
            HWND lblOutInfo_ = nullptr; // 输出预计尺寸

            // ---- 状态 ----
            std::wstring inputPath_; // 源视频
            MediaInfo info_; // 源信息
            int columns_ = 300; // 默认列数
            int fps_ = 24; // 默认帧率
            bool fill_ = true; // 默认背景填充
            std::atomic<bool> cancel_{false}; // 取消标志
            HANDLE thread_ = nullptr; // 导出线程
            bool running_ = false; // 是否正在导出
            ExportConfig pendingCfg_; // 本次导出的参数快照（避免后台线程读控件）
            std::wstring lastOutput_; // 最近一次实际输出路径
        };

        // 析构：如果线程还在（异常路径），先取消再等它结束，绝不留下野线程。
        ExportDlgImpl::~ExportDlgImpl()
        {
            // 有线程句柄就回收。
            if (thread_)
            {
                // 请求取消。
                cancel_.store(true);
                // 最多等 10 秒（导出线程发现取消后会很快退出）。
                WaitForSingleObject(thread_, 10000);
                // 关闭句柄。
                CloseHandle(thread_);
                // 置空。
                thread_ = nullptr;
            }
        }

        // 取窗口文本。
        std::wstring ExportDlgImpl::textOf(HWND h)
        {
            // 长度。
            int n = GetWindowTextLengthW(h);
            // 空文本。
            if (n <= 0) return std::wstring();
            // 缓冲。
            std::wstring s(size_t(n) + 1, L'\0');
            // 读取。
            GetWindowTextW(h, &s[0], n + 1);
            // 截断。
            s.resize(size_t(n));
            // 返回。
            return s;
        }

        // 注册对话框窗口类。
        bool ExportDlgImpl::registerClass(void* hInstance)
        {
            // 窗口类结构。
            WNDCLASSEXW wc;
            // 清零。
            ZeroMemory(&wc, sizeof(wc));
            // 结构大小。
            wc.cbSize = sizeof(wc);
            // 固定尺寸对话框不需要重绘样式。
            wc.style = 0;
            // 窗口过程。
            wc.lpfnWndProc = wndProc;
            // 实例。
            wc.hInstance = (HINSTANCE)hInstance;
            // 图标与主窗口一致。
            wc.hIcon = LoadIconW((HINSTANCE)hInstance, MAKEINTRESOURCEW(1));
            // 光标。
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            // 背景灰。
            wc.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
            // 类名。
            wc.lpszClassName = kDlgClass;
            // 注册。
            if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
            // 成功。
            return true;
        }

        // 静态窗口过程。
LRESULT CALLBACK ExportDlgImpl::wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
        {
            // WM_NCCREATE 时保存对象指针。
            if (msg == WM_NCCREATE)
            {
                // 创建参数。
                CREATESTRUCTW* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
                // 存指针。
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)cs->lpCreateParams);
            }
            // 取对象。
            ExportDlgImpl* self = reinterpret_cast<ExportDlgImpl*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
            // 有对象就转发。
            if (self)
            {
                // 结果。
                LRESULT result = 0;
                // 已处理则返回。
                if (self->onMessage(hwnd, msg, wp, lp, result)) return result;
            }
            // 默认处理。
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        // 创建并显示模态对话框。
        void ExportDlgImpl::run(void* hInstance, void* parent, const std::wstring& inputPath,
                                int columns, int fps, bool fill)
        {
            // 保存参数。
            inst_ = (HINSTANCE)hInstance;
            // 主窗口。
            parent_ = (HWND)parent;
            // 源路径。
            inputPath_ = inputPath;
            // 默认列数。
            columns_ = columns;
            // 默认帧率。
            fps_ = fps;
            // 默认填充。
            fill_ = fill;
            // 注册窗口类。
            if (!registerClass(hInstance)) return;
            // 弹出的对话框要居中于父窗口。
            RECT pr;
            // 取父窗口矩形。
            GetWindowRect(parent_, &pr);
            // 对话框尺寸（宽固定，高度刚好放下所有行 + 底部按钮，避免大片空白）。
            const int dw = 680;
            // 高。
            const int dh = 520;
            // 计算居中位置。
            const int x = pr.left + ((pr.right - pr.left) - dw) / 2;
            // 纵向居中。
            const int y = pr.top + ((pr.bottom - pr.top) - dh) / 2;
            // 创建窗口（固定大小 + 标题栏 + 关闭按钮）。
            hwnd_ = CreateWindowExW(WS_EX_DLGMODALFRAME, kDlgClass, L"导出字符视频 - 徐某 ASCII",
                                    WS_POPUP | WS_CAPTION | WS_SYSMENU,
                                    x, y, dw, dh, parent_, nullptr, (HINSTANCE)hInstance, this);
            // 创建失败直接返回。
            if (!hwnd_) return;
            // 显示窗口。
            ShowWindow(hwnd_, SW_SHOW);
            // 首次绘制。
            UpdateWindow(hwnd_);
            // 模态：禁用父窗口，防止用户在导出时操作主界面。
            EnableWindow(parent_, FALSE);
            // 局部消息循环（IsDialogMessage 负责 Tab 焦点切换）。
            MSG msg;
            // 取消息直到窗口销毁。
            while (GetMessageW(&msg, nullptr, 0, 0) > 0)
            {
                // 让对话框消息先过一次（处理 Tab/方向键）。
                if (!IsDialogMessageW(hwnd_, &msg))
                {
                    // 普通按键。
                    TranslateMessage(&msg);
                    // 分发。
                    DispatchMessageW(&msg);
                }
            }
            // 恢复父窗口。
            EnableWindow(parent_, TRUE);
            // 把焦点还给主窗口。
            SetForegroundWindow(parent_);
        }

        // 创建所有子控件。
        void ExportDlgImpl::createChildren()
        {
            // 统一创建风格：WS_CHILD | WS_VISIBLE。
            const DWORD base = WS_CHILD | WS_VISIBLE;
            // 源文件说明（单行，SS_ENDELLIPSIS 自动省略过长路径）。
            lblSrc_ = CreateWindowExW(0, L"STATIC", L"", base | SS_LEFT | SS_ENDELLIPSIS,
                                      0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 源信息。
            lblInfo_ = CreateWindowExW(0, L"STATIC", L"", base | SS_LEFT,
                                       0, 0, 10, 10, hwnd_, (HMENU)IDD_SRCINFO, inst_, nullptr);
            // “输出文件：”标签。
            lblOut_ = CreateWindowExW(0, L"STATIC", L"输出文件：", base | SS_LEFT,
                                      0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 输出路径输入框。
            edOut_ = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                                     base | ES_LEFT | ES_AUTOHSCROLL,
                                     0, 0, 10, 10, hwnd_, (HMENU)IDD_OUT, inst_, nullptr);
            // 浏览按钮。
            btnBrowse_ = CreateWindowExW(0, L"BUTTON", L"浏览...", base | BS_PUSHBUTTON,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_BROWSE, inst_, nullptr);
            // 编码格式标签。
            lblCodec_ = CreateWindowExW(0, L"STATIC", L"编码格式：", base | SS_LEFT,
                                        0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 编码下拉框（H.264 / HEVC）。
            cboCodec_ = CreateWindowExW(0, L"COMBOBOX", nullptr,
                                        base | CBS_DROPDOWNLIST | WS_VSCROLL,
                                        0, 0, 10, 200, hwnd_, (HMENU)IDD_CODEC, inst_, nullptr);
            // 封装格式标签。
            lblContainer_ = CreateWindowExW(0, L"STATIC", L"封装格式：", base | SS_LEFT,
                                            0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 封装下拉框（MP4 / MKV）。
            cboContainer_ = CreateWindowExW(0, L"COMBOBOX", nullptr,
                                            base | CBS_DROPDOWNLIST | WS_VSCROLL,
                                            0, 0, 10, 200, hwnd_, (HMENU)IDD_CONTAINER, inst_, nullptr);
            // 帧率标签。
            lblFps_ = CreateWindowExW(0, L"STATIC", L"帧率：", base | SS_LEFT,
                                      0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 帧率输入框。
            edFps_ = CreateWindowExW(0, L"EDIT", L"24", base | ES_NUMBER | ES_CENTER | WS_BORDER,
                                     0, 0, 10, 10, hwnd_, (HMENU)IDD_FPS, inst_, nullptr);
            // 帧率 Spin。
            spinFps_ = CreateWindowExW(0, UPDOWN_CLASSW, nullptr,
                                       base | UDS_SETBUDDYINT | UDS_ALIGNRIGHT | UDS_ARROWKEYS,
                                       0, 0, 10, 10, hwnd_, (HMENU)IDD_FPS_SPIN, inst_, nullptr);
            // 绑定伙伴。
            SendMessageW(spinFps_, UDM_SETBUDDY, (WPARAM)edFps_, 0);
            // 帧率范围 1~60。
            SendMessageW(spinFps_, UDM_SETRANGE32, 1, 60);
            // 初始值。
            SendMessageW(spinFps_, UDM_SETPOS32, 0, fps_);
            // 列数标签。
            lblColumns_ = CreateWindowExW(0, L"STATIC", L"列数（10-800）：", base | SS_LEFT,
                                          0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 列数输入框。
            edColumns_ = CreateWindowExW(0, L"EDIT", L"300", base | ES_NUMBER | ES_CENTER | WS_BORDER,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_COLUMNS, inst_, nullptr);
            // 质量标签。
            lblQuality_ = CreateWindowExW(0, L"STATIC", L"质量：", base | SS_LEFT,
                                          0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // 质量下拉框。
            cboQuality_ = CreateWindowExW(0, L"COMBOBOX", nullptr,
                                          base | CBS_DROPDOWNLIST | WS_VSCROLL,
                                          0, 0, 10, 200, hwnd_, (HMENU)IDD_QUALITY, inst_, nullptr);
            // GPU 标签。
            lblGpu_ = CreateWindowExW(0, L"STATIC", L"GPU 加速：", base | SS_LEFT,
                                      0, 0, 10, 10, hwnd_, nullptr, inst_, nullptr);
            // GPU 下拉框。
            cboGpu_ = CreateWindowExW(0, L"COMBOBOX", nullptr,
                                      base | CBS_DROPDOWNLIST | WS_VSCROLL,
                                      0, 0, 10, 200, hwnd_, (HMENU)IDD_GPU, inst_, nullptr);
            // 保留音频复选框。
            chkAudio_ = CreateWindowExW(0, L"BUTTON", L"保留音频", base | BS_AUTOCHECKBOX,
                                        0, 0, 10, 10, hwnd_, (HMENU)IDD_AUDIO, inst_, nullptr);
            // 默认勾选。
            SendMessageW(chkAudio_, BM_SETCHECK, BST_CHECKED, 0);
            // 背景填充复选框。
            chkFill_ = CreateWindowExW(0, L"BUTTON", L"背景颜色填充", base | BS_AUTOCHECKBOX,
                                       0, 0, 10, 10, hwnd_, (HMENU)IDD_FILL, inst_, nullptr);
            // 按主界面状态勾选。
            SendMessageW(chkFill_, BM_SETCHECK, fill_ ? BST_CHECKED : BST_UNCHECKED, 0);
            // ffmpeg 状态。
            lblFfmpeg_ = CreateWindowExW(0, L"STATIC", L"", base | SS_LEFT | SS_ENDELLIPSIS,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_FFMPEG, inst_, nullptr);
            // 定位 ffmpeg 按钮。
            btnLocate_ = CreateWindowExW(0, L"BUTTON", L"定位 ffmpeg...", base | BS_PUSHBUTTON,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_LOCATE, inst_, nullptr);
            // 输出预计尺寸文字。
            lblOutInfo_ = CreateWindowExW(0, L"STATIC", L"", base | SS_LEFT,
                                          0, 0, 10, 10, hwnd_, (HMENU)IDD_OUTINFO, inst_, nullptr);
            // 进度条。
            prg_ = CreateWindowExW(0, PROGRESS_CLASSW, nullptr, base | PBS_SMOOTH,
                                   0, 0, 10, 10, hwnd_, (HMENU)IDD_PROGRESS, inst_, nullptr);
            // 进度范围 0~1000（用千分比，进度更细腻）。
            SendMessageW(prg_, PBM_SETRANGE32, 0, 1000);
            // 状态文字。
            lblStatus_ = CreateWindowExW(0, L"STATIC", L"准备就绪。点“开始导出”即可。",
                                         base | SS_LEFT,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_STATUS, inst_, nullptr);
            // 开始导出按钮（默认按钮）。
            btnStart_ = CreateWindowExW(0, L"BUTTON", L"开始导出", base | BS_DEFPUSHBUTTON,
                                        0, 0, 10, 10, hwnd_, (HMENU)IDD_START, inst_, nullptr);
            // 取消/关闭按钮。
            btnCancel_ = CreateWindowExW(0, L"BUTTON", L"关闭", base | BS_PUSHBUTTON,
                                         0, 0, 10, 10, hwnd_, (HMENU)IDD_CANCEL, inst_, nullptr);
            // 统一字体。
            HWND all[] = {
                lblSrc_, lblInfo_, lblOut_, edOut_, btnBrowse_, lblCodec_, cboCodec_,
                lblContainer_, cboContainer_, lblFps_, edFps_, spinFps_, lblColumns_, edColumns_,
                lblQuality_, cboQuality_, lblGpu_, cboGpu_, chkAudio_, chkFill_,
                lblFfmpeg_, btnLocate_, lblOutInfo_, prg_, lblStatus_, btnStart_, btnCancel_
            };
            // 逐个设置字体。
            for (HWND h : all) SendMessageW(h, WM_SETFONT, (WPARAM)dlgFont(), TRUE);
        }

        // 初始化下拉框与默认值。
        void ExportDlgImpl::initValues()
        {
            // 编码格式：0=H.264，1=HEVC。
            SendMessageW(cboCodec_, CB_ADDSTRING, 0, (LPARAM)L"H.264（兼容性最好）");
            // HEVC。
            SendMessageW(cboCodec_, CB_ADDSTRING, 0, (LPARAM)L"HEVC / H.265（体积更小）");
            // 默认 H.264。
            SendMessageW(cboCodec_, CB_SETCURSEL, 0, 0);
            // 封装格式：0=MP4，1=MKV。
            SendMessageW(cboContainer_, CB_ADDSTRING, 0, (LPARAM)L"MP4");
            // MKV。
            SendMessageW(cboContainer_, CB_ADDSTRING, 0, (LPARAM)L"MKV");
            // 默认 MP4。
            SendMessageW(cboContainer_, CB_SETCURSEL, 0, 0);
            // 质量三档：0 高、1 中、2 低（与 ExportConfig.quality 对应）。
            SendMessageW(cboQuality_, CB_ADDSTRING, 0, (LPARAM)L"高（文件大、画质最好）");
            // 中。
            SendMessageW(cboQuality_, CB_ADDSTRING, 0, (LPARAM)L"中（推荐）");
            // 低。
            SendMessageW(cboQuality_, CB_ADDSTRING, 0, (LPARAM)L"低（文件最小）");
            // 默认中。
            SendMessageW(cboQuality_, CB_SETCURSEL, 1, 0);
            // GPU 加速：0 自动、1 NVENC、2 QSV、3 AMF、4 CPU。
            SendMessageW(cboGpu_, CB_ADDSTRING, 0, (LPARAM)L"自动（GPU 优先，失败回退 CPU）");
            // NVENC。
            SendMessageW(cboGpu_, CB_ADDSTRING, 0, (LPARAM)L"仅 NVIDIA NVENC");
            // QSV。
            SendMessageW(cboGpu_, CB_ADDSTRING, 0, (LPARAM)L"仅 Intel QSV");
            // AMF。
            SendMessageW(cboGpu_, CB_ADDSTRING, 0, (LPARAM)L"仅 AMD AMF");
            // 纯 CPU。
            SendMessageW(cboGpu_, CB_ADDSTRING, 0, (LPARAM)L"仅 CPU（libx264/libx265）");
            // 默认自动。
            SendMessageW(cboGpu_, CB_SETCURSEL, 0, 0);
            // 探测源视频信息。
            info_ = xuProbeMedia(inputPath_);
            // 源文件说明（过长由 SS_ENDELLIPSIS 自动省略）。
            SetWindowTextW(lblSrc_, (L"源文件：" + inputPath_).c_str());
            // 源信息：分辨率、时长、音频。
            std::wstring infoText = L"源信息：";
            // 分辨率（探测失败时给出提示）。
            if (info_.width > 0)
            {
                // 宽 x 高。
                infoText += std::to_wstring(info_.width) + L"×" + std::to_wstring(info_.height);
                // 时长。
                infoText += L"，" + xuFormatDouble(info_.duration, 2) + L" 秒";
                // 音频有无。
                infoText += info_.hasAudio ? L"，含音频" : L"，无音频";
            }
            else
            {
                // 失败原因。
                infoText += L"无法读取（" + xuWiden(info_.error) + L"）";
            }
            // 写到标签。
            SetWindowTextW(lblInfo_, infoText.c_str());
            // 默认输出路径：与源同目录、同名 + _ascii.mp4。
            const std::wstring dir = xuDirOf(inputPath_);
            // 基名。
            const std::wstring base = xuFileNameOf(xuStripExt(inputPath_));
            // 目标路径。
            std::wstring out = xuJoinPath(dir, base + L"_ascii.mp4");
            // 目标已存在时先给出 _1（导出器最终还会再校验一次，这里只是让用户看得见）。
            out = xuUniquePath(out);
            // 写到输入框。
            SetWindowTextW(edOut_, out.c_str());
            // 刷新 ffmpeg 状态。
            refreshFfmpegLabel();
            // 刷新输出尺寸信息。
            refreshOutputInfo();
        }

        // 刷新 ffmpeg 状态文字。
        void ExportDlgImpl::refreshFfmpegLabel()
        {
            // 重新定位（用户可能刚手动指定过）。
            const std::wstring ff = xuFindFfmpeg();
            // 找到就显示路径。
            if (!ff.empty())
            {
                // 显示完整路径，过长会被省略号裁掉。
                SetWindowTextW(lblFfmpeg_, (L"ffmpeg：" + ff).c_str());
            }
            else
            {
                // 没找到给出引导（SPEC 第 1 节第 12 条）。
                SetWindowTextW(lblFfmpeg_,
                               L"ffmpeg：未找到！请点“定位 ffmpeg...”选择 ffmpeg.exe（需与 ffprobe 同目录）");
            }
        }

        // 刷新输出尺寸说明。
        void ExportDlgImpl::refreshOutputInfo()
        {
            // 读当前列数。
            const int cols = std::clamp(_wtoi(textOf(edColumns_).c_str()), kMinColumns, kMaxColumns);
            // 源尺寸无效时只显示列数。
            if (info_.width <= 0)
            {
                // 提示。
                SetWindowTextW(lblOutInfo_, (L"输出：" + std::to_wstring(cols) + L" 列").c_str());
                // 返回。
                return;
            }
            // 行数按比例换算。
            const int rows = xuRowCount(info_.width, info_.height, cols, kCellW, kCellH);
            // 输出像素尺寸。
            std::wstring text = L"输出：" + std::to_wstring(cols) + L" 列 × " + std::to_wstring(rows)
                + L" 行，字符格 4×8 px，视频 " + std::to_wstring(cols * kCellW)
                + L"×" + std::to_wstring(rows * kCellH) + L" 像素";
            // 写标签。
            SetWindowTextW(lblOutInfo_, text.c_str());
        }

        // 读取当前配置。
        ExportConfig ExportDlgImpl::makeConfig() const
        {
            // 结果。
            ExportConfig cfg;
            // 源路径。
            cfg.inputPath = inputPath_;
            // 输出路径（去首尾空白）。
            std::wstring out = textOf(edOut_);
            // 去空白。
            while (!out.empty() && (out.front() == L' ' || out.front() == L'\t')) out.erase(out.begin());
            // 去尾部空白。
            while (!out.empty() && (out.back() == L' ' || out.back() == L'\t')) out.pop_back();
            // 记录。
            cfg.outputPath = out;
            // 列数。
            cfg.columns = std::clamp(_wtoi(textOf(edColumns_).c_str()), kMinColumns, kMaxColumns);
            // 帧率。
            cfg.fps = std::clamp(_wtoi(textOf(edFps_).c_str()), 1, 60);
            // 编码：0=H.264，1=HEVC。
            cfg.hevc = (SendMessageW(cboCodec_, CB_GETCURSEL, 0, 0) == 1);
            // 封装：0=MP4，1=MKV。
            cfg.matroska = (SendMessageW(cboContainer_, CB_GETCURSEL, 0, 0) == 1);
            // 质量档位。
            const int q = int(SendMessageW(cboQuality_, CB_GETCURSEL, 0, 0));
            // 非法值兜底成中。
            cfg.quality = (q < 0 || q > 2) ? 1 : q;
            // GPU 偏好映射到字符串（与 xuEncoderCandidates 的约定一致）。
            static const char* kPrefs[5] = {"auto", "nvenc", "qsv", "amf", "cpu"};
            // 取下拉选择。
            int g = int(SendMessageW(cboGpu_, CB_GETCURSEL, 0, 0));
            // 越界兜底。
            if (g < 0 || g > 4) g = 0;
            // 赋值。
            cfg.encoderPreference = kPrefs[g];
            // 保留音频。
            cfg.includeAudio = (SendMessageW(chkAudio_, BM_GETCHECK, 0, 0) == BST_CHECKED);
            // 背景填充。
            cfg.fillBackground = (SendMessageW(chkFill_, BM_GETCHECK, 0, 0) == BST_CHECKED);
            // 返回。
            return cfg;
        }

        // 浏览输出文件。
        void ExportDlgImpl::browseOutput()
        {
            // 取当前路径作为初始值。
            std::wstring cur = textOf(edOut_);
            // 缓冲。
            wchar_t buf[1024];
            // 复制初始值（限长）。
            size_t i = 0;
            // 逐字符复制。
            for (; i < 1023 && i < cur.size(); ++i) buf[i] = cur[i];
            // 结尾。
            buf[i] = L'\0';
            // 对话框结构。
            OPENFILENAMEW ofn;
            // 清零。
            ZeroMemory(&ofn, sizeof(ofn));
            // 结构大小。
            ofn.lStructSize = sizeof(ofn);
            // 属主。
            ofn.hwndOwner = hwnd_;
            // 过滤器。
            ofn.lpstrFilter = L"MP4 视频 (*.mp4)\0*.mp4\0MKV 视频 (*.mkv)\0*.mkv\0所有文件\0*.*\0\0";
            // 缓冲。
            ofn.lpstrFile = buf;
            // 大小。
            ofn.nMaxFile = 1024;
            // 默认扩展名。
            ofn.lpstrDefExt = L"mp4";
            // 必须选已存在目录、覆盖询问（真正的防覆盖在导出器里）。
            ofn.Flags = OFN_PATHMUSTEXIST | OFN_OVERWRITEPROMPT | OFN_EXPLORER;
            // 弹对话框。
            if (GetSaveFileNameW(&ofn)) SetWindowTextW(edOut_, buf);
            // 刷新输出尺寸（列数可能没变，这里保持一致行为）。
            refreshOutputInfo();
        }

        // 定位 ffmpeg。
        void ExportDlgImpl::locateFfmpeg()
        {
            // 文件名缓冲。
            wchar_t buf[1024];
            // 空。
            buf[0] = L'\0';
            // 对话框结构。
            OPENFILENAMEW ofn;
            // 清零。
            ZeroMemory(&ofn, sizeof(ofn));
            // 结构大小。
            ofn.lStructSize = sizeof(ofn);
            // 属主。
            ofn.hwndOwner = hwnd_;
            // 只选可执行文件。
            ofn.lpstrFilter = L"可执行文件 (*.exe)\0*.exe\0所有文件\0*.*\0\0";
            // 缓冲。
            ofn.lpstrFile = buf;
            // 大小。
            ofn.nMaxFile = 1024;
            // 必须存在。
            ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_EXPLORER;
            // 取消就返回。
            if (!GetOpenFileNameW(&ofn)) return;
            // 校验并记忆（内部会跑 ffmpeg -version）。
            if (xuValidateAndRememberFfmpeg(buf))
            {
                // 成功提示。
                MessageBoxW(hwnd_, L"ffmpeg 校验通过，已记住这个路径。", L"徐某 ASCII",
                            MB_ICONINFORMATION | MB_OK);
            }
            else
            {
                // 失败提示。
                MessageBoxW(hwnd_, L"这个程序不是可用的 ffmpeg（-version 校验失败）。",
                            L"徐某 ASCII", MB_ICONERROR | MB_OK);
            }
            // 刷新状态文字。
            refreshFfmpegLabel();
        }

        // 设置输入控件可用状态。
        void ExportDlgImpl::enableInputs(bool enabled)
        {
            // 导出期间禁用的控件（防止参数被中途改掉导致结果与预期不符）。
            HWND list[] = {
                edOut_, btnBrowse_, cboCodec_, cboContainer_, edFps_, spinFps_,
                edColumns_, cboQuality_, cboGpu_, chkAudio_, chkFill_, btnLocate_, btnStart_
            };
            // 逐个设置。
            for (HWND h : list) EnableWindow(h, enabled ? TRUE : FALSE);
            // 导出中把“关闭”改成“取消导出”，结束后再改回来。
            SetWindowTextW(btnCancel_, enabled ? L"关闭" : L"取消导出");
        }

        // 开始导出。
        void ExportDlgImpl::startExport()
        {
            // 已经在跑就不重复启动。
            if (running_) return;
            // 读配置。
            const ExportConfig cfg = makeConfig();
            // 输出路径不能为空。
            if (cfg.outputPath.empty())
            {
                // 提示。
                MessageBoxW(hwnd_, L"请先填写输出文件路径。", L"徐某 ASCII", MB_ICONWARNING | MB_OK);
                // 返回。
                return;
            }
            // 输出目录必须存在。
            if (!xuIsDir(xuDirOf(cfg.outputPath)))
            {
                // 提示。
                MessageBoxW(hwnd_, L"输出目录不存在，请重新选择。", L"徐某 ASCII",
                            MB_ICONWARNING | MB_OK);
                // 返回。
                return;
            }
            // 没有 ffmpeg 直接拦下（避免线程里再弹窗）。
            if (xuFindFfmpeg().empty())
            {
                // 提示。
                MessageBoxW(hwnd_, L"未找到 ffmpeg，无法导出。请点“定位 ffmpeg...”指定 ffmpeg.exe。",
                            L"徐某 ASCII", MB_ICONERROR | MB_OK);
                // 返回。
                return;
            }
            // 校正扩展名与封装格式保持一致（用户可能手打错）。
            {
                // 期望扩展名。
                const std::wstring wantExt = cfg.matroska ? L"mkv" : L"mp4";
                // 当前扩展名。
                const std::wstring curExt = xuExtLower(cfg.outputPath);
                // 不一致就替换（保留用户选的目录与基名）。
                if (curExt != wantExt)
                {
                    // 去掉旧扩展名后拼新扩展名。
                    const std::wstring fixed = xuStripExt(cfg.outputPath) + L"." + wantExt;
                    // 写回输入框，让用户看到实际会写到哪里。
                    SetWindowTextW(edOut_, fixed.c_str());
                }
            }
            // 清取消标志。
            cancel_.store(false);
            // 参数快照：后台线程只读这份副本，绝不去碰控件（Win32 控件非线程安全）。
            pendingCfg_ = cfg;
            // 标记运行中。
            running_ = true;
            // 禁用输入。
            enableInputs(false);
            // 进度条归零。
            SendMessageW(prg_, PBM_SETPOS, 0, 0);
            // 状态文字。
            SetWindowTextW(lblStatus_, L"正在准备导出...");
            // 起线程（CreateThread + 静态 thunk）。
            thread_ = CreateThread(nullptr, 0, &ExportDlgImpl::threadProc, this, 0, nullptr);
            // 创建失败要恢复界面。
            if (!thread_)
            {
                // 标记结束。
                running_ = false;
                // 恢复输入。
                enableInputs(true);
                // 提示。
                MessageBoxW(hwnd_, L"无法创建导出线程。", L"徐某 ASCII", MB_ICONERROR | MB_OK);
            }
        }

        // 导出线程入口。
        unsigned long __stdcall ExportDlgImpl::threadProc(void* self)
        {
            // 转对象并进入主体。
            static_cast<ExportDlgImpl*>(self)->exportThread();
            // 线程结束。
            return 0;
        }

        // 导出线程主体。
        void ExportDlgImpl::exportThread()
        {
            // 参数用 startExport 里的快照副本（后台线程不访问任何控件）。
            const ExportConfig cfg = pendingCfg_;
            // 结果与错误。
            ExportResult result;
            // 错误信息。
            std::wstring error;
            // 进度回调：把消息 Post 回界面线程。
            ExportProgress progress = [this](long long cur, long long total, const std::wstring& text)
            {
                // 堆上分配消息（由界面线程释放）。
                ProgressMsg* msg = new ProgressMsg();
                // 填充。
                msg->cur = cur;
                // 总数。
                msg->total = total;
                // 文案。
                msg->text = text;
                // 投递；失败说明窗口已销毁，直接释放避免泄漏。
                if (!PostMessageW(hwnd_, WM_XU_PROGRESS, 0, (LPARAM)msg)) delete msg;
            };
            // 执行导出。
            const ExportStatus st = xuExportVideo(cfg, progress, cancel_, result, error);
            // 组装完成消息。
            DoneMsg* done = new DoneMsg();
            // 结局。
            done->status = st;
            // 结果。
            done->result = result;
            // 错误。
            done->error = error;
            // 投递完成消息。
            if (!PostMessageW(hwnd_, WM_XU_DONE, 0, (LPARAM)done)) delete done;
        }

        // 处理进度消息。
        void ExportDlgImpl::onProgress(ProgressMsg* msg)
        {
            // 空指针保护。
            if (!msg) return;
            // 更新进度条（用千分比，避免长视频精度不足）。
            if (msg->total > 0)
            {
                // 计算千分比。
                const long long permille = (msg->cur * 1000) / msg->total;
                // 设置位置。
                SendMessageW(prg_, PBM_SETPOS, (WPARAM)(permille > 1000 ? 1000 : permille), 0);
            }
            // 状态文字加上百分比，长视频导出时用户能判断进度。
            std::wstring text = msg->text;
            // 有总数时补百分比。
            if (msg->total > 0)
            {
                // 百分比。
                const int pct = int((msg->cur * 100) / msg->total);
                // 追加。
                text += L"（" + std::to_wstring(pct) + L"%）";
            }
            // 写状态栏。
            SetWindowTextW(lblStatus_, text.c_str());
            // 释放消息。
            delete msg;
        }

        // 处理完成消息。
        void ExportDlgImpl::onDone(DoneMsg* msg)
        {
            // 空指针保护。
            if (!msg) return;
            // 标记不再运行。
            running_ = false;
            // 恢复输入控件。
            enableInputs(true);
            // 取消导出时曾被禁用，这里必须显式恢复。
            EnableWindow(btnCancel_, TRUE);
            // 回收线程句柄。
            if (thread_)
            {
                // 等线程真正退出（它已经 Post 了完成消息，马上就结束）。
                WaitForSingleObject(thread_, 2000);
                // 关闭句柄。
                CloseHandle(thread_);
                // 置空。
                thread_ = nullptr;
            }
            // 按结局分别处理。
            if (msg->status == ExportStatus::Ok)
            {
                // 记下实际输出路径（可能带 _1）。
                lastOutput_ = msg->result.outputPath;
                // 进度条拉满。
                SendMessageW(prg_, PBM_SETPOS, 1000, 0);
                // 状态文字。
                std::wstring text = L"导出完成：" + msg->result.outputPath
                    + L"（" + std::to_wstring(msg->result.frames) + L" 帧，编码器 "
                    + xuWiden(msg->result.encoder) + L"）";
                // 显示。
                SetWindowTextW(lblStatus_, text.c_str());
                // 把输出框改成实际路径，方便用户直接看到（或再次导出）。
                SetWindowTextW(edOut_, msg->result.outputPath.c_str());
                // 弹窗告知（此处才敢说“完成”）。
                MessageBoxW(hwnd_, (L"导出完成！\r\n\r\n文件：" + msg->result.outputPath
                                + L"\r\n共 " + std::to_wstring(msg->result.frames) + L" 帧\r\n编码器："
                                + xuWiden(msg->result.encoder)
                                + L"\r\n\r\n已做帧数与时长双重校验，文件完整可用。").c_str(),
                            L"导出成功 - 徐某 ASCII", MB_ICONINFORMATION | MB_OK);
            }
            else if (msg->status == ExportStatus::Cancelled)
            {
                // 取消：进度条归零。
                SendMessageW(prg_, PBM_SETPOS, 0, 0);
                // 状态文字。
                SetWindowTextW(lblStatus_, L"已取消导出（临时文件已删除，没有留下半成品）");
            }
            else
            {
                // 失败：如实显示原因（含“导出中断/时长异常”这类关键提示）。
                SendMessageW(prg_, PBM_SETPOS, 0, 0);
                // 状态文字。
                SetWindowTextW(lblStatus_, (L"导出失败：" + msg->error).c_str());
                // 弹窗。
                MessageBoxW(hwnd_, (L"导出失败：\r\n" + msg->error).c_str(),
                            L"导出失败 - 徐某 ASCII", MB_ICONERROR | MB_OK);
            }
            // 释放消息。
            delete msg;
        }

        // 命令处理。
        void ExportDlgImpl::onCommand(int id, int code)
        {
            // 按钮只有 BN_CLICKED 需要处理；下拉框只在“选择改变”时刷新信息。
            switch (id)
            {
            case IDD_BROWSE:
                // 浏览输出文件。
                browseOutput();
                // 完成。
                return;
            case IDD_LOCATE:
                // 定位 ffmpeg。
                locateFfmpeg();
                // 完成。
                return;
            case IDD_START:
                // 开始导出。
                startExport();
                // 完成。
                return;
            case IDD_CANCEL:
                // 导出中：请求取消（真正的清理在导出线程里做）。
                if (running_)
                {
                    // 置取消标志。
                    cancel_.store(true);
                    // 状态文字。
                    SetWindowTextW(lblStatus_, L"正在取消导出，请稍候...");
                    // 按钮改成“关闭”，等完成消息回来再恢复。
                    EnableWindow(btnCancel_, FALSE);
                }
                else
                {
                    // 没在导出：直接关窗口。
                    PostMessageW(hwnd_, WM_CLOSE, 0, 0);
                }
                // 完成。
                return;
            case IDD_COLUMNS:
                // 列数改变时刷新预计输出尺寸。
                if (code == EN_CHANGE) refreshOutputInfo();
                // 完成。
                return;
            case IDD_CONTAINER:
                // 封装格式改变时同步输出文件扩展名。
                if (code == CBN_SELCHANGE)
                {
                    // 选中的是 MKV 还是 MP4。
                    const bool mkv = (SendMessageW(cboContainer_, CB_GETCURSEL, 0, 0) == 1);
                    // 当前路径。
                    std::wstring cur = textOf(edOut_);
                    // 有值才改名。
                    if (!cur.empty())
                    {
                        // 替换扩展名。
                        std::wstring fixed = xuStripExt(cur) + (mkv ? L".mkv" : L".mp4");
                        // 写回。
                        SetWindowTextW(edOut_, fixed.c_str());
                    }
                }
                // 完成。
                return;
            default:
                // 其它忽略。
                break;
            }
        }

        // 消息处理。
        bool ExportDlgImpl::onMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, LRESULT& result)
        {
            // 默认结果。
            result = 0;
            // 分派。
            switch (msg)
            {
            case WM_CREATE:
                // 保存窗口句柄。
                hwnd_ = hwnd;
                // 创建控件。
                createChildren();
                // 初始化内容。
                initValues();
                // 布局。
                {
                    // 客户区。
                    RECT rc;
                    // 取尺寸。
                    GetClientRect(hwnd_, &rc);
                    // 内边距。
                    const int pad = 16;
                    // 可用宽度。
                    const int cw = int(rc.right) - pad * 2;
                    // 纵向游标。
                    int y = 12;
                    // 源文件说明（单行）。
                    MoveWindow(lblSrc_, pad, y, cw, 20, TRUE);
                    // 下移。
                    y += 22;
                    // 源信息。
                    MoveWindow(lblInfo_, pad, y, cw, 20, TRUE);
                    // 下移。
                    y += 26;
                    // 输出标签。
                    MoveWindow(lblOut_, pad, y, 76, 22, TRUE);
                    // 输出输入框。
                    MoveWindow(edOut_, pad + 80, y, cw - 80 - 96, 24, TRUE);
                    // 浏览按钮。
                    MoveWindow(btnBrowse_, pad + cw - 92, y, 92, 24, TRUE);
                    // 下移。
                    y += 34;
                    // 编码标签。
                    MoveWindow(lblCodec_, pad, y, 76, 22, TRUE);
                    // 编码下拉框。
                    MoveWindow(cboCodec_, pad + 80, y, 200, 220, TRUE);
                    // 封装标签。
                    MoveWindow(lblContainer_, pad + 300, y, 76, 22, TRUE);
                    // 封装下拉框。
                    MoveWindow(cboContainer_, pad + 380, y, 120, 220, TRUE);
                    // 下移。
                    y += 34;
                    // 帧率标签。
                    MoveWindow(lblFps_, pad, y, 76, 22, TRUE);
                    // 帧率输入。
                    MoveWindow(edFps_, pad + 80, y, 80, 24, TRUE);
                    // Spin。
                    MoveWindow(spinFps_, pad + 80 + 64, y, 16, 24, TRUE);
                    // 列数标签。
                    MoveWindow(lblColumns_, pad + 200, y, 110, 22, TRUE);
                    // 列数输入。
                    MoveWindow(edColumns_, pad + 314, y, 80, 24, TRUE);
                    // 下移。
                    y += 34;
                    // 质量标签。
                    MoveWindow(lblQuality_, pad, y, 76, 22, TRUE);
                    // 质量下拉框。
                    MoveWindow(cboQuality_, pad + 80, y, 220, 220, TRUE);
                    // GPU 标签。
                    MoveWindow(lblGpu_, pad + 320, y, 76, 22, TRUE);
                    // GPU 下拉框。
                    MoveWindow(cboGpu_, pad + 320, y + 24, 250, 220, TRUE);
                    // 下移（GPU 下拉框换行了，需要多留一行）。
                    y += 34 + 26;
                    // 保留音频。
                    MoveWindow(chkAudio_, pad, y, 120, 22, TRUE);
                    // 背景填充。
                    MoveWindow(chkFill_, pad + 140, y, 140, 22, TRUE);
                    // 下移。
                    y += 30;
                    // ffmpeg 状态。
                    MoveWindow(lblFfmpeg_, pad, y, cw - 130, 22, TRUE);
                    // 定位按钮。
                    MoveWindow(btnLocate_, pad + cw - 126, y - 2, 126, 26, TRUE);
                    // 下移。
                    y += 30;
                    // 输出预计尺寸。
                    MoveWindow(lblOutInfo_, pad, y, cw, 22, TRUE);
                    // 下移。
                    y += 30;
                    // 进度条。
                    MoveWindow(prg_, pad, y, cw, 22, TRUE);
                    // 下移。
                    y += 28;
                    // 状态文字（两行高度）。
                    MoveWindow(lblStatus_, pad, y, cw, 40, TRUE);
                    // 底部按钮：靠右下角。
                    const int btnY = int(rc.bottom) - 46;
                    // 开始导出。
                    MoveWindow(btnStart_, int(rc.right) - pad - 240, btnY, 120, 32, TRUE);
                    // 关闭/取消。
                    MoveWindow(btnCancel_, int(rc.right) - pad - 110, btnY, 110, 32, TRUE);
                }
                // 已处理。
                return true;
            case WM_COMMAND:
                // 低字是控件 ID。
                onCommand(int(LOWORD(wp)), int(HIWORD(wp)));
                // 已处理。
                return true;
            case WM_XU_PROGRESS:
                // 进度消息。
                onProgress(reinterpret_cast<ProgressMsg*>(lp));
                // 已处理。
                return true;
            case WM_XU_DONE:
                // 完成消息。
                onDone(reinterpret_cast<DoneMsg*>(lp));
                // 已处理。
                return true;
            case WM_CTLCOLORSTATIC:
                // STATIC 背景跟随对话框灰色，文字透明。
                SetBkMode((HDC)wp, TRANSPARENT);
                // 返回灰刷。
                result = (LRESULT)GetSysColorBrush(COLOR_BTNFACE);
                // 已处理。
                return true;
            case WM_CLOSE:
                // 导出中不允许直接关闭（避免线程访问已销毁窗口）。
                if (running_)
                {
                    // 询问是否取消。
                    if (MessageBoxW(hwnd_, L"正在导出，确定要取消并关闭吗？", L"徐某 ASCII",
                                    MB_ICONQUESTION | MB_YESNO) == IDYES)
                    {
                        // 请求取消。
                        cancel_.store(true);
                        // 状态文字。
                        SetWindowTextW(lblStatus_, L"正在取消导出，请稍候...");
                    }
                    // 不关闭窗口。
                    return true;
                }
                // 没在导出：销毁窗口，局部消息循环会因 WM_QUIT 退出。
                DestroyWindow(hwnd_);
                // 已处理。
                return true;
            case WM_DESTROY:
                // 结束局部消息循环。
                PostQuitMessage(0);
                // 已处理。
                return true;
            default:
                // 其它默认处理。
                break;
            }
            // 未处理。
            return false;
        }
    } // namespace

    // 对外接口：显示模态对话框。
    void XuExportDialog::show(void* hInstance, void* parent, const std::wstring& inputPath,
                              int columns, int fps, bool fill)
    {
        // 实现对象放在栈上，run() 内部跑完局部消息循环后才返回。
        ExportDlgImpl dlg;
        // 运行。
        dlg.run(hInstance, parent, inputPath, columns, fps, fill);
    }
} // namespace xu