/* 徐某 ASCII 视频工坊 · 通用单文件启动器（C / Win32）
   作用：把 zip 负载（程序 + FFmpeg + 运行时）嵌进 exe，首次运行时解压到
   exe 同级的唯一文件夹，然后启动真正的程序。满足"单文件 + 只释放到同级新文件夹"的要求。
   负载与名字由构建时生成的 sfx_config.h 指定，多个语言版本共用这一份启动器。 */
#define WIN32_LEAN_AND_MEAN /* 减小 Windows 头体积 */
#define _CRT_SECURE_NO_WARNINGS /* 允许使用标准函数 */
#include <windows.h> /* Win32 API */
#include <commctrl.h> /* 进度条控件 */
#include <stdio.h> /* 文件操作 */
#include <string.h> /* 字符串 */
#include <stdlib.h> /* 内存 */
#include "miniz.h" /* 纯 C 的 zip 解压库（公共领域） */
#include "sfx_config.h" /* 版本相关的名字与入口（构建时生成） */

#define IDR_PAYLOAD 101 /* 资源编号：zip 负载 */
#define IDC_LABEL 1001 /* 进度文字控件 */
#define IDC_BAR 1002 /* 进度条控件 */

static HWND g_label = NULL; /* 状态文字 */
static HWND g_bar = NULL; /* 进度条 */

/* 取 exe 所在目录（末尾带反斜杠） */
static void exe_dir(wchar_t* out, DWORD cap)
{
    GetModuleFileNameW(NULL, out, cap); /* 当前 exe 全路径 */
    wchar_t* p = wcsrchr(out, L'\\'); /* 找最后一个反斜杠 */
    if (p) p[1] = 0; /* 截断到目录 */
}

/* 递归创建目录（支持多级） */
static void make_dirs(const wchar_t* path)
{
    wchar_t tmp[MAX_PATH * 2]; /* 临时缓冲 */
    wcsncpy(tmp, path, MAX_PATH * 2 - 1); /* 复制 */
    tmp[MAX_PATH * 2 - 1] = 0; /* 终止 */
    for (wchar_t* p = tmp + 3; *p; ++p)
    {
        /* 从盘符后开始（跳过 C:\） */
        if (*p == L'\\' || *p == L'/')
        {
            /* 遇到分隔符 */
            wchar_t c = *p;
            *p = 0; /* 临时截断 */
            CreateDirectoryW(tmp, NULL); /* 建这一级 */
            *p = c; /* 还原 */
        }
    }
    CreateDirectoryW(tmp, NULL); /* 建最后一级 */
}

/* UTF-8 转宽字符 */
static void utf8_to_w(const char* s, wchar_t* out, int cap)
{
    MultiByteToWideChar(CP_UTF8, 0, s, -1, out, cap); /* 转换 */
    out[cap - 1] = 0; /* 终止 */
}

/* 更新进度界面（抽取时调用） */
static void set_progress(int percent, const wchar_t* text)
{
    if (g_label) SetWindowTextW(g_label, text); /* 文字 */
    if (g_bar) SendMessageW(g_bar, PBM_SETPOS, (WPARAM)percent, 0); /* 进度 */
    MSG msg; /* 消息 */
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
    {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    } /* 保持界面响应 */
}

/* 进度窗口的消息处理 */
static LRESULT CALLBACK wnd_proc(HWND h, UINT m, WPARAM w, LPARAM l)
{
    switch (m)
    {
    /* 分支 */
    case WM_CREATE: /* 创建 */
        g_label = CreateWindowW(L"STATIC", L"正在准备运行环境，请稍候…", WS_CHILD | WS_VISIBLE, 18, 16, 420, 24, h,
                                (HMENU)IDC_LABEL, NULL, NULL); /* 文字 */
        g_bar = CreateWindowW(PROGRESS_CLASSW, NULL, WS_CHILD | WS_VISIBLE, 18, 48, 420, 20, h, (HMENU)IDC_BAR, NULL,
                              NULL); /* 进度条 */
        SendMessageW(g_bar, PBM_SETRANGE32, 0, 100); /* 范围 */
        return 0; /* 成功 */
    case WM_CLOSE: return 0; /* 抽取期间不允许关闭 */
    case WM_DESTROY: PostQuitMessage(0);
        return 0; /* 退出 */
    }
    return DefWindowProcW(h, m, w, l); /* 默认 */
}

/* 创建进度窗口 */
static HWND create_window(void)
{
    WNDCLASSW wc; /* 窗口类 */
    memset(&wc, 0, sizeof(wc)); /* 清零 */
    wc.lpfnWndProc = wnd_proc; /* 过程 */
    wc.hInstance = GetModuleHandleW(NULL); /* 实例 */
    wc.hCursor = LoadCursor(NULL, IDC_ARROW); /* 光标 */
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1); /* 背景 */
    wc.lpszClassName = L"XyxSfxWindow"; /* 类名 */
    RegisterClassW(&wc); /* 注册 */
    HWND h = CreateWindowW(L"XyxSfxWindow", L"" APP_TITLE_W, WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU, /* 样式 */
                           CW_USEDEFAULT, CW_USEDEFAULT, 480, 130, NULL, NULL, wc.hInstance, NULL); /* 创建 */
    ShowWindow(h, SW_SHOW);
    UpdateWindow(h); /* 显示 */
    return h; /* 返回 */
}

/* 解压内嵌 zip 到目标目录 */
static int extract_payload(const wchar_t* dest)
{
    HRSRC res = FindResourceW(NULL, MAKEINTRESOURCEW(IDR_PAYLOAD), MAKEINTRESOURCEW(10)); /* 找资源 */
    if (!res) return 1; /* 没有负载 */
    DWORD size = SizeofResource(NULL, res); /* 大小 */
    HGLOBAL glob = LoadResource(NULL, res); /* 载入 */
    if (!glob) return 2; /* 失败 */
    const void* data = LockResource(glob); /* 指针 */
    mz_zip_archive zip; /* 解压器 */
    memset(&zip, 0, sizeof(zip)); /* 清零 */
    if (!mz_zip_reader_init_mem(&zip, data, size, 0)) return 3; /* 初始化 */
    mz_uint count = mz_zip_reader_get_num_files(&zip); /* 文件数 */
    for (mz_uint i = 0; i < count; ++i)
    {
        /* 逐个文件 */
        mz_zip_archive_file_stat st; /* 状态 */
        if (!mz_zip_reader_file_stat(&zip, i, &st))
        {
            mz_zip_reader_end(&zip);
            return 4;
        } /* 读取失败 */
        wchar_t rel[MAX_PATH * 2]; /* 相对路径 */
        utf8_to_w(st.m_filename, rel, MAX_PATH * 2); /* 转宽字符 */
        for (wchar_t* p = rel; *p; ++p) if (*p == L'/') *p = L'\\'; /* 统一分隔符 */
        wchar_t full[MAX_PATH * 3]; /* 全路径 */
        _snwprintf(full, MAX_PATH * 3, L"%s\\%s", dest, rel); /* 拼接（dest 不带反斜杠，补一个） */
        full[MAX_PATH * 3 - 1] = 0; /* 终止 */
        if (mz_zip_reader_is_file_a_directory(&zip, i))
        {
            make_dirs(full);
            continue;
        } /* 目录 */
        wchar_t parent[MAX_PATH * 3]; /* 父目录 */
        wcsncpy(parent, full, MAX_PATH * 3);
        parent[MAX_PATH * 3 - 1] = 0; /* 复制 */
        wchar_t* slash = wcsrchr(parent, L'\\');
        if (slash)
        {
            *slash = 0;
            make_dirs(parent);
        } /* 建父目录 */
        size_t out_size = 0; /* 输出大小 */
        void* buf = mz_zip_reader_extract_to_heap(&zip, i, &out_size, 0); /* 解到内存 */
        if (!buf)
        {
            mz_zip_reader_end(&zip);
            return 5;
        } /* 失败 */
        HANDLE h = CreateFileW(full, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL); /* 创建文件 */
        if (h != INVALID_HANDLE_VALUE)
        {
            DWORD wrote = 0;
            WriteFile(h, buf, (DWORD)out_size, &wrote, NULL);
            CloseHandle(h);
        } /* 写入 */
        mz_free(buf); /* 释放 */
        wchar_t msg[512]; /* 提示 */
        _snwprintf(msg, 512, L"正在解压 %s", rel); /* 文案 */
        msg[511] = 0; /* 终止 */
        set_progress((int)((i + 1) * 100 / (count ? count : 1)), msg); /* 更新 */
    }
    mz_zip_reader_end(&zip); /* 结束 */
    return 0; /* 成功 */
}

/* 读取文件第一行（用于显示错误） */
static void run_app(const wchar_t* runtime)
{
    wchar_t cmd[MAX_PATH * 4]; /* 命令行 */
    _snwprintf(cmd, MAX_PATH * 4, L"\"%s\\%s\" " PRE_ARGS_W, runtime, ENTRY_CMD_W); /* 入口 + 固定参数（补路径分隔符） */
    int n = (int)wcslen(cmd); /* 当前长度 */
    const wchar_t* extra = GetCommandLineW(); /* 原始命令行 */
    if (extra && *extra)
    {
        /* 有参数 */
        const wchar_t* p = extra; /* 游标 */
        if (*p == L'"')
        {
            ++p;
            while (*p && *p != L'"') ++p;
            if (*p) ++p;
        } /* 跳过 exe 路径（带引号） */
        else { while (*p && *p != L' ') ++p; } /* 跳过 exe 路径（无引号） */
        if (*p && n < MAX_PATH * 4 - 2)
        {
            cmd[n++] = L' ';
            cmd[n] = 0;
            _snwprintf(cmd + n, MAX_PATH * 4 - n, L"%s", p);
        } /* 追加参数（如 --probe） */
    }
    wchar_t logp[MAX_PATH * 3];
    _snwprintf(logp, MAX_PATH * 3, L"%s\\last_cmd.txt", runtime); /* 调试日志 */
    HANDLE lh = CreateFileW(logp, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL); /* 打开 */
    if (lh != INVALID_HANDLE_VALUE)
    {
        DWORD w2 = 0;
        WriteFile(lh, cmd, (DWORD)(wcslen(cmd) * sizeof(wchar_t)), &w2, NULL);
        CloseHandle(lh);
    } /* 写入命令 */
    STARTUPINFOW si;
    PROCESS_INFORMATION pi; /* 启动信息 */
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si); /* 清零 */
    if (CreateProcessW(NULL, cmd, NULL, NULL, FALSE, 0, NULL, runtime, &si, &pi))
    {
        /* 启动 */
        CloseHandle(pi.hThread); /* 关闭线程句柄 */
        CloseHandle(pi.hProcess); /* 关闭进程句柄（不等待，启动器退出） */
    }
    else
    {
        /* 失败 */
        MessageBoxW(NULL, L"启动失败，请确认解压目录完整。", APP_TITLE_W, MB_ICONERROR); /* 提示 */
    }
}

/* 入口 */
int WINAPI WinMain(HINSTANCE inst, HINSTANCE prev, LPSTR cmd, int show)
{
    (void)inst;
    (void)prev;
    (void)cmd;
    (void)show; /* 未使用参数 */
    wchar_t dir[MAX_PATH]; /* exe 目录 */
    exe_dir(dir, MAX_PATH); /* 取目录 */
    wchar_t runtime[MAX_PATH * 2]; /* 运行时目录 */
    _snwprintf(runtime, MAX_PATH * 2, L"%s%s", dir, RUNTIME_NAME_W); /* 拼接 */
    runtime[MAX_PATH * 2 - 1] = 0; /* 终止 */
    wchar_t marker[MAX_PATH * 3]; /* 完成标记 */
    _snwprintf(marker, MAX_PATH * 3, L"%s\\%s", runtime, MARKER_NAME_W); /* 拼接 */
    marker[MAX_PATH * 3 - 1] = 0; /* 终止 */
    if (GetFileAttributesW(marker) == INVALID_FILE_ATTRIBUTES)
    {
        /* 首次运行 */
        InitCommonControls(); /* 初始化控件 */
        HWND w = create_window(); /* 进度窗口 */
        make_dirs(runtime); /* 建目录 */
        set_progress(0, L"正在准备运行环境，请稍候…"); /* 初始提示 */
        int ok = extract_payload(runtime); /* 解压 */
        if (ok == 0)
        {
            /* 成功 */
            HANDLE h = CreateFileW(marker, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
            /* 写标记 */
            if (h != INVALID_HANDLE_VALUE) CloseHandle(h); /* 关闭 */
        }
        else
        {
            /* 失败 */
            wchar_t msg[256];
            _snwprintf(msg, 256, L"解压失败（代码 %d），请检查磁盘空间与权限。", ok); /* 文案 */
            MessageBoxW(w, msg, APP_TITLE_W, MB_ICONERROR); /* 提示 */
            DestroyWindow(w); /* 关窗 */
            return 1; /* 失败 */
        }
        DestroyWindow(w); /* 关窗 */
    }
    run_app(runtime); /* 启动程序 */
    return 0; /* 成功 */
}