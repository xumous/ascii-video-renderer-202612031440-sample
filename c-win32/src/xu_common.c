/* ============================================================================
 * xu_common.c —— 公共基础层实现（动态宽字符串 / 路径 / 控制台输出 / 日志）
 *
 * 本文件只依赖 kernel32 与少量 CRT，不牵扯 ffmpeg 与图形，便于在 CLI 与 GUI
 * 两种入口里复用；所有函数都用 wchar_t 处理路径，保证中文目录可用。
 * ==========================================================================*/
#include "xu_common.h"
#include <stdarg.h>
#include <ctype.h>
#include <wctype.h>

/* ---------------------------------------------------------------------------
 * 动态宽字符串
 * ------------------------------------------------------------------------- */

/* 初始化：把指针与计数器清零，真正内存等到第一次追加再分配（避免空对象占内存）。 */
void xu_ws_init(XuWStr* s)
{
    /* 防御性判空：调用方传 NULL 时直接返回，避免访问野指针崩溃。 */
    if (s == NULL) { return; }
    /* 三字段清零，oom 也归零表示“目前一切正常”。 */
    s->buf = NULL;
    s->len = 0;
    s->cap = 0;
    s->oom = 0;
}

/* 释放内部缓冲：free 之后把指针清空，防止重复释放（double free）。 */
void xu_ws_free(XuWStr* s)
{
    /* 空指针直接跳过。 */
    if (s == NULL) { return; }
    /* 释放堆内存。 */
    if (s->buf != NULL) { free(s->buf); }
    /* 复位字段，允许再次 xu_ws_init 使用。 */
    s->buf = NULL;
    s->len = 0;
    s->cap = 0;
    s->oom = 0;
}

/* 保证剩余容量至少 need 个字符（含结尾 0）；容量不足时按 2 倍扩容。 */
static int xu_ws_reserve(XuWStr* s, size_t need)
{
    /* 已经出过错就不再折腾，避免反复分配。 */
    if (s->oom) { return 0; }
    /* 现有容量够用，直接返回成功。 */
    if (s->cap >= need) { return 1; }
    /* 从 256 起步，避免短命令行走很多次 realloc。 */
    size_t cap = (s->cap == 0) ? 256u : s->cap;
    /* 指数扩容：摊还 O(1)，长命令行也只分配几十次。 */
    while (cap < need) { cap *= 2u; }
    /* realloc 可能失败，失败时保留原缓冲并把 oom 置 1（后续追加被忽略）。 */
    wchar_t* nb = (wchar_t*)realloc(s->buf, cap * sizeof(wchar_t));
    if (nb == NULL)
    {
        s->oom = 1;
        return 0;
    }
    /* 更新指针与容量；新分配的内存内容由追加函数负责写入。 */
    s->buf = nb;
    s->cap = cap;
    return 1;
}

/* 追加一段文本（不加引号）。这是所有追加操作的最底层实现。 */
void xu_ws_add(XuWStr* s, const wchar_t* text)
{
    /* 空指针/空串视为无操作，简化调用方逻辑。 */
    if (s == NULL || text == NULL || text[0] == 0) { return; }
    /* 计算待追加长度，wcslen 对宽字符是 O(n)，命令行很短可忽略。 */
    size_t n = wcslen(text);
    /* 需要 len + n + 1 个字符（结尾 0）。 */
    if (!xu_ws_reserve(s, s->len + n + 1)) { return; }
    /* 把新文本拷到末尾（memcpy 比 wcscat 少一次 strlen 扫描）。 */
    memcpy(s->buf + s->len, text, n * sizeof(wchar_t));
    /* 更新已用长度。 */
    s->len += n;
    /* 手动补结尾 0，保证任何时候都能当 C 字符串用。 */
    s->buf[s->len] = 0;
}

/* 追加一个命令行参数：前面加空格、整体加双引号。 */
void xu_ws_add_arg(XuWStr* s, const wchar_t* arg)
{
    /* 参数为空直接返回，避免生成一对无意义的引号。 */
    if (s == NULL || arg == NULL) { return; }
    /* 先补分隔空格，保证与上一个参数隔开。 */
    xu_ws_add(s, L" ");
    /* 左引号。 */
    xu_ws_add(s, L"\"");
    /* 参数本体（路径里含空格时，这对引号就是救命的关键）。 */
    xu_ws_add(s, arg);
    /* 右引号。 */
    xu_ws_add(s, L"\"");
}

/* 按 printf 风格追加文本，用于拼接数字参数。 */
void xu_ws_addf(XuWStr* s, const wchar_t* fmt, ...)
{
    /* 中间缓冲：单个格式化片段不会超过 512 字符，够用且不占栈太多。 */
    wchar_t tmp[512];
    /* 可变参数列表。 */
    va_list ap;
    /* 开始遍历参数。 */
    va_start(ap, fmt);
    /* vswprintf 在 C99 下截断会返回 -1，这里用 sizeof/sizeof 算出元素个数。 */
    int n = vswprintf(tmp, (size_t)(sizeof(tmp) / sizeof(tmp[0])), fmt, ap);
    /* 结束遍历（必须与 va_start 配对）。 */
    va_end(ap);
    /* 失败或没写出内容就返回，避免追加垃圾数据。 */
    if (n <= 0) { return; }
    /* 追加到主缓冲。 */
    xu_ws_add(s, tmp);
}

/* 取内部缓冲：没分配过时返回空串常量，调用方永远拿到合法指针。 */
const wchar_t* xu_ws_str(const XuWStr* s)
{
    /* 未初始化或分配失败都返回空串，CreateProcessW 会立即报错而不是崩溃。 */
    if (s == NULL || s->buf == NULL) { return L""; }
    return s->buf;
}

/* ---------------------------------------------------------------------------
 * 路径与文件
 * ------------------------------------------------------------------------- */

/* 取 exe 所在目录。 */
int xu_exe_dir(wchar_t* out, int cap)
{
    /* GetModuleFileNameW(NULL, …) 取的是“本进程 exe”的完整路径。 */
    DWORD n = GetModuleFileNameW(NULL, out, (DWORD)cap);
    /* 0 表示失败，>= cap 表示被截断，两种情况都算失败。 */
    if (n == 0 || n >= (DWORD)cap) { return 0; }
    /* 从末尾往前找最后一个反斜杠，截断到这里就是目录。 */
    for (DWORD i = n; i > 0; --i)
    {
        /* 找到分隔符：写入 0 结束目录字符串。 */
        if (out[i - 1] == L'\\' || out[i - 1] == L'/')
        {
            out[i - 1] = 0;
            return 1;
        }
    }
    /* 一个分隔符都没有（极罕见），退化为当前目录。 */
    wcsncpy(out, L".", (size_t)cap);
    out[cap - 1] = 0;
    return 1;
}

/* 拼接目录与文件名。 */
int xu_path_join(wchar_t* out, int cap, const wchar_t* dir, const wchar_t* name)
{
    /* 目录为空：直接拷贝文件名，省掉开头的反斜杠。 */
    if (dir == NULL || dir[0] == 0) { return swprintf(out, (size_t)cap, L"%ls", name) > 0; }
    /* 标准拼接；目录末尾没有反斜杠时补一个。 */
    if (dir[wcslen(dir) - 1] == L'\\' || dir[wcslen(dir) - 1] == L'/')
    {
        /* 已有分隔符。 */
        return swprintf(out, (size_t)cap, L"%ls%ls", dir, name) > 0;
    }
    /* 没有分隔符，补一个再拼。 */
    return swprintf(out, (size_t)cap, L"%ls\\%ls", dir, name) > 0;
}

/* 判断是否是已存在的普通文件。 */
int xu_file_exists(const wchar_t* path)
{
    /* 空路径当然不存在。 */
    if (path == NULL || path[0] == 0) { return 0; }
    /* GetFileAttributesW：低 32 位的 -1 是 INVALID_FILE_ATTRIBUTES。 */
    DWORD attr = GetFileAttributesW(path);
    /* 无效或确实是目录都返回 0（本工程只关心“可读的普通文件”）。 */
    if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_DIRECTORY)) { return 0; }
    return 1;
}

/* 取目录部分。 */
void xu_path_dirname(const wchar_t* path, wchar_t* out, int cap)
{
    /* 先整串拷贝，再在副本里截断，最省事。 */
    wcsncpy(out, path, (size_t)cap - 1);
    out[cap - 1] = 0;
    /* 从末尾往前找分隔符。 */
    for (int i = (int)wcslen(out) - 1; i >= 0; --i)
    {
        /* 找到就地截断并返回。 */
        if (out[i] == L'\\' || out[i] == L'/')
        {
            out[i] = 0;
            return;
        }
    }
    /* 没有分隔符说明是当前目录下的相对文件名。 */
    wcsncpy(out, L".", (size_t)cap);
    out[cap - 1] = 0;
}

/* 取文件名部分（含扩展名）。 */
void xu_path_basename(const wchar_t* path, wchar_t* out, int cap)
{
    /* 默认整串就是文件名。 */
    const wchar_t* base = path;
    /* 扫描全部字符，记录最后一个分隔符之后的位置。 */
    for (const wchar_t* p = path; *p != 0; ++p)
    {
        /* 每遇到分隔符就把起点后移一格。 */
        if (*p == L'\\' || *p == L'/') { base = p + 1; }
    }
    /* 拷贝结果并保证结尾 0。 */
    wcsncpy(out, base, (size_t)cap - 1);
    out[cap - 1] = 0;
}

/* 取扩展名（小写、不含点）。 */
void xu_path_ext(const wchar_t* path, wchar_t* out, int cap)
{
    /* 先取文件名，避免把目录名里的点当扩展名。 */
    wchar_t name[XU_PATH_MAX];
    xu_path_basename(path, name, XU_PATH_MAX);
    /* 从末尾找最后一个点。 */
    wchar_t* dot = wcsrchr(name, L'.');
    /* 没有点或点就是首字符 → 无扩展名。 */
    if (dot == NULL || dot == name)
    {
        out[0] = 0;
        return;
    }
    /* 跳过后点拷贝，并逐个转小写（统一后续比较）。 */
    int i = 0;
    for (const wchar_t* p = dot + 1; *p != 0 && i < cap - 1; ++p, ++i)
    {
        /* towlower 处理宽字符大小写。 */
        out[i] = (wchar_t)towlower((wint_t) * p);
    }
    /* 补结尾 0。 */
    out[i] = 0;
}

/* 生成随机标记（8 位十六进制）。 */
void xu_random_tag(wchar_t* out, int cap)
{
    /* 用 tick 计数 + 进程 ID + 一个递增静态量混合，保证同一进程内多次调用不重复。 */
    static unsigned int counter = 0;
    /* 自增计数器，线程安全不是硬要求（只在主线程/导出线程各用一次）。 */
    unsigned int c = ++counter;
    /* 依次乘上奇数常量做简单散列，避免时间戳低位有规律。 */
    unsigned int v = (unsigned int)GetTickCount() * 2654435761u;
    /* 混入进程 ID，多实例同时导出也不会撞车。 */
    v ^= (unsigned int)GetCurrentProcessId() * 40503u;
    /* 混入调用序号。 */
    v ^= c * 2246822519u;
    /* 输出 8 位十六进制。 */
    swprintf(out, (size_t)cap, L"%08x", v);
}

/* 同名自动加序号，绝不覆盖。 */
void xu_unique_path(const wchar_t* path, wchar_t* out, int cap)
{
    /* 目标不存在，直接用原名。 */
    if (!xu_file_exists(path))
    {
        wcsncpy(out, path, (size_t)cap - 1);
        out[cap - 1] = 0;
        return;
    }
    /* 拆出目录、主名、扩展名，才能插入 _1 后重新拼回来。 */
    wchar_t dir[XU_PATH_MAX], name[XU_PATH_MAX];
    xu_path_dirname(path, dir, XU_PATH_MAX);
    xu_path_basename(path, name, XU_PATH_MAX);
    /* 找主名里的最后一个点，把扩展名切出去。 */
    wchar_t* dot = wcsrchr(name, L'.');
    /* 扩展名（含点）默认为空。 */
    wchar_t ext[64] = L"";
    if (dot != NULL && dot != name)
    {
        /* 拷贝扩展名（含点）。 */
        wcsncpy(ext, dot, 63);
        ext[63] = 0;
        /* 主名在点处截断。 */
        *dot = 0;
    }
    /* 从 1 开始试到 9999，几乎不可能用满。 */
    for (int i = 1; i < 10000; ++i)
    {
        /* 候选名：目录\主名_序号.扩展名（目录可能已带分隔符，这里统一补一个）。 */
        wchar_t cand[XU_PATH_MAX];
        swprintf(cand, (size_t)XU_PATH_MAX, L"%ls%ls%ls_%d%ls",
                 dir, (dir[0] != 0 && dir[wcslen(dir) - 1] != L'\\' && dir[wcslen(dir) - 1] != L'/') ? L"\\" : L"",
                 name, i, ext);
        /* 第一个不存在的候选就是我们的目标。 */
        if (!xu_file_exists(cand))
        {
            wcsncpy(out, cand, (size_t)cap - 1);
            out[cap - 1] = 0;
            return;
        }
    }
    /* 极端情况下用 tick 计数兜底，保证仍然不覆盖。 */
    swprintf(out, (size_t)cap, L"%ls\\%ls_%lu%ls", dir, name, (unsigned long)GetTickCount(), ext);
}

/* 删除文件，失败忽略。 */
void xu_delete_file(const wchar_t* path)
{
    /* 空路径没必要调 API。 */
    if (path == NULL || path[0] == 0) { return; }
    /* DeleteFileW 失败（文件不存在/被占用）时什么都不做：清理阶段不该抛错。 */
    DeleteFileW(path);
}

/* 取文件大小。 */
long long xu_file_size(const wchar_t* path)
{
    /* WIN32_FILE_ATTRIBUTE_DATA 比开句柄更轻量，只读元数据。 */
    WIN32_FILE_ATTRIBUTE_DATA fad;
    /* 取属性失败就返回 -1，调用方据此判断“文件不存在”。 */
    if (!GetFileAttributesExW(path, GetFileExInfoStandard, &fad)) { return -1; }
    /* 高低 32 位拼成 64 位大小（大文件也不会溢出）。 */
    return (long long)(((unsigned long long)fad.nFileSizeHigh << 32) | fad.nFileSizeLow);
}

/* 宽字符转 UTF-8。 */
char* xu_wide_to_utf8(const wchar_t* text)
{
    /* 空输入返回 NULL，调用方按失败处理。 */
    if (text == NULL) { return NULL; }
    /* 先问需要多少字节（包含结尾 0）。 */
    int need = WideCharToMultiByte(CP_UTF8, 0, text, -1, NULL, 0, NULL, NULL);
    /* 转换失败或长度异常就返回 NULL。 */
    if (need <= 0) { return NULL; }
    /* 分配缓冲。 */
    char* buf = (char*)malloc((size_t)need);
    if (buf == NULL) { return NULL; }
    /* 真正转换一次。 */
    if (WideCharToMultiByte(CP_UTF8, 0, text, -1, buf, need, NULL, NULL) <= 0)
    {
        /* 二次失败要释放，避免泄漏。 */
        free(buf);
        return NULL;
    }
    return buf;
}

/* UTF-8 转宽字符。 */
int xu_utf8_to_wide(const char* text, wchar_t* out, int cap)
{
    /* 参数校验：输出缓冲必须有效。 */
    if (text == NULL || out == NULL || cap <= 0) { return 0; }
    /* CP_UTF8 转换；失败返回 0 由调用方提示。 */
    int n = MultiByteToWideChar(CP_UTF8, 0, text, -1, out, cap);
    /* 长度不足也算失败。 */
    if (n <= 0) { return 0; }
    return 1;
}

/* 写调试日志。 */
void xu_log(const wchar_t* fmt, ...)
{
    /* 日志缓冲：一行足够记下一条错误信息。 */
    wchar_t line[2048];
    /* 可变参数。 */
    va_list ap;
    va_start(ap, fmt);
    /* 格式化（截断时 vswprintf 返回 -1，这里不当作错误）。 */
    int n = vswprintf(line, (size_t)(sizeof(line) / sizeof(line[0])), fmt, ap);
    va_end(ap);
    /* 格式化失败直接返回。 */
    if (n <= 0) { return; }
    /* 日志文件固定在临时目录，避免污染用户程序目录。 */
    wchar_t temp[XU_PATH_MAX], path[XU_PATH_MAX];
    DWORD tn = GetTempPathW((DWORD)XU_PATH_MAX, temp);
    /* 取不到临时目录就没法写日志，静默放弃。 */
    if (tn == 0 || tn >= (DWORD)XU_PATH_MAX) { return; }
    /* 拼接日志文件名。 */
    xu_path_join(path, XU_PATH_MAX, temp, L"xu-c-win32.log");
    /* 以追加方式打开（OPEN_ALWAYS 不存在则创建）。 */
    HANDLE h = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ, NULL,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    /* 打开失败放弃。 */
    if (h == INVALID_HANDLE_VALUE) { return; }
    /* 转成 UTF-8 再写，日志用什么编辑器打开都不会乱码。 */
    char* utf8 = xu_wide_to_utf8(line);
    if (utf8 != NULL)
    {
        /* 追加当前时间戳前缀，方便定位“什么时候失败的”。 */
        SYSTEMTIME st;
        GetLocalTime(&st);
        char stamp[64];
        sprintf(stamp, "[%02d:%02d:%02d] ", (int)st.wHour, (int)st.wMinute, (int)st.wSecond);
        DWORD wrote = 0;
        /* 先写时间戳。 */
        WriteFile(h, stamp, (DWORD)strlen(stamp), &wrote, NULL);
        /* 再写正文与换行。 */
        WriteFile(h, utf8, (DWORD)strlen(utf8), &wrote, NULL);
        WriteFile(h, "\r\n", 2, &wrote, NULL);
        /* 释放临时串。 */
        free(utf8);
    }
    /* 关闭句柄。 */
    CloseHandle(h);
}

/* ---------------------------------------------------------------------------
 * 命令行控制台输出
 * ------------------------------------------------------------------------- */

/* 缓存的 stdout 句柄：CLI 模式只初始化一次。 */
static HANDLE g_xu_stdout = INVALID_HANDLE_VALUE;
/* stdout 是否是控制台设备（决定用控制台代码页还是 UTF-8 输出）。 */
static int g_xu_stdout_is_console = 0;

/* 附加（或新建）控制台。 */
void xu_cli_attach_console(void)
{
    /* 先看父进程有没有给标准输出（例如 cmd/PowerShell 的 `>` 或 `|` 重定向）。 */
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (out == NULL || out == INVALID_HANDLE_VALUE)
    {
        /* 没有可用句柄：附加到“启动我们的那个控制台”，输出能回到 PowerShell/cmd。 */
        if (!AttachConsole(ATTACH_PARENT_PROCESS))
        {
            /* 双击运行没有父控制台时，自己开一个，用户至少能看到输出。 */
            AllocConsole();
        }
        /* 附加成功后系统会把标准句柄指向新控制台，再取一次。 */
        out = GetStdHandle(STD_OUTPUT_HANDLE);
        /* 仍然无效（极少见）时直接打开 CONOUT$。 */
        if (out == NULL || out == INVALID_HANDLE_VALUE)
        {
            /* CONOUT$ 是当前控制台的输出设备名，-mwindows 程序也能用。 */
            out = CreateFileW(L"CONOUT$", GENERIC_WRITE, FILE_SHARE_WRITE, NULL,
                              OPEN_EXISTING, 0, NULL);
        }
    }
    else
    {
        /* 已有句柄时也附加控制台，保证“控制台窗口里能看到输出”。 */
        AttachConsole(ATTACH_PARENT_PROCESS);
    }
    /* 记录句柄与类型：字符设备=控制台，其它=管道/文件（用 UTF-8 写出）。 */
    g_xu_stdout = out;
    g_xu_stdout_is_console = (out != NULL && out != INVALID_HANDLE_VALUE &&
                                 GetFileType(out) == FILE_TYPE_CHAR)
                                 ? 1
                                 : 0;
}

/* 往控制台打印一行。 */
void xu_cli_print(const wchar_t* fmt, ...)
{
    /* 行缓冲：CLI 输出的都是短消息。 */
    wchar_t line[2048];
    /* 可变参数。 */
    va_list ap;
    va_start(ap, fmt);
    /* 格式化，失败就直接返回。 */
    int n = vswprintf(line, (size_t)(sizeof(line) / sizeof(line[0])), fmt, ap);
    va_end(ap);
    if (n <= 0) { return; }
    /* 句柄没准备好就先准备好（容错，万一调用方忘了 attach）。 */
    if (g_xu_stdout == NULL || g_xu_stdout == INVALID_HANDLE_VALUE) { xu_cli_attach_console(); }
    /* 仍然无效说明确实没有控制台，直接放弃（不能崩溃）。 */
    if (g_xu_stdout == NULL || g_xu_stdout == INVALID_HANDLE_VALUE) { return; }
    /* 控制台按当前代码页转换（中文在 GBK 控制台里也正常）；管道/文件用 UTF-8，
     * 这样 `程序 --selftest > out.txt` 得到的文件是通用 UTF-8。 */
    UINT cp = g_xu_stdout_is_console ? GetConsoleOutputCP() : CP_UTF8;
    /* 代码页取不到就用 UTF-8 兜底。 */
    if (cp == 0) { cp = CP_UTF8; }
    /* 先问目标需要的字节数。 */
    int need = WideCharToMultiByte(cp, 0, line, -1, NULL, 0, NULL, NULL);
    if (need <= 1) { return; }
    /* 分配转换缓冲。 */
    char* mb = (char*)malloc((size_t)need);
    if (mb == NULL) { return; }
    /* 转换（need-1 是去掉结尾 0 的正文长度）。 */
    int got = WideCharToMultiByte(cp, 0, line, -1, mb, need, NULL, NULL);
    if (got > 0)
    {
        /* 写正文。 */
        DWORD wrote = 0;
        WriteFile(g_xu_stdout, mb, (DWORD)(got - 1), &wrote, NULL);
        /* 补换行：控制台用 CRLF（不会顶行），管道文件用 LF（跨平台一致）。 */
        if (g_xu_stdout_is_console) { WriteFile(g_xu_stdout, "\r\n", 2, &wrote, NULL); }
        else { WriteFile(g_xu_stdout, "\n", 1, &wrote, NULL); }
    }
    /* 释放转换缓冲。 */
    free(mb);
}

/* ---------------------------------------------------------------------------
 * 文案常量
 * ------------------------------------------------------------------------- */

/* 版本名：标题栏、关于框、README 三处共用，改一处即可全局生效。 */
const wchar_t* xu_version_name(void)
{
    /* 字符串字面量放在只读段，返回常量指针即可。 */
    return L"V6 字符视频·纯 C99·Win32 桌面版";
}

/* 版本详细说明：关于对话框正文，功能点与 SPEC 第 1 节一一对应。 */
const wchar_t* xu_version_detail(void)
{
    return
        L"徐某 ASCII 字符视频渲染器（c-win32 纯 C99 版）\n"
        L"\n"
        L"播放：调用随包 ffmpeg 解码，逐帧转换为彩色字符画；ffplay 播放原声。\n"
        L"帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
        L"显示：字符格固定 4×8 像素，列数 10~800 可调，画面比例始终不变。\n"
        L"导出：H.264/HEVC、MP4/MKV、质量三档、NVENC/QSV/AMF 显卡加速，\n"
        L"      GPU 不可用时自动回退 CPU（libx264/libx265）。\n"
        L"长视频修复：音频 apad + shortest、逐帧计数、时长二次校验、\n"
        L"      临时文件原子改名、同名自动加 _1，绝不覆盖也不会误报完成。";
}