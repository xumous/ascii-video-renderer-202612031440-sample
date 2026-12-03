/* ============================================================================
 * xu_media.c —— 媒体工具层实现
 *
 * 三段内容：
 *   1. ffmpeg/ffprobe/ffplay 定位（环境变量 → 注册表 → 程序目录 → 常见路径 → PATH）
 *   2. 子进程 + 匿名管道（播放解码、导出双管道、同步探测都靠它）
 *   3. GDI+ C 接口读图/存图（PNG/JPEG）
 *
 * 难点说明：
 *   * CreateProcessW 要“一整条命令行字符串”，所以所有参数都先拼好；路径一律
 *     用双引号包住，防止“C:\Program Files\...”这类空格把参数拆散。
 *   * 匿名管道的读端必须 SetHandleInformation(HANDLE_FLAG_INHERIT,0)，否则子
 *     进程会继承读端，父进程永远等不到 EOF（管道写端一直有人持有）。
 *   * 长视频导出的 stderr 必须写文件：如果把 stderr 接到管道却不读，几小时后
 *     管道缓冲写满，ffmpeg 会卡死在写日志上，看起来就像“导出莫名中断”。
 * ==========================================================================*/
#include "xu_media.h"

#include <gdiplus.h>
#include <stdarg.h>

/* 注册表位置：用户手动定位过 ffmpeg 就记在这里，下次启动优先使用。 */
#define XU_REG_KEY  L"Software\\XuMou\\XyxAscii"
#define XU_REG_VAL  L"FfmpegPath"

/* ---------------------------------------------------------------------------
 * 小工具：把格式化出来的参数串交给 xu_run_capture
 * ------------------------------------------------------------------------*/

/* 清空三件套。 */
void xu_tools_clear(XuTools* t)
{
    /* 全是定长数组，直接置空即可。 */
    if (t == NULL) { return; }
    t->ffmpeg[0] = 0;
    t->ffprobe[0] = 0;
    t->ffplay[0] = 0;
    t->ok = 0;
}

/* 在某个目录里找 name.exe，找到就写进 out 并返回 1。 */
static int find_in_dir(const wchar_t* dir, const wchar_t* name, wchar_t* out, int cap)
{
    /* 目录为空说明这一层次不存在，直接跳过。 */
    if (dir == NULL || dir[0] == 0) { return 0; }
    /* 拼绝对路径。 */
    wchar_t path[XU_PATH_MAX];
    if (!xu_path_join(path, XU_PATH_MAX, dir, name)) { return 0; }
    /* 必须是真实存在的普通文件。 */
    if (!xu_file_exists(path)) { return 0; }
    /* 拷贝结果。 */
    wcsncpy(out, path, (size_t)cap - 1);
    out[cap - 1] = 0;
    return 1;
}

/* 从注册表读上次记住的 ffmpeg 路径；成功返回 1。 */
static int reg_read_ffmpeg(wchar_t* out, int cap)
{
    /* 打开我们自己的键（只读）。 */
    HKEY key = NULL;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, XU_REG_KEY, 0, KEY_READ, &key) != ERROR_SUCCESS) { return 0; }
    /* 值类型（REG_SZ）与字节长度，注册表 API 需要这两个输出参数。 */
    DWORD type = 0;
    DWORD bytes = (DWORD)(sizeof(wchar_t) * (size_t)cap);
    /* 读字符串值。 */
    LONG r = RegQueryValueExW(key, XU_REG_VAL, NULL, &type, (LPBYTE)out, &bytes);
    /* 用完即关，避免句柄泄漏。 */
    RegCloseKey(key);
    /* 必须是 REG_SZ 且读成功。 */
    if (r != ERROR_SUCCESS || type != REG_SZ) { return 0; }
    /* 手工保证结尾 0（值被破坏时也不至于跑飞）。 */
    out[cap - 1] = 0;
    return 1;
}

/* 把用户选定的 ffmpeg 路径写进注册表，下次启动直接用它。 */
static void reg_write_ffmpeg(const wchar_t* path)
{
    /* 创建/打开键。 */
    HKEY key = NULL;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, XU_REG_KEY, 0, NULL, 0,
                        KEY_WRITE, NULL, &key, NULL) != ERROR_SUCCESS) { return; }
    /* 以 REG_SZ 写入（字节数含结尾 0）。 */
    DWORD bytes = (DWORD)((wcslen(path) + 1) * sizeof(wchar_t));
    RegSetValueExW(key, XU_REG_VAL, 0, REG_SZ, (const BYTE*)path, bytes);
    /* 关闭键。 */
    RegCloseKey(key);
}

/* 在 PATH 里搜索可执行文件。 */
static int find_in_path(const wchar_t* name, wchar_t* out, int cap)
{
    /* SearchPathW 会按 PATH 顺序查找，并支持 .exe 后缀补全。 */
    DWORD n = SearchPathW(NULL, name, NULL, (DWORD)cap, out, NULL);
    /* 返回 0 表示没找到；超过容量表示被截断。 */
    if (n == 0 || n >= (DWORD)cap) { return 0; }
    return 1;
}

/* 主定位流程。 */
void xu_tools_init(XuTools* t)
{
    /* 先清空，保证失败时是一组空串而不是随机值。 */
    xu_tools_clear(t);
    if (t == NULL) { return; }

    /* 候选目录数组：最多 16 个，够容纳所有常见布局。 */
    wchar_t dirs[16][XU_PATH_MAX];
    int nd = 0;
    /* 程序目录（单文件版解压后就是 <exe名>_runtime）。 */
    wchar_t exeDir[XU_PATH_MAX];
    xu_exe_dir(exeDir, XU_PATH_MAX);

    /* 第一优先：环境变量 XU_FFMPEG（可以指目录，也可以直接指 ffmpeg.exe）。 */
    wchar_t envBuf[XU_PATH_MAX];
    DWORD envLen = GetEnvironmentVariableW(L"XU_FFMPEG", envBuf, (DWORD)XU_PATH_MAX);
    if (envLen > 0 && envLen < (DWORD)XU_PATH_MAX)
    {
        /* 指向文件时取它所在目录。 */
        if (xu_file_exists(envBuf))
        {
            xu_path_dirname(envBuf, dirs[nd++], XU_PATH_MAX);
        }
        else
        {
            /* 指向目录时直接用。 */
            wcsncpy(dirs[nd++], envBuf, XU_PATH_MAX);
            dirs[nd - 1][XU_PATH_MAX - 1] = 0;
        }
    }

    /* 第二优先：注册表里记住的路径（用户上次手动定位成功的目录）。 */
    wchar_t regPath[XU_PATH_MAX];
    if (reg_read_ffmpeg(regPath, XU_PATH_MAX) && xu_file_exists(regPath))
    {
        /* 只取目录部分，后面按 ffmpeg/ffprobe/ffplay 三个名字去找。 */
        xu_path_dirname(regPath, dirs[nd++ % 16], XU_PATH_MAX);
    }

    /* 第三优先：随包分发的几种目录布局（构建脚本把 ffmpeg 放在这里）。 */
    wcsncpy(dirs[nd++ % 16], exeDir, XU_PATH_MAX);
    wchar_t sub[XU_PATH_MAX];
    /* exe 同级 ffmpeg 目录。 */
    xu_path_join(sub, XU_PATH_MAX, exeDir, L"ffmpeg");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);
    /* ffmpeg\bin（某些发行版的布局）。 */
    xu_path_join(sub, XU_PATH_MAX, exeDir, L"ffmpeg\\bin");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);
    /* exe 同级 bin 目录。 */
    xu_path_join(sub, XU_PATH_MAX, exeDir, L"bin");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);
    /* 开发态：exe 在 build/ 里，ffmpeg 在上一级。 */
    wchar_t parent[XU_PATH_MAX];
    xu_path_dirname(exeDir, parent, XU_PATH_MAX);
    xu_path_join(sub, XU_PATH_MAX, parent, L"ffmpeg");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);
    xu_path_join(sub, XU_PATH_MAX, parent, L"ffmpeg\\bin");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);
    xu_path_join(sub, XU_PATH_MAX, parent, L"bin");
    wcsncpy(dirs[nd++ % 16], sub, XU_PATH_MAX);

    /* 第四优先：常见安装目录（Windows 上 ffmpeg 常被手动解压到这两个位置）。 */
    wcsncpy(dirs[nd++ % 16], L"C:\\ffmpeg\\bin", XU_PATH_MAX);
    wcsncpy(dirs[nd++ % 16], L"C:\\Program Files\\ffmpeg\\bin", XU_PATH_MAX);

    /* 逐个目录找 ffmpeg.exe，找到一个就够（三件套同目录，一起取）。 */
    for (int i = 0; i < nd && i < 16; ++i)
    {
        /* 找到就填进 t->ffmpeg 并跳出。 */
        if (find_in_dir(dirs[i], L"ffmpeg.exe", t->ffmpeg, XU_PATH_MAX)) { break; }
    }
    /* 目录里都没有，最后试系统 PATH。 */
    if (t->ffmpeg[0] == 0) { find_in_path(L"ffmpeg.exe", t->ffmpeg, XU_PATH_MAX); }

    /* 全都失败：ok=0，界面会提示用户手动定位。 */
    if (t->ffmpeg[0] == 0)
    {
        t->ok = 0;
        return;
    }

    /* 从 ffmpeg 所在目录取 ffprobe/ffplay，保证版本严格一致。 */
    wchar_t ffDir[XU_PATH_MAX];
    xu_path_dirname(t->ffmpeg, ffDir, XU_PATH_MAX);
    /* 同目录找不到再退回 PATH。 */
    if (!find_in_dir(ffDir, L"ffprobe.exe", t->ffprobe, XU_PATH_MAX))
    {
        /* 没有 ffprobe 也没关系，探测会自动用 ffmpeg -i 兜底。 */
        find_in_path(L"ffprobe.exe", t->ffprobe, XU_PATH_MAX);
    }
    /* ffplay 只用于播放声音，缺失时静音播放。 */
    if (!find_in_dir(ffDir, L"ffplay.exe", t->ffplay, XU_PATH_MAX))
    {
        find_in_path(L"ffplay.exe", t->ffplay, XU_PATH_MAX);
    }
    /* 标记可用。 */
    t->ok = 1;
}

/* 用户手动定位：校验 `ffmpeg -version` 后记住。 */
int xu_tools_set_ffmpeg(XuTools* t, const wchar_t* ffmpeg_path)
{
    /* 参数校验。 */
    if (t == NULL || ffmpeg_path == NULL || !xu_file_exists(ffmpeg_path)) { return 0; }
    /* 实跑一次 -version，能正常退出才算有效（防止用户选错文件）。 */
    char* out = NULL;
    DWORD rc = 0;
    if (!xu_run_capture(ffmpeg_path, L"-version", &out, 15000, &rc)) { return 0; }
    /* 释放输出缓冲。 */
    free(out);
    /* 退出码非 0 说明不是可用的 ffmpeg。 */
    if (rc != 0) { return 0; }
    /* 记住路径并重新解析三件套。 */
    reg_write_ffmpeg(ffmpeg_path);
    /* 用相对目录直接填 ffmpeg 路径，再走一遍同目录推导逻辑。 */
    wcsncpy(t->ffmpeg, ffmpeg_path, XU_PATH_MAX - 1);
    t->ffmpeg[XU_PATH_MAX - 1] = 0;
    /* 先清掉旧的 probe/play，避免拿到别的版本。 */
    t->ffprobe[0] = 0;
    t->ffplay[0] = 0;
    /* 取目录。 */
    wchar_t dir[XU_PATH_MAX];
    xu_path_dirname(t->ffmpeg, dir, XU_PATH_MAX);
    /* 同目录优先，找不到再 PATH。 */
    if (!find_in_dir(dir, L"ffprobe.exe", t->ffprobe, XU_PATH_MAX))
    {
        find_in_path(L"ffprobe.exe", t->ffprobe, XU_PATH_MAX);
    }
    if (!find_in_dir(dir, L"ffplay.exe", t->ffplay, XU_PATH_MAX))
    {
        find_in_path(L"ffplay.exe", t->ffplay, XU_PATH_MAX);
    }
    /* 生效。 */
    t->ok = 1;
    return 1;
}

/* ---------------------------------------------------------------------------
 * 子进程与管道
 * ------------------------------------------------------------------------*/

/* 启动子进程。 */
int xu_proc_spawn(XuProc* p, const wchar_t* exe, const wchar_t* cmdline,
                  int want_stdout, int want_stdin, const wchar_t* stderr_log)
{
    /* 先把结构体清零，失败时调用方看到的是一组空句柄。 */
    if (p == NULL) { return 0; }
    memset(p, 0, sizeof(*p));

    /* 管道安全属性：句柄可继承，子进程才拿得到。 */
    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = NULL;
    sa.bInheritHandle = TRUE;

    /* 管道两端的句柄，全初始化为空。 */
    HANDLE childOut = NULL, ourOut = NULL, childIn = NULL, ourIn = NULL;

    /* 需要读子进程 stdout：建立输出管道。 */
    if (want_stdout)
    {
        /* 64KB 缓冲：rawvideo 一帧可能上千字节，够用又不浪费。 */
        if (!CreatePipe(&ourOut, &childOut, &sa, 65536)) { return 0; }
        /* 读端不能被子进程继承，否则父进程读不到 EOF。 */
        SetHandleInformation(ourOut, HANDLE_FLAG_INHERIT, 0);
    }
    /* 需要写子进程 stdin：建立输入管道。 */
    if (want_stdin)
    {
        if (!CreatePipe(&childIn, &ourIn, &sa, 65536))
        {
            /* 失败要把已经建好的输出管道关掉，防止泄漏。 */
            if (ourOut) { CloseHandle(ourOut); }
            if (childOut) { CloseHandle(childOut); }
            return 0;
        }
        /* 写端不继承（只有子进程需要读端）。 */
        SetHandleInformation(ourIn, HANDLE_FLAG_INHERIT, 0);
    }

    /* NUL 设备：给不需要的 stdin/stdout 一个合法句柄，避免 STARTF_USESTDHANDLES 传空。 */
    HANDLE nul = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE,
                             FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
    /* stderr 目标默认是 NUL。 */
    HANDLE errh = nul;
    if (stderr_log != NULL && stderr_log[0] != 0)
    {
        /* 日志文件需要可继承，所以在 sa 上创建。 */
        errh = CreateFileW(stderr_log, GENERIC_WRITE, FILE_SHARE_READ, &sa,
                           CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        /* 创建失败就退回 NUL，宁可不记日志也不能让 ffmpeg 启动失败。 */
        if (errh == INVALID_HANDLE_VALUE) { errh = nul; }
    }

    /* 启动信息：指定三个标准句柄，窗口隐藏。 */
    STARTUPINFOW si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    /* 不需要 stdin 时给 NUL（ffmpeg 会立刻读到 EOF）。 */
    si.hStdInput = want_stdin ? childIn : nul;
    /* 不需要 stdout 时也丢给 NUL，防止 ffmpeg 往控制台写。 */
    si.hStdOutput = want_stdout ? childOut : nul;
    /* stderr 统一走日志/NUL。 */
    si.hStdError = errh;

    /* 命令行必须是可写缓冲：CreateProcessW 可能会就地修改它。 */
    wchar_t cmd[XU_CMD_MAX];
    /* 长度不够就失败返回（调用方拼的命令很短，实际不会触发）。 */
    if (cmdline == NULL || wcslen(cmdline) >= XU_CMD_MAX) { goto fail; }
    /* 拷贝命令行。 */
    wcsncpy(cmd, cmdline, XU_CMD_MAX - 1);
    cmd[XU_CMD_MAX - 1] = 0;

    /* 进程信息。 */
    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof(pi));
    /* CREATE_NO_WINDOW：GUI 程序启动控制台子进程时不弹黑框。 */
    if (!CreateProcessW(exe, cmd, NULL, NULL, TRUE,
                        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                        NULL, NULL, &si, &pi))
    {
        /* 启动失败（路径错、权限不足）交给调用方报错。 */
        goto fail;
    }

    /* 子进程已经拿到自己的副本，父进程这边的子端句柄要立刻关掉。 */
    if (childOut != NULL) { CloseHandle(childOut); }
    if (childIn != NULL) { CloseHandle(childIn); }
    /* NUL 与日志句柄也关掉（子进程已有副本）。 */
    if (nul != NULL && nul != INVALID_HANDLE_VALUE) { CloseHandle(nul); }
    if (errh != nul && errh != NULL && errh != INVALID_HANDLE_VALUE) { CloseHandle(errh); }

    /* 填结果。 */
    p->proc = pi.hProcess;
    p->thread = pi.hThread;
    p->out_read = ourOut;
    p->in_write = ourIn;
    p->pid = pi.dwProcessId;
    return 1;

fail:
    /* 统一清理所有可能已经创建的句柄。 */
    if (childOut != NULL) { CloseHandle(childOut); }
    if (ourOut != NULL) { CloseHandle(ourOut); }
    if (childIn != NULL) { CloseHandle(childIn); }
    if (ourIn != NULL) { CloseHandle(ourIn); }
    if (nul != NULL && nul != INVALID_HANDLE_VALUE) { CloseHandle(nul); }
    if (errh != nul && errh != NULL && errh != INVALID_HANDLE_VALUE) { CloseHandle(errh); }
    return 0;
}

/* 阻塞读满 n 字节：管道读会短读，必须循环。 */
size_t xu_read_full(HANDLE h, void* buf, size_t n)
{
    /* 没有可用句柄直接返回 0。 */
    if (h == NULL || h == INVALID_HANDLE_VALUE || buf == NULL || n == 0) { return 0; }
    /* 已读字节数。 */
    size_t got = 0;
    while (got < n)
    {
        /* 每次最多读 4GB（DWORD 上限），实际一帧只有几 KB。 */
        DWORD want = (DWORD)((n - got) > 0x7FFFFFFFu ? 0x7FFFFFFFu : (n - got));
        DWORD read = 0;
        /* ReadFile 在管道上会阻塞，直到有数据或对端关闭。 */
        if (!ReadFile(h, (unsigned char*)buf + got, want, &read, NULL)) { break; }
        /* 读到 0 字节 = 对端关闭（EOF）。 */
        if (read == 0) { break; }
        /* 累加。 */
        got += read;
    }
    return got;
}

/* 等待子进程结束。 */
int xu_proc_wait(XuProc* p, DWORD timeout_ms, DWORD* exit_code)
{
    /* 没有进程句柄说明已经回收过。 */
    if (p == NULL || p->proc == NULL || p->proc == INVALID_HANDLE_VALUE) { return 0; }
    /* timeout_ms=0 按“无限等待”处理（导出编码收尾可能几分钟）。 */
    DWORD ms = (timeout_ms == 0) ? INFINITE : timeout_ms;
    /* 等待。 */
    DWORD w = WaitForSingleObject(p->proc, ms);
    /* 超时/失败返回 0，调用方可以决定是否 kill。 */
    if (w != WAIT_OBJECT_0) { return 0; }
    /* 取退出码。 */
    DWORD code = 0;
    if (!GetExitCodeProcess(p->proc, &code)) { code = 0xFFFFFFFF; }
    /* 回填。 */
    if (exit_code != NULL) { *exit_code = code; }
    return 1;
}

/* 关闭所有句柄。 */
void xu_proc_close(XuProc* p)
{
    /* 空指针保护。 */
    if (p == NULL) { return; }
    /* 逐个关闭并置空，重复调用安全。 */
    if (p->out_read != NULL)
    {
        CloseHandle(p->out_read);
        p->out_read = NULL;
    }
    if (p->in_write != NULL)
    {
        CloseHandle(p->in_write);
        p->in_write = NULL;
    }
    if (p->thread != NULL)
    {
        CloseHandle(p->thread);
        p->thread = NULL;
    }
    if (p->proc != NULL)
    {
        CloseHandle(p->proc);
        p->proc = NULL;
    }
}

/* 强制结束并回收。 */
void xu_proc_kill(XuProc* p)
{
    /* 空指针保护。 */
    if (p == NULL) { return; }
    /* 进程还活着就 TerminateProcess（ffmpeg 被强杀不会损坏已关闭的输出）。 */
    if (p->proc != NULL && p->proc != INVALID_HANDLE_VALUE)
    {
        /* 先看是否已经退出，避免对已退出进程调用 Terminate。 */
        if (WaitForSingleObject(p->proc, 0) != WAIT_OBJECT_0)
        {
            /* 结束进程。 */
            TerminateProcess(p->proc, 1);
            /* 最多等 2 秒回收，避免僵尸进程。 */
            WaitForSingleObject(p->proc, 2000);
        }
    }
    /* 关掉管道，读线程会被唤醒并退出。 */
    if (p->out_read != NULL)
    {
        CloseHandle(p->out_read);
        p->out_read = NULL;
    }
    if (p->in_write != NULL)
    {
        CloseHandle(p->in_write);
        p->in_write = NULL;
    }
    /* 关闭线程/进程句柄。 */
    if (p->thread != NULL)
    {
        CloseHandle(p->thread);
        p->thread = NULL;
    }
    if (p->proc != NULL)
    {
        CloseHandle(p->proc);
        p->proc = NULL;
    }
}

/* ---------------------------------------------------------------------------
 * 同步执行并收集输出
 * ------------------------------------------------------------------------*/

/* 把管道内容一直读到 EOF，超时就杀进程。 */
static char* drain_pipe(XuProc* p, DWORD timeout_ms, DWORD* rc_out)
{
    /* 初始 8KB，不够再翻倍。 */
    size_t cap = 8192, len = 0;
    char* buf = (char*)malloc(cap);
    if (buf == NULL) { return NULL; }
    /* 起始时间用于超时判断。 */
    DWORD start = GetTickCount();
    for (;;)
    {
        /* 先看管道里有多少可读数据。 */
        DWORD avail = 0;
        if (!PeekNamedPipe(p->out_read, NULL, 0, NULL, &avail, NULL)) { break; }
        if (avail > 0)
        {
            /* 保证缓冲够大（留 1 字节给结尾 0）。 */
            if (len + avail + 1 > cap)
            {
                size_t ncap = cap;
                while (ncap < len + avail + 1) { ncap *= 2; }
                char* nb = (char*)realloc(buf, ncap);
                if (nb == NULL) { break; }
                buf = nb;
                cap = ncap;
            }
            /* 读一块（最多 64KB，防止 avail 很大时一次读太久）。 */
            DWORD want = avail > 65536 ? 65536 : avail;
            DWORD got = 0;
            if (!ReadFile(p->out_read, buf + len, want, &got, NULL) || got == 0) { break; }
            len += got;
            continue;
        }
        /* 没有数据：看进程是否已退出。 */
        if (WaitForSingleObject(p->proc, 0) == WAIT_OBJECT_0)
        {
            /* 退出后可能还有残余数据，循环最后一次读干净。 */
            DWORD tail = 0;
            if (!PeekNamedPipe(p->out_read, NULL, 0, NULL, &tail, NULL) || tail == 0) { break; }
            continue;
        }
        /* 超时保护：坏文件/网络流可能让 ffprobe 挂住。 */
        if (timeout_ms != 0 && (GetTickCount() - start) > timeout_ms)
        {
            /* 杀掉进程，退出码置 -1（0xFFFFFFFF）。 */
            xu_proc_kill(p);
            if (rc_out != NULL) { *rc_out = 0xFFFFFFFF; }
            buf[len] = 0;
            return buf;
        }
        /* 让出 CPU，10ms 后再看。 */
        Sleep(10);
    }
    /* 收尾：补 0，等待退出码。 */
    buf[len] = 0;
    if (rc_out != NULL)
    {
        /* 进程可能已经退出，xu_proc_wait 会立刻返回。 */
        DWORD code = 0;
        if (!xu_proc_wait(p, 30000, &code)) { code = 0xFFFFFFFF; }
        *rc_out = code;
    }
    return buf;
}

/* 同步执行命令，返回合并后的输出。 */
int xu_run_capture(const wchar_t* exe, const wchar_t* args, char** out,
                   DWORD timeout_ms, DWORD* rc)
{
    /* 输出指针先清空。 */
    if (out != NULL) { *out = NULL; }
    if (rc != NULL) { *rc = 0xFFFFFFFF; }
    /* 参数校验。 */
    if (exe == NULL || exe[0] == 0) { return 0; }
    /* 拼完整命令行：exe 也可以在 args 里，但这里统一由 exe 参数给。 */
    wchar_t cmd[XU_CMD_MAX];
    /* 引号包住 exe 路径（路径可能含空格）。 */
    swprintf(cmd, (size_t)XU_CMD_MAX, L"\"%ls\" %ls", exe, (args == NULL) ? L"" : args);

    /* 启动子进程，只开 stdout 管道，stderr 合并到同一个管道。 */
    XuProc p;
    if (!xu_proc_spawn(&p, exe, cmd, 1, 0, NULL)) { return 0; }
    /* 读干净输出。 */
    char* buf = drain_pipe(&p, timeout_ms, rc);
    /* 关闭句柄。 */
    xu_proc_close(&p);
    /* 读失败也算失败。 */
    if (buf == NULL) { return 0; }
    /* 回填。 */
    if (out != NULL) { *out = buf; }
    else { free(buf); }
    return 1;
}

/* ---------------------------------------------------------------------------
 * 媒体探测
 * ------------------------------------------------------------------------*/

/* 去掉字符串首尾空白（探测输出带 \r\n）。 */
static void trim_inplace(char* s)
{
    /* 空串直接返回。 */
    if (s == NULL) { return; }
    /* 找第一个非空白。 */
    char* p = s;
    while (*p == ' ' || *p == '\r' || *p == '\n' || *p == '\t') { ++p; }
    /* 前移。 */
    if (p != s) { memmove(s, p, strlen(p) + 1); }
    /* 从末尾剪掉空白。 */
    size_t n = strlen(s);
    while (n > 0)
    {
        char c = s[n - 1];
        /* 是空白就截断。 */
        if (c == ' ' || c == '\r' || c == '\n' || c == '\t') { s[--n] = 0; }
        else { break; }
    }
}

/* ffprobe 取宽高。 */
static int probe_dims(const XuTools* t, const wchar_t* path, int* w, int* h)
{
    /* 没有 ffprobe 就没法走这条路。 */
    if (t->ffprobe[0] == 0) { return 0; }
    /* 拼参数：只取视频流第一路的宽高，csv 输出形如 1920x1080。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-v error -select_streams v:0 -show_entries stream=width,height "
             L"-of csv=p=0:s=x \"%ls\"", path);
    /* 执行。 */
    char* out = NULL;
    DWORD rc = 0;
    if (!xu_run_capture(t->ffprobe, args, &out, 20000, &rc) || rc != 0 || out == NULL)
    {
        /* 失败也要释放缓冲。 */
        free(out);
        return 0;
    }
    /* 解析两个整数。 */
    int a = 0, b = 0;
    int n = sscanf(out, "%dx%d", &a, &b);
    /* 释放。 */
    free(out);
    /* 没解析出来算失败。 */
    if (n != 2 || a <= 0 || b <= 0) { return 0; }
    /* 回填。 */
    *w = a;
    *h = b;
    return 1;
}

/* ffprobe 取时长（秒）。 */
static double probe_duration(const XuTools* t, const wchar_t* path)
{
    /* 没有 ffprobe 直接返回 0。 */
    if (t->ffprobe[0] == 0) { return 0.0; }
    /* 先取容器时长（最准）。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-v error -show_entries format=duration -of csv=p=0 \"%ls\"", path);
    char* out = NULL;
    DWORD rc = 0;
    double dur = 0.0;
    if (xu_run_capture(t->ffprobe, args, &out, 20000, &rc) && rc == 0 && out != NULL)
    {
        /* atof 对 "12.345000" 有效，对 "N/A" 返回 0。 */
        dur = atof(out);
    }
    /* 释放第一轮输出。 */
    free(out);
    /* 容器没写时长时退回流时长。 */
    if (dur <= 0.0)
    {
        swprintf(args, (size_t)XU_CMD_MAX,
                 L"-v error -select_streams v:0 -show_entries stream=duration "
                 L"-of csv=p=0 \"%ls\"", path);
        out = NULL;
        if (xu_run_capture(t->ffprobe, args, &out, 20000, &rc) && rc == 0 && out != NULL)
        {
            /* 解析。 */
            dur = atof(out);
        }
        /* 释放。 */
        free(out);
    }
    /* 负值/NaN 一律当未知。 */
    if (dur < 0.0) { dur = 0.0; }
    return dur;
}

/* ffprobe 判断有没有音频流。 */
static int probe_audio(const XuTools* t, const wchar_t* path)
{
    /* 没有 ffprobe 返回 0（由 ffmpeg 兜底逻辑补上）。 */
    if (t->ffprobe[0] == 0) { return 0; }
    /* 只查音频流索引，有输出就说明有音轨。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-v error -select_streams a:0 -show_entries stream=index -of csv=p=0 \"%ls\"", path);
    char* out = NULL;
    DWORD rc = 0;
    int has = 0;
    if (xu_run_capture(t->ffprobe, args, &out, 20000, &rc) && rc == 0 && out != NULL)
    {
        /* 去空白后非空即有音轨。 */
        trim_inplace(out);
        has = (out[0] != 0) ? 1 : 0;
    }
    /* 释放。 */
    free(out);
    return has;
}

/* 从 ffmpeg -i 的文本里解析媒体信息（没有 ffprobe 时的兜底）。 */
static void parse_ffmpeg_info(const char* text, XuMediaInfo* info)
{
    /* 逐行扫描。 */
    const char* line = text;
    /* 是否已经找到第一条视频流。 */
    int video_found = 0;
    /* 旋转角度，0 表示没有。 */
    int rotation = 0;
    while (line != NULL && *line != 0)
    {
        /* 找本行结尾。 */
        const char* eol = strchr(line, '\n');
        /* 行长度。 */
        size_t len = (eol != NULL) ? (size_t)(eol - line) : strlen(line);
        /* 拷到栈上临时缓冲，方便用 %n 之类的解析。 */
        char tmp[512];
        if (len >= sizeof(tmp)) { len = sizeof(tmp) - 1; }
        memcpy(tmp, line, len);
        tmp[len] = 0;

        /* 时长行：Duration: 00:00:04.00, start: ... */
        if (info->duration <= 0.0)
        {
            const char* d = strstr(tmp, "Duration:");
            if (d != NULL)
            {
                int hh = 0, mm = 0;
                double ss = 0.0;
                /* 三段解析，秒允许小数。 */
                if (sscanf(d + 9, " %d:%d:%lf", &hh, &mm, &ss) == 3)
                {
                    /* 换算成秒。 */
                    info->duration = (double)hh * 3600.0 + (double)mm * 60.0 + ss;
                }
            }
        }
        /* 音频流：任意一行出现 "Audio:" 就够了。 */
        if (strstr(tmp, "Audio:") != NULL) { info->has_audio = 1; }
        /* 视频流：跳过 attached_pic（封面图不是真正的视频流）。 */
        if (!video_found && strstr(tmp, "Video:") != NULL && strstr(tmp, "attached pic") == NULL)
        {
            /* 在行内找 数字x数字 的分辨率。 */
            const char* p = tmp;
            while (*p != 0)
            {
                /* 只从数字开始尝试。 */
                if (*p >= '0' && *p <= '9')
                {
                    int w = 0, h = 0;
                    char tail = 0;
                    /* %dx%d 后跟一个字符，用来确认不是 "123x45e" 之类。 */
                    if (sscanf(p, "%dx%d%c", &w, &h, &tail) >= 2 && w >= 16 && h >= 16 && w <= 16384 && h <= 16384)
                    {
                        /* 记录并结束本行的扫描。 */
                        info->width = w;
                        info->height = h;
                        video_found = 1;
                        break;
                    }
                }
                /* 继续下一个字符。 */
                ++p;
            }
        }
        /* 旋转信息：rotation of 90 / -90 / 270。 */
        if (rotation == 0)
        {
            const char* r = strstr(tmp, "rotation of ");
            if (r != NULL) { rotation = atoi(r + 12); }
        }
        /* 移到下一行。 */
        if (eol == NULL) { break; }
        line = eol + 1;
    }
    /* 90/270 度旋转时宽高互换，不然后续比例会算错。 */
    if (rotation != 0)
    {
        /* 取模保证负角度也正确。 */
        int deg = rotation % 360;
        if (deg < 0) { deg += 360; }
        if (deg == 90 || deg == 270)
        {
            int tmp = info->width;
            info->width = info->height;
            info->height = tmp;
        }
    }
}

/* 探测主函数。 */
void xu_probe_media(const XuTools* t, const wchar_t* path, XuMediaInfo* info)
{
    /* 结果先清零，失败时调用方看到 width=0。 */
    if (info == NULL) { return; }
    memset(info, 0, sizeof(*info));
    /* 路径必须存在。 */
    if (path == NULL || path[0] == 0 || !xu_file_exists(path))
    {
        wcsncpy(info->error, L"文件不存在", 255);
        info->error[255] = 0;
        return;
    }

    /* 第一优先：ffprobe（字段稳定，三个小查询互不干扰）。 */
    if (t != NULL && t->ffprobe[0] != 0)
    {
        int w = 0, h = 0;
        if (probe_dims(t, path, &w, &h))
        {
            /* 宽高拿到就说明有视频流。 */
            info->width = w;
            info->height = h;
            /* 时长与音轨单独查，失败不影响宽高。 */
            info->duration = probe_duration(t, path);
            info->has_audio = probe_audio(t, path);
            return;
        }
    }

    /* 第二优先：ffmpeg -i 文本兜底。 */
    if (t != NULL && t->ffmpeg[0] != 0)
    {
        /* 只读输入时 ffmpeg 退出码非 0 是正常现象，能否解析出信息才是判据。 */
        wchar_t args[XU_CMD_MAX];
        swprintf(args, (size_t)XU_CMD_MAX, L"-hide_banner -nostdin -i \"%ls\"", path);
        char* out = NULL;
        DWORD rc = 0;
        if (xu_run_capture(t->ffmpeg, args, &out, 30000, &rc) && out != NULL)
        {
            /* 解析文本。 */
            parse_ffmpeg_info(out, info);
        }
        /* 释放。 */
        free(out);
        /* 解析到宽高就算成功。 */
        if (info->width > 0 && info->height > 0) { return; }
        /* 没有视频流的具体原因。 */
        wcsncpy(info->error, L"文件中没有可用的视频流", 255);
        info->error[255] = 0;
        return;
    }

    /* 两个工具都没有。 */
    wcsncpy(info->error, L"未找到可用的 ffmpeg / ffprobe", 255);
    info->error[255] = 0;
}

/* 用 1 帧黑画面实测编码器。 */
int xu_probe_encoder(const XuTools* t, const wchar_t* encoder, int w, int h)
{
    /* 必须有 ffmpeg。 */
    if (t == NULL || t->ffmpeg[0] == 0 || encoder == NULL) { return 0; }
    /* 尺寸至少 2 像素：部分硬件编码器不接受 1x1。 */
    if (w < 2) { w = 2; }
    if (h < 2) { h = 2; }
    /* 生成 0.1 秒黑画面只编码 1 帧，输出到 null，最快速度验证“真的能用”。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-hide_banner -nostdin -v error -f lavfi -i color=c=black:s=%dx%d:r=1:d=0.1 "
             L"-frames:v 1 -c:v %ls -pix_fmt yuv420p -f null -", w, h, encoder);
    char* out = NULL;
    DWORD rc = 0;
    if (!xu_run_capture(t->ffmpeg, args, &out, 20000, &rc)) { return 0; }
    /* 记下失败日志，导出失败时能看出是“驱动不支持”还是别的原因。 */
    xu_log(L"probe encoder %ls -> rc=%lu %hs", encoder, (unsigned long)rc, out ? out : "");
    /* 释放。 */
    free(out);
    return rc == 0;
}

/* 抓取一帧并缩放成网格。 */
int xu_grab_grid(const XuTools* t, const wchar_t* path, double offset,
                 int cols, int rows, uint8_t* buf)
{
    /* 参数校验。 */
    if (t == NULL || t->ffmpeg[0] == 0 || path == NULL || buf == NULL) { return 0; }
    if (cols <= 0 || rows <= 0) { return 0; }
    /* -ss 放在 -i 前是快速定位（关键帧），预览刷新足够。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-hide_banner -nostdin -v error -ss %.3f -i \"%ls\" -frames:v 1 "
             L"-vf scale=%d:%d:flags=bilinear -f rawvideo -pix_fmt rgb24 pipe:1",
             offset < 0.0 ? 0.0 : offset, path, cols, rows);
    /* 拼完整命令行并启动（走管道读原始帧）。 */
    wchar_t cmd[XU_CMD_MAX];
    swprintf(cmd, (size_t)XU_CMD_MAX, L"\"%ls\" %ls", t->ffmpeg, args);
    XuProc p;
    if (!xu_proc_spawn(&p, t->ffmpeg, cmd, 1, 0, NULL)) { return 0; }
    /* 一帧正好 cols*rows*3 字节。 */
    size_t want = (size_t)cols * (size_t)rows * 3u;
    size_t got = xu_read_full(p.out_read, buf, want);
    /* 等待进程结束并回收。 */
    DWORD rc = 0;
    xu_proc_wait(&p, 30000, &rc);
    xu_proc_close(&p);
    /* 必须读满一帧才算成功。 */
    return got == want;
}

/* ---------------------------------------------------------------------------
 * GDI+ 图片读写
 * ------------------------------------------------------------------------*/

/* GDI+ 令牌。 */
static ULONG_PTR g_gdip_token = 0;
/* 初始化状态：0=未初始化 1=正在初始化 2=已完成。 */
static volatile LONG g_gdip_state = 0;
/* 保护初始化的临界区。 */
static CRITICAL_SECTION g_gdip_lock;
/* 临界区是否已初始化。 */
static volatile LONG g_gdip_lock_ready = 0;

/* 启动 GDI+。 */
void xu_gdiplus_init(void)
{
    /* 已经完成就直接返回（绝大多数调用走这条快路径）。 */
    if (g_gdip_state == 2) { return; }
    /* 第一次进来先准备临界区。 */
    if (InterlockedCompareExchange(&g_gdip_lock_ready, 1, 0) == 0)
    {
        /* 初始化临界区。 */
        InitializeCriticalSection(&g_gdip_lock);
    }
    /* 串行化初始化过程。 */
    EnterCriticalSection(&g_gdip_lock);
    /* 双重检查：可能别的线程刚刚初始化完。 */
    if (g_gdip_state != 2)
    {
        /* GDI+ 启动参数（版本 1 是唯一支持的版本）。 */
        GdiplusStartupInput input;
        input.GdiplusVersion = 1;
        input.DebugEventCallback = NULL;
        input.SuppressBackgroundThread = FALSE;
        input.SuppressExternalCodecs = FALSE;
        /* 启动；失败时状态保持 0，后续调用会再试。 */
        if (GdiplusStartup(&g_gdip_token, &input, NULL) == 0) { g_gdip_state = 2; }
    }
    /* 离开临界区。 */
    LeaveCriticalSection(&g_gdip_lock);
}

/* 关闭 GDI+。 */
void xu_gdiplus_shutdown(void)
{
    /* 只有真的启动过才需要关闭。 */
    if (g_gdip_state == 2)
    {
        /* 释放 GDI+ 资源。 */
        GdiplusShutdown(g_gdip_token);
        /* 复位状态，允许再次初始化。 */
        g_gdip_token = 0;
        g_gdip_state = 0;
    }
}

/* 读图片为 RGB24。 */
int xu_load_image(const wchar_t* path, uint8_t** rgb, int* w, int* h)
{
    /* 输出先清空。 */
    if (rgb != NULL) { *rgb = NULL; }
    if (w != NULL) { *w = 0; }
    if (h != NULL) { *h = 0; }
    /* 文件必须存在。 */
    if (path == NULL || !xu_file_exists(path)) { return 0; }
    /* 保证 GDI+ 已就绪。 */
    xu_gdiplus_init();
    if (g_gdip_state != 2) { return 0; }

    /* 原始图片对象。 */
    GpBitmap* src = NULL;
    if (GdipCreateBitmapFromFile(path, &src) != 0 || src == NULL) { return 0; }
    /* 取原始尺寸。 */
    UINT iw = 0, ih = 0;
    GdipGetImageWidth((GpImage*)src, &iw);
    GdipGetImageHeight((GpImage*)src, &ih);
    /* 尺寸异常（0 像素）直接失败。 */
    if (iw == 0 || ih == 0 || iw > 20000 || ih > 20000)
    {
        GdipDisposeImage((GpImage*)src);
        return 0;
    }

    /* 建一张同尺寸的 32bpp ARGB 位图做“中转”，扫描线由 GDI+ 自己分配。 */
    GpBitmap* dst = NULL;
    if (GdipCreateBitmapFromScan0((INT)iw, (INT)ih, 0, PixelFormat32bppARGB, NULL, &dst) != 0 || dst == NULL)
    {
        GdipDisposeImage((GpImage*)src);
        return 0;
    }

    /* 用绘图接口把源图搬进 32bpp 位图。
     * 关键点：CompositingModeSourceCopy 表示“直接覆盖像素（含 alpha）”，
     * 而不是 SourceOver 的混合；否则半透明像素会被和底色混一遍，颜色就变了。
     * Python/Qt 版本的 convert("RGB") 只是丢掉 alpha、保留原 RGB，这里必须一致，
     * 否则同一个 PNG 在 C 版和其它版本会渲染出不同亮度。 */
    GpGraphics* gfx = NULL;
    if (GdipGetImageGraphicsContext((GpImage*)dst, &gfx) == 0 && gfx != NULL)
    {
        /* 覆盖写模式：不做 alpha 混合。 */
        GdipSetCompositingMode(gfx, CompositingModeSourceCopy);
        /* 1:1 搬运用最近邻，避免任何插值带来的色差。 */
        GdipSetInterpolationMode(gfx, InterpolationModeNearestNeighbor);
        /* 不做像素偏移补偿，保证行列一一对应。 */
        GdipSetPixelOffsetMode(gfx, PixelOffsetModeHalf);
        /* 整图绘制。 */
        GdipDrawImageRectI(gfx, (GpImage*)src, 0, 0, (INT)iw, (INT)ih);
        /* 释放绘图上下文（必须先于位图释放）。 */
        GdipDeleteGraphics(gfx);
    }

    /* 拷出像素。 */
    GpRect rect;
    rect.X = 0;
    rect.Y = 0;
    rect.Width = (INT)iw;
    rect.Height = (INT)ih;
    BitmapData data;
    memset(&data, 0, sizeof(data));
    int ok = 0;
    if (GdipBitmapLockBits(dst, &rect, ImageLockModeRead, PixelFormat32bppARGB, &data) == 0)
    {
        /* 申请紧凑的 w*3 输出缓冲。 */
        uint8_t* out = (uint8_t*)malloc((size_t)iw * (size_t)ih * 3u);
        if (out != NULL)
        {
            /* 逐行拷贝；32bpp 的字节序是 B,G,R,A，只取 BGR 丢掉 alpha。 */
            for (UINT y = 0; y < ih; ++y)
            {
                /* 源行指针。 */
                const uint8_t* srow = (const uint8_t*)data.Scan0 + (size_t)y * (size_t)data.Stride;
                /* 目标行指针。 */
                uint8_t* drow = out + (size_t)y * (size_t)iw * 3u;
                for (UINT x = 0; x < iw; ++x)
                {
                    /* 交换 B/R 顺序，得到 RGB。 */
                    drow[x * 3 + 0] = srow[x * 4 + 2];
                    drow[x * 3 + 1] = srow[x * 4 + 1];
                    drow[x * 3 + 2] = srow[x * 4 + 0];
                }
            }
            /* 回填结果。 */
            if (rgb != NULL) { *rgb = out; }
            else { free(out); }
            if (w != NULL) { *w = (int)iw; }
            if (h != NULL) { *h = (int)ih; }
            ok = 1;
        }
        /* 解锁。 */
        GdipBitmapUnlockBits(dst, &data);
    }
    /* 释放两张位图。 */
    GdipDisposeImage((GpImage*)dst);
    GdipDisposeImage((GpImage*)src);
    return ok;
}

/* 按 MimeType 找编码器 CLSID。 */
static int find_encoder_clsid(const wchar_t* mime, CLSID* clsid)
{
    /* 先问编码器列表需要多少字节。 */
    UINT num = 0, size = 0;
    if (GetImageEncodersSize(&num, &size) != 0) { return 0; }
    /* 没有编码器（不可能，但防御）。 */
    if (num == 0 || size == 0) { return 0; }
    /* 分配整块列表。 */
    ImageCodecInfo* list = (ImageCodecInfo*)malloc(size);
    if (list == NULL) { return 0; }
    /* 取列表。 */
    int ok = 0;
    if (GetImageEncoders(num, size, list) == 0)
    {
        /* 逐个比较 MimeType（宽字符串）。 */
        for (UINT i = 0; i < num; ++i)
        {
            if (list[i].MimeType != NULL && wcscmp(list[i].MimeType, mime) == 0)
            {
                /* 命中：拷贝 CLSID 并结束。 */
                *clsid = list[i].Clsid;
                ok = 1;
                break;
            }
        }
    }
    /* 释放列表。 */
    free(list);
    return ok;
}

/* 保存 PNG / JPEG。 */
int xu_save_image(const wchar_t* path, const uint8_t* rgb, int w, int h)
{
    /* 参数校验。 */
    if (path == NULL || rgb == NULL || w <= 0 || h <= 0) { return 0; }
    /* 保证 GDI+ 就绪。 */
    xu_gdiplus_init();
    if (g_gdip_state != 2) { return 0; }

    /* 按扩展名选 MIME；默认 PNG。 */
    wchar_t ext[32];
    xu_path_ext(path, ext, 32);
    /* JPEG 家族。 */
    int isJpeg = (wcscmp(ext, L"jpg") == 0 || wcscmp(ext, L"jpeg") == 0 || wcscmp(ext, L"jpe") == 0);
    /* 取对应编码器。 */
    CLSID clsid;
    if (!find_encoder_clsid(isJpeg ? L"image/jpeg" : L"image/png", &clsid)) { return 0; }

    /* 行字节数按 4 字节对齐，与 GDI+ 的要求保持一致。 */
    int stride = (w * 3 + 3) & ~3;
    /* 分配对齐缓冲。 */
    uint8_t* buf = (uint8_t*)malloc((size_t)stride * (size_t)h);
    if (buf == NULL) { return 0; }
    /* 逐行拷贝：GDI+ 的 24bppRGB 在内存里其实是 B,G,R 字节序（Windows 习惯），
     * 所以必须在这里交换 R/B，否则存出来的 PNG 会红蓝互换。 */
    for (int y = 0; y < h; ++y)
    {
        /* 源行（RGB 顺序）。 */
        const uint8_t* srow = rgb + (size_t)y * (size_t)w * 3u;
        /* 目标行（BGR 顺序，对齐缓冲里）。 */
        uint8_t* drow = buf + (size_t)y * (size_t)stride;
        for (int x = 0; x < w; ++x)
        {
            /* 交换 R 与 B。 */
            drow[x * 3 + 0] = srow[x * 3 + 2];
            drow[x * 3 + 1] = srow[x * 3 + 1];
            drow[x * 3 + 2] = srow[x * 3 + 0];
        }
        /* 补齐对齐字节（GDI+ 读不到，但清零更干净）。 */
        for (int k = w * 3; k < stride; ++k) { drow[k] = 0; }
    }

    /* 由内存缓冲建位图。 */
    GpBitmap* bmp = NULL;
    int ok = 0;
    if (GdipCreateBitmapFromScan0(w, h, stride, PixelFormat24bppRGB, buf, &bmp) == 0 && bmp != NULL)
    {
        /* 保存到文件（GDI+ 内部会按扩展名/CLSID 编码）。 */
        ok = (GdipSaveImageToFile((GpImage*)bmp, path, &clsid, NULL) == 0) ? 1 : 0;
        /* 释放位图（此时 buf 还被引用，先释放位图再释放 buf）。 */
        GdipDisposeImage((GpImage*)bmp);
    }
    /* 释放对齐缓冲。 */
    free(buf);
    return ok;
}