/* ============================================================================
 * xu_defs.h —— 徐某 ASCII 字符视频渲染器（x86-64 汇编版）公共常量头
 *
 * 这个文件被所有 .S 源文件 #include（.S 会先过 C 预处理器），只放“常量定义”，
 * 不放任何 C 代码，因此不会和汇编语法冲突。
 *
 * 为什么手写 Win32 常量而不是 #include <windows.h>：
 *   windows.h 里有大量 C 结构体/函数声明，送进汇编器会直接报语法错；而汇编里
 *   只关心“数值”和“结构体字节偏移”，所以把用到的常量与偏移抄成 #define。
 *   每个数值后面都注明了它对应的 Win32 名字，方便对照 MSDN。
 * ==========================================================================*/
#ifndef XU_DEFS_H
#define XU_DEFS_H

/* ---------- 图集与字符格（与 SPEC 第 2 节、python 版完全一致） ---------- */
#define XU_CELL_W        4          /* 字符格宽（像素），原版固定 4 */
#define XU_CELL_H        8          /* 字符格高（像素），原版固定 8 */
#define XU_GLYPH_COUNT   95         /* 可打印 ASCII 32..126 共 95 个字符 */
#define XU_MASK_BYTES    3040       /* 95*4*8：蒙版区字节数 */
#define XU_LUT_OFFSET    3135       /* 3040+95：查找表在 blob 里的偏移 */
#define XU_ATLAS_SIZE    3391       /* 整个图集 blob 的字节数 */
#define XU_MIN_COLUMNS   10         /* 列数下限（原版滑块下限） */
#define XU_MAX_COLUMNS   800        /* 列数上限（原版滑块上限） */
#define XU_DEF_COLUMNS   300        /* 默认列数 */
#define XU_DEF_FPS       24         /* 默认播放/导出帧率 */
#define XU_MIN_FPS       1          /* 帧率下限 */
#define XU_MAX_FPS       60         /* 帧率上限（原版 1~60） */
#define XU_DEF_VOLUME    50         /* 默认音量 50 */

/* ---------- 缓冲区尺寸 ---------- */
#define XU_PATH_MAX      1024       /* 宽字符路径缓冲（字符数） */
#define XU_CMD_MAX       8192       /* 命令行缓冲（字符数），ffmpeg 参数较长 */
#define XU_TEXT_MAX      512        /* 一般提示文案缓冲 */

/* ---------- 控件 ID（WM_COMMAND 的 LOWORD(wParam)） ---------- */
#define ID_BTN_OPEN      1001       /* 打开视频按钮 */
#define ID_BTN_PLAY      1002       /* 播放/暂停按钮 */
#define ID_BTN_STOP      1003       /* 停止按钮 */
#define ID_BTN_SAVE      1004       /* 保存 PNG 按钮 */
#define ID_BTN_EXPORT    1005       /* 导出视频按钮 */
#define ID_BTN_TXT       1006       /* 导出 TXT 按钮 */
#define ID_TRK_COLS      1010       /* 列数滑块 */
#define ID_TRK_FPS       1011       /* 帧率滑块 */
#define ID_TRK_VOL       1012       /* 音量滑块 */
#define ID_CHK_FILL      1013       /* 背景填充复选框 */
#define ID_LBL_COLS      1020       /* “字符列数”文字标签 */
#define ID_LBL_FPS       1021       /* “帧率”文字标签 */
#define ID_LBL_VOL       1022       /* “音量”文字标签 */
#define ID_VAL_COLS      1023       /* 列数数值标签 */
#define ID_VAL_FPS       1024       /* 帧率数值标签 */
#define ID_VAL_VOL       1025       /* 音量数值标签 */
#define ID_LBL_VER       1026       /* 面板版本说明 */
#define ID_LBL_TIP       1027       /* 面板提示文字 */
#define ID_LBL_SIGN      1028       /* 面板署名 */

#define IDM_OPEN         2001       /* 文件-打开视频 */
#define IDM_OPEN_IMG     2002       /* 文件-打开图片 */
#define IDM_SAVE         2003       /* 文件-保存当前字符画 */
#define IDM_EXPORT       2004       /* 文件-导出字符视频 */
#define IDM_TXT          2005       /* 文件-导出 TXT */
#define IDM_EXIT         2006       /* 文件-退出 */
#define IDM_PLAY         2010       /* 播放-播放/暂停 */
#define IDM_STOP         2011       /* 播放-停止 */
#define IDM_PANEL        2020       /* 视图-控制面板显隐 */
#define IDM_ABOUT        2030       /* 帮助-关于 */

/* ---------- 导出对话框控件 ID ---------- */
#define IDX_PATH         3001       /* 输出路径编辑框 */
#define IDX_BROWSE       3002       /* 浏览按钮 */
#define IDX_CODEC        3003       /* 编码 H.264/HEVC */
#define IDX_MUX          3004       /* 封装 MP4/MKV */
#define IDX_FPS          3005       /* 帧率编辑框 */
#define IDX_COLS         3006       /* 列数编辑框 */
#define IDX_QUALITY      3007       /* 质量三档 */
#define IDX_GPU          3008       /* 显卡加速方式 */
#define IDX_AUDIO        3009       /* 保留音频复选框 */
#define IDX_FILL         3010       /* 背景填充复选框 */
#define IDX_START        3011       /* 开始导出 */
#define IDX_CANCEL       3012       /* 取消/关闭 */
#define IDX_PROGRESS     3013       /* 进度条 */
#define IDX_STATUS       3014       /* 进度文字 */
#define IDX_FFLOCATE     3015       /* 定位 ffmpeg 按钮 */
#define IDX_INFO         3016       /* 源/输出信息文字 */
#define IDX_SRC          3017       /* 源视频路径文字 */
#define IDX_FFSTAT       3018       /* ffmpeg 状态文字 */

/* ---------- 自定义消息（worker 线程 → UI 线程） ---------- */
#define WM_XU_FRAME      0x8001     /* WM_APP+1：解码线程有新网格，可以重绘 */
#define WM_XU_PROGRESS   0x8002     /* WM_APP+2：导出进度更新 */
#define WM_XU_DONE       0x8003     /* WM_APP+3：导出结束（wParam=结果码） */

/* ---------- 定时器 ---------- */
#define XU_TIMER_PLAY    1          /* 播放刷新定时器 */
#define XU_TIMER_MS      30         /* 定时器周期（毫秒），比 24fps 略快，保证不丢帧 */

/* ---------- Win32 窗口消息 ---------- */
#define WM_CREATE         0x0001
#define WM_DESTROY        0x0002
#define WM_SIZE           0x0005
#define WM_CLOSE          0x0010
#define WM_QUIT           0x0012
#define WM_PAINT          0x000F
#define WM_ERASEBKGND     0x0014
#define WM_GETMINMAXINFO  0x0024
#define WM_SETFONT        0x0030
#define WM_NOTIFY         0x004E
#define WM_KEYDOWN        0x0100
#define WM_COMMAND        0x0111
#define WM_TIMER          0x0113
#define WM_HSCROLL        0x0114
#define WM_INITMENU       0x0116
#define WM_CTLCOLORSTATIC 0x0138
#define WM_CTLCOLORBTN    0x0135
#define WM_DROPFILES      0x0233
#define WM_MOUSEMOVE      0x0200
#define WM_LBUTTONDOWN    0x0201

/* ---------- 窗口样式 ---------- */
#define WS_OVERLAPPEDWINDOW 0x00CF0000
#define WS_CHILD            0x40000000
#define WS_VISIBLE          0x10000000
#define WS_CLIPCHILDREN     0x02000000
#define WS_CLIPSIBLINGS     0x04000000
#define WS_BORDER           0x00800000
#define WS_TABSTOP          0x00010000
#define WS_GROUP            0x00020000
#define WS_VSCROLL          0x00200000
#define WS_HSCROLL          0x00100000
#define WS_EX_CLIENTEDGE    0x00000200
#define WS_EX_APPWINDOW     0x00040000
#define WS_EX_DLGMODALFRAME 0x00000001
#define CW_USEDEFAULT       0x80000000

/* ---------- 控件样式 ---------- */
#define BS_PUSHBUTTON       0x00000000
#define BS_AUTOCHECKBOX     0x00000003
#define CBS_DROPDOWNLIST    0x0003
#define CBS_HASSTRINGS      0x0200
#define ES_AUTOHSCROLL      0x0080
#define ES_NUMBER           0x2000
#define ES_READONLY         0x0800
#define SS_LEFT             0x00000000

/* ---------- 控件类名（宽字符字面量由源码给出，这里只给长度便于比对） ---------- */
#define CLS_BUTTON    L"BUTTON"
#define CLS_STATIC    L"STATIC"
#define CLS_EDIT      L"EDIT"
#define CLS_COMBOBOX  L"COMBOBOX"
#define CLS_TRACKBAR  L"msctls_trackbar32"
#define CLS_STATUSBAR L"msctls_statusbar32"
#define CLS_PROGRESS  L"msctls_progress32"

/* ---------- 菜单 API ---------- */
#define MF_STRING     0x00000000
#define MF_POPUP      0x00000010
#define MF_SEPARATOR  0x00000800
#define MF_CHECKED    0x00000008
#define MF_UNCHECKED  0x00000000
#define MF_GRAYED     0x00000001
#define MF_ENABLED    0x00000000
#define MF_BYCOMMAND  0x00000000    /* CheckMenuItem：按命令 ID 找菜单项 */

/* ---------- MessageBox ---------- */
#define MB_OK                0x00000000
#define MB_YESNO             0x00000004
#define MB_ICONERROR         0x00000010
#define MB_ICONWARNING       0x00000030
#define MB_ICONINFORMATION   0x00000040
#define IDYES                6

/* ---------- 轨道条（trackbar）消息 ---------- */
#define TBM_SETRANGE    0x0406      /* WM_USER+6：设置范围（lParam=MAKELONG(min,max)） */
#define TBM_SETPOS      0x0405      /* WM_USER+5：wParam=TRUE 时重绘 */
#define TBM_GETPOS      0x0400      /* WM_USER：取当前位置 */
#define TBM_SETTICFREQ  0x0414      /* WM_USER+20：刻度间隔 */
#define TBM_SETPAGESIZE 0x0413      /* WM_USER+19：PageUp/PageDown 步长 */
#define TBM_SETLINESIZE 0x0412      /* WM_USER+18：方向键步长 */
#define TBM_SETRANGEMAX 0x0408      /* WM_USER+8 */
#define TBM_SETRANGEMIN 0x0407      /* WM_USER+7 */

/* ---------- 进度条消息 ---------- */
#define PBM_SETRANGE32  0x0406      /* WM_USER+6：32 位范围 */
#define PBM_SETPOS      0x0402      /* WM_USER+2：设置进度 */
#define PBM_SETSTEP     0x0404      /* WM_USER+4 */

/* ---------- 状态栏消息 ---------- */
#define SB_SETPARTS     0x0404      /* WM_USER+4：设置分栏 */
#define SB_SETTEXTW     0x040B      /* WM_USER+11：设置某栏文字 */
#define SBT_NOBORDERS   0x0100      /* 该栏不画边框 */

/* ---------- 打开/保存文件对话框 ---------- */
#define OFN_HIDEREADONLY    0x00000004
#define OFN_OVERWRITEPROMPT 0x00000002
#define OFN_PATHMUSTEXIST   0x00000800
#define OFN_FILEMUSTEXIST   0x00001000
#define OFN_NOCHANGEDIR     0x00000008
#define OFN_EXPLORER        0x00080000

/* ---------- 进程创建 ---------- */
#define CREATE_NO_WINDOW     0x08000000
#define STARTF_USESTDHANDLES 0x00000100
#define STARTF_USESHOWWINDOW 0x00000001
#define SW_HIDE              0
#define SW_SHOWNORMAL        1
#define INFINITE_MS          0xFFFFFFFF
#define WAIT_OBJECT_0        0
#define WAIT_TIMEOUT         258

/* ---------- 文件 ---------- */
#define GENERIC_READ          0x80000000
#define GENERIC_WRITE         0x40000000
#define FILE_SHARE_READ       0x00000001
#define FILE_SHARE_WRITE      0x00000002
#define OPEN_EXISTING         3
#define CREATE_ALWAYS         2
#define FILE_ATTRIBUTE_NORMAL 0x00000080
#define INVALID_HANDLE_VALUE  -1
#define INVALID_FILE_ATTRIBUTES 0xFFFFFFFF
#define FILE_ATTRIBUTE_DIRECTORY 0x00000010
#define FILE_BEGIN            0
#define FILE_TYPE_CHAR        0x0002
#define FILE_TYPE_DISK        0x0001
#define FILE_TYPE_PIPE        0x0003
#define STD_OUTPUT_HANDLE     -11
#define STD_ERROR_HANDLE      -12
#define ATTACH_PARENT_PROCESS -1

/* ---------- 注册表（记忆 ffmpeg 路径） ---------- */
#define HKEY_CURRENT_USER     0x80000001
#define KEY_READ              0x00020019
#define KEY_WRITE             0x00020006
#define REG_SZ                1
#define REG_OPTION_NON_VOLATILE 0

/* ---------- 结构体字节偏移（x64） ---------- */
/* STARTUPINFOW：CreateProcessW 的输入，注意 x64 下指针占 8 字节，总长 104 */
#define SI_cb            0
#define SI_lpReserved    8
#define SI_lpDesktop     16
#define SI_lpTitle       24
#define SI_dwFlags       60
#define SI_wShowWindow   64
#define SI_hStdInput     80
#define SI_hStdOutput    88
#define SI_hStdError     96
#define SI_SIZE          104

/* PROCESS_INFORMATION：hProcess/hThread/两个 DWORD */
#define PI_hProcess      0
#define PI_hThread       8
#define PI_dwProcessId   16
#define PI_dwThreadId    20
#define PI_SIZE          24

/* SECURITY_ATTRIBUTES：CreatePipe 用来让子进程继承管道句柄 */
#define SA_nLength       0
#define SA_lpSecurityDescriptor 8
#define SA_bInheritHandle 16
#define SA_SIZE          24

/* BITMAPINFOHEADER：StretchDIBits 需要，24 位、负高度表示自上而下 */
#define BIH_biSize        0
#define BIH_biWidth       4
#define BIH_biHeight      8
#define BIH_biPlanes      12
#define BIH_biBitCount    14
#define BIH_biCompression 16
#define BIH_biSizeImage   20
#define BIH_SIZE          40

/* WNDCLASSEXW */
#define WCE_cbSize        0
#define WCE_style         4
#define WCE_lpfnWndProc   8
#define WCE_cbClsExtra    16
#define WCE_cbWndExtra    20
#define WCE_hInstance     24
#define WCE_hIcon         32
#define WCE_hCursor       40
#define WCE_hbrBackground 48
#define WCE_lpszMenuName  56
#define WCE_lpszClassName 64
#define WCE_hIconSm       72
#define WCE_SIZE          80

/* PAINTSTRUCT（只用得到 hdc 和 rcPaint） */
#define PS_hdc            0
#define PS_fErase         8
#define PS_rcPaint        12
#define PS_SIZE           72

/* MSG */
#define MSG_hwnd          0
#define MSG_message       8
#define MSG_wParam        16
#define MSG_lParam        24
#define MSG_time          32
#define MSG_pt            36
#define MSG_SIZE          48

/* RECT */
#define RC_left   0
#define RC_top    4
#define RC_right  8
#define RC_bottom 12

/* DROPFILES：拖放消息 lParam 指向它，fWide=1 表示后面是宽字符路径 */
#define DF_pFiles  0
#define DF_fWide   16

/* OPENFILENAMEW（x64 共 152 字节） */
#define OFN_lStructSize      0
#define OFN_hwndOwner        8
#define OFN_hInstance        16
#define OFN_lpstrFilter      24
#define OFN_lpstrCustomFilter 32
#define OFN_nMaxCustFilter   40
#define OFN_nFilterIndex     44
#define OFN_lpstrFile        48
#define OFN_nMaxFile         56
#define OFN_lpstrFileTitle   64
#define OFN_nMaxFileTitle    72
#define OFN_lpstrInitialDir  80
#define OFN_lpstrTitle       88
#define OFN_Flags            96
#define OFN_nFileOffset      100
#define OFN_nFileExtension   102
#define OFN_lpstrDefExt      104
#define OFN_lCustData        112
#define OFN_lpfnHook         120
#define OFN_lpTemplateName   128
#define OFN_SIZE             152

/* GdiplusStartupInput（GDI+ 初始化结构，共 24 字节） */
#define GPI_GdiplusVersion           0
#define GPI_DebugEventCallback       8
#define GPI_SuppressBackgroundThread 16
#define GPI_SuppressExternalCodecs   20
#define GPI_SIZE                     24

/* BitmapData（锁定位图后拿到的像素信息，共 32 字节） */
#define BD_Width        0
#define BD_Height       4
#define BD_Stride       8
#define BD_PixelFormat  12
#define BD_Scan0        16
#define BD_SIZE         32

/* ImageCodecInfo（枚举编码器，共 96 字节；MimeType 在偏移 56） */
#define ICI_Clsid       0
#define ICI_FormatID    16
#define ICI_CodecName   32
#define ICI_DllName     40
#define ICI_FilenameExtension 48
#define ICI_MimeType    56
#define ICI_SIZE        96

/* GpRect（GDI+ 矩形，四个 32 位整数） */
#define GPR_X       0
#define GPR_Y       4
#define GPR_Width   8
#define GPR_Height  12
#define GPR_SIZE    16

/* PixelFormat 常量（GDI+ 定义） */
#define PIXFMT_24BPP_RGB   0x00021808
#define PIXFMT_32BPP_ARGB  0x0026200A

/* ImageLockModeRead */
#define IMAGE_LOCK_READ 1

/* ---------- 浮点常量索引（xu_data.S 里 xu_consts 表的槽位，单位 4 字节） ---------- */
#define FC_0          0            /* 0.0 */
#define FC_1          1            /* 1.0 */
#define FC_0255       2            /* 255.0 */
#define FC_WR         3            /* 0.2126 */
#define FC_WG         4            /* 0.7152 */
#define FC_WB         5            /* 0.0722 */
#define FC_026        6            /* 0.26（前景提亮量） */
#define FC_1E6        7            /* 1e-6 */
#define FC_05         8            /* 0.5（四舍五入用） */
#define FC_098        9            /* 0.98（帧数容差） */
#define FC_0015       10           /* 0.015（时长容差 1.5%） */
#define FC_COUNT      12           /* 常量槽位数（留 1 个余量） */

/* ---------- 应用状态机 ---------- */
#define ST_STOP       0            /* 停止 */
#define ST_PLAY       1            /* 正在播放 */
#define ST_PAUSE      2            /* 已暂停 */

/* ---------- 导出结果码 ---------- */
#define EXP_RUNNING   0            /* 导出进行中 */
#define EXP_OK        1            /* 导出成功 */
#define EXP_FAIL      2            /* 导出失败 */
#define EXP_CANCEL    3            /* 用户取消 */

/* ---------- 编码器偏好 ---------- */
#define ENC_AUTO      0
#define ENC_CPU       1
#define ENC_NVENC     2
#define ENC_QSV       3
#define ENC_AMF       4

/* ---------- 布局尺寸（右侧控制面板固定在右边，宽度 330） ---------- */
#define UI_PANEL_W    330
#define UI_STATUS_H   26
#define UI_MIN_W      900
#define UI_MIN_H      600

/* ---------- 界面补充常量（建窗口/控件/画布时用，数值全部来自 MSDN） ---------- */
#define SW_SHOW              5      /* ShowWindow：正常显示 */
#define SW_SHOWDEFAULT       10     /* WinMain 传来的 nCmdShow 常用值 */
#define WS_POPUP             0x80000000
#define WS_CAPTION           0x00C00000
#define WS_SYSMENU           0x00080000
#define WS_MINIMIZEBOX       0x00020000
#define WS_MAXIMIZEBOX       0x00010000
#define WS_EX_STATICEDGE     0x00020000
#define WS_EX_TOPMOST        0x00000008
#define GWL_STYLE            -16    /* GetWindowLongW 的索引 */
#define GWL_EXSTYLE          -20
#define GWLP_USERDATA        -21
#define SM_CXSCREEN          0      /* GetSystemMetrics：屏幕宽 */
#define SM_CYSCREEN          1      /* 屏幕高 */
#define COLOR_WINDOW         5      /* 系统窗口背景色索引 */
#define DIB_RGB_COLORS       0      /* StretchDIBits：像素为 RGB 三元组 */
#define SRCCOPY              0x00CC0020  /* 光栅操作：直接拷贝 */
#define IDC_ARROW            32512  /* 标准箭头光标资源 ID */
#define DEFAULT_GUI_FONT     17     /* GetStockObject：系统默认界面字体 */
#define VK_SPACE             0x20   /* 空格键 */
#define VK_RETURN            0x0D
#define VK_ESCAPE            0x1B
#define FVIRTKEY             0x01   /* ACCEL.fVirt：是虚拟键 */
#define FCONTROL             0x08   /* ACCEL.fVirt：需要按 Ctrl */
#define CB_ADDSTRING         0x0143 /* 下拉框：追加一项 */
#define CB_SETCURSEL         0x014E /* 下拉框：选中第 n 项 */
#define CB_GETCURSEL         0x0147 /* 下拉框：取当前选中项 */
#define CB_RESETCONTENT      0x014B
#define EM_SETLIMITTEXT      0x00C5 /* 编辑框：限制字符数 */
#define WM_SETTEXT           0x000C
#define WM_GETTEXT           0x000D
#define WM_GETTEXTLENGTH     0x000E
#define WM_ENABLE            0x000A
#define WM_SHOWWINDOW        0x0018
#define WM_CTLCOLOREDIT      0x0133
#define WM_USER              0x0400
#define TBS_HORZ             0x0000 /* 轨道条：水平 */
#define TBS_AUTOTICKS        0x0001 /* 轨道条：自动刻度 */
#define BS_GROUPBOX          0x00000007
#define BS_DEFPUSHBUTTON     0x00000001
#define SS_CENTER            0x00000001
#define SS_RIGHT             0x00000002
#define SS_CENTERIMAGE       0x00000200
#define ES_MULTILINE         0x00000004
#define CBS_AUTOHSCROLL      0x0040
#define WS_DISABLED          0x08000000
#define ICC_BAR_CLASSES      0x00000004  /* InitCommonControlsEx：状态栏/轨道条 */
#define ICC_PROGRESS_CLASS   0x00000020  /* 进度条 */
#define TBM_GETPTICS         0x0408
#define TBM_SETBUDDY         0x0409
#define TBM_GETNUMTICS       0x0410
#define SB_GETTEXTLENGTHW    0x040C
#define SB_SETICON           0x040F
#define EM_SETSEL            0x00B1
#define BST_CHECKED 1


#endif /* XU_DEFS_H */