/* ============================================================================
 * XuFfmpeg.cpp —— 徐某 Win32 版 ffmpeg 工具层实现
 *
 * 文件结构（从上到下）：
 *   1) 小工具：注册表记忆、命令行执行并取输出、文本解析辅助；
 *   2) ffmpeg/ffprobe/ffplay 定位（SPEC 第 1 节第 11、12 条）；
 *   3) 媒体探测（ffprobe 优先，ffmpeg -i 文本兜底）；
 *   4) 编码器候选与质量参数（GPU 失败自动回退 CPU）；
 *   5) XuProcess：带 stdin/stdout 管道的子进程封装（导出与播放共用）。
 * ==========================================================================*/
#include "XuFfmpeg.h"
#include "XuUtil.h"

// 精简 windows.h，减少编译时间。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <algorithm>    // std::find / std::min / std::replace
#include <cctype>       // isdigit / tolower
#include <cstdlib>      // atoi / atof
#include <cstring>      // memset
#include <cstdio>       // sscanf
#include <map>          // 流索引 → 流信息

namespace xu
{
    namespace
    {
        // 注册表子键：记忆用户手动指定的 ffmpeg 路径（修改这里要同步 README）。
        const wchar_t* kRegSubKey = L"Software\\XuMou\\XyxAsciiWin32";

        /* 从注册表读一个字符串值；不存在返回空串。 */
        std::wstring regGetString(const wchar_t* name)
        {
            // 结果缓冲：路径一般不超过 1024 字符。
            wchar_t buf[1024];
            // 需要读到的字节数（RegGetValueW 用它做入参/出参）。
            DWORD size = sizeof(buf);
            // RRF_RT_REG_SZ 表示只接受 REG_SZ，避免类型不符时读到垃圾。
            LSTATUS st = RegGetValueW(HKEY_CURRENT_USER, kRegSubKey, name,
                                      RRF_RT_REG_SZ, nullptr, buf, &size);
            // 非成功一律当没记忆。
            if (st != ERROR_SUCCESS) return std::wstring();
            // buf 已是宽字符串，直接构造。
            return std::wstring(buf);
        }

        /* 往注册表写一个字符串值；失败静默（记忆路径只是优化，不影响功能）。 */
        void regSetString(const wchar_t* name, const std::wstring& value)
        {
            // 打开/创建子键。
            HKEY key = nullptr;
            // KEY_WRITE 足够写值。
            LSTATUS st = RegCreateKeyExW(HKEY_CURRENT_USER, kRegSubKey, 0, nullptr, 0,
                                         KEY_WRITE, nullptr, &key, nullptr);
            // 打不开就直接放弃。
            if (st != ERROR_SUCCESS) return;
            // 写入字符串（长度按字节算，包含结尾 0）。
            RegSetValueExW(key, name, 0, REG_SZ,
                           reinterpret_cast<const BYTE*>(value.c_str()),
                           DWORD((value.size() + 1) * sizeof(wchar_t)));
            // 关闭键句柄。
            RegCloseKey(key);
        }

        /* 执行一条命令并把 stdout+stderr 全部收进 out；返回进程退出码（CreateProcess 失败返回 -1）。
 * 为什么重定向到临时文件而不是管道：管道需要一边读一边等，容易互相阻塞；
 * 探测类命令输出很小，落到临时文件再读最简单也最可靠。 */
        int runCapture(const std::wstring& cmd, std::string& out, DWORD timeoutMs = 30000)
        {
            // 清空输出，避免调用方拿到上一次的内容。
            out.clear();
            // 临时日志文件：放系统临时目录，名字带随机码防并发冲突。
            const std::wstring logPath = xuJoinPath(xuTempDir(), L"xu-cap-" + xuRandomHex(8) + L".log");
            // 安全属性：允许子进程继承句柄，否则重定向无效。
            SECURITY_ATTRIBUTES sa;
            // 结构大小必须填。
            sa.nLength = sizeof(sa);
            // 默认安全描述符。
            sa.lpSecurityDescriptor = nullptr;
            // 关键：句柄可继承。
            sa.bInheritHandle = TRUE;
            // 打开临时文件用于读写（子进程写，父进程读）。
            HANDLE hFile = CreateFileW(logPath.c_str(), GENERIC_WRITE | GENERIC_READ,
                                       FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, CREATE_ALWAYS,
                                       FILE_ATTRIBUTE_TEMPORARY | FILE_ATTRIBUTE_NORMAL, nullptr);
            // 打不开临时文件就没法执行，直接返回失败。
            if (hFile == INVALID_HANDLE_VALUE) return -1;
            // 子进程的 stdin 指向 NUL，防止 ffmpeg 等待键盘输入。
            HANDLE hNul = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                      &sa, OPEN_EXISTING, 0, nullptr);
            // 启动信息。
            STARTUPINFOW si;
            // 必须清零并填 cb，否则 CreateProcessW 会失败。
            ZeroMemory(&si, sizeof(si));
            // 填结构大小。
            si.cb = sizeof(si);
            // 使用我们指定的标准句柄。
            si.dwFlags = STARTF_USESTDHANDLES;
            // 标准输入 = NUL。
            si.hStdInput = (hNul != INVALID_HANDLE_VALUE) ? hNul : hFile;
            // 标准输出与标准错误都指向临时文件（ffmpeg 的信息都在 stderr 里）。
            si.hStdOutput = hFile;
            // 标准错误同上。
            si.hStdError = hFile;
            // 进程信息。
            PROCESS_INFORMATION pi;
            // 清零。
            ZeroMemory(&pi, sizeof(pi));
            // CreateProcessW 要求可写缓冲区，复制一份命令行。
            std::vector<wchar_t> cmdBuf(cmd.begin(), cmd.end());
            // 补字符串结尾。
            cmdBuf.push_back(L'\0');
            // 创建进程：继承句柄 + CREATE_NO_WINDOW（不弹黑框）。
            BOOL ok = CreateProcessW(nullptr, cmdBuf.data(), nullptr, nullptr, TRUE,
                                     CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi);
            // 关闭父进程侧的临时句柄（此时子进程已继承）。
            CloseHandle(hFile);
            // NUL 句柄同样关闭。
            if (hNul != INVALID_HANDLE_VALUE) CloseHandle(hNul);
            // 创建失败：清理临时文件并返回 -1。
            if (!ok)
            {
                // 删掉空日志。
                xuRemoveFile(logPath);
                // 返回失败标记。
                return -1;
            }
            // 主线程句柄用不到，立刻关掉。
            CloseHandle(pi.hThread);
            // 等待进程结束（带超时，避免界面/命令行一直卡住）。
            DWORD wr = WaitForSingleObject(pi.hProcess, timeoutMs);
            // 退出码默认 -1（超时视为失败）。
            DWORD exitCode = (DWORD) - 1;
            // 超时：直接杀进程，防止 ffmpeg 卡在异常输入上。
            if (wr == WAIT_TIMEOUT)
            {
                // 强制结束。
                TerminateProcess(pi.hProcess, (UINT) - 1);
                // 再等一会儿回收。
                WaitForSingleObject(pi.hProcess, 2000);
            }
            // 取真实退出码。
            GetExitCodeProcess(pi.hProcess, &exitCode);
            // 关闭进程句柄。
            CloseHandle(pi.hProcess);
            // 重新打开日志文件读内容（子进程已退出，可以独占读）。
            HANDLE hRead = CreateFileW(logPath.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                       nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
            // 能打开就整块读出来。
            if (hRead != INVALID_HANDLE_VALUE)
            {
                // 文件大小。
                LARGE_INTEGER size;
                // 查询大小。
                GetFileSizeEx(hRead, &size);
                // 上限 4MB，防意外超大输出（ffmpeg -i 对一个几小时的文件也不会有这么大）。
                size_t capped = size_t(size.QuadPart > 4 * 1024 * 1024 ? 4 * 1024 * 1024 : size.QuadPart);
                // 按长度分配。
                out.resize(capped);
                // 实际读到的字节。
                DWORD got = 0;
                // 一次读完。
                if (capped > 0) ReadFile(hRead, &out[0], DWORD(capped), &got, nullptr);
                // 截断到实际长度。
                out.resize(got);
                // 关闭读句柄。
                CloseHandle(hRead);
            }
            // 删除临时文件（不占用磁盘）。
            xuRemoveFile(logPath);
            // 返回退出码。
            return int(exitCode);
        }

        /* 把一行 "key=value" 拆开；value 去掉 ffprobe 加的双引号。 */
        void splitKeyValue(const std::string& line, std::string& key, std::string& value)
        {
            // 找等号位置。
            size_t eq = line.find('=');
            // 没有等号：整行当 key，value 为空。
            if (eq == std::string::npos)
            {
                key = line;
                value.clear();
                return;
            }
            // 等号左边是 key。
            key = line.substr(0, eq);
            // 等号右边是 value。
            value = line.substr(eq + 1);
            // ffprobe flat 输出会给字符串值加双引号，这里统一去掉。
            if (value.size() >= 2 && value.front() == '"' && value.back() == '"')
            {
                value = value.substr(1, value.size() - 2);
            }
        }

        /* 从 "Duration: 00:01:23.45" 里解析秒数；解析不到返回 0。 */
        double parseDurationText(const std::string& text)
        {
            // 找时长关键字。
            size_t pos = text.find("Duration:");
            // 没找到就没有时长信息。
            if (pos == std::string::npos) return 0.0;
            // 冒号后面的部分。
            std::string rest = text.substr(pos + 9);
            // 逗号换成点，兼容某些本地化输出用逗号做小数点。
            std::replace(rest.begin(), rest.end(), ',', '.');
            // 依次解析 时:分:秒（分钟可能只有一位）。
            int hh = 0, mm = 0;
            // 秒用浮点。
            double ss = 0.0;
            // 三个字段都解析成功才算有效。
            if (sscanf(rest.c_str(), " %d:%d:%lf", &hh, &mm, &ss) < 3) return 0.0;
            // 换算成总秒数。
            return hh * 3600.0 + mm * 60.0 + ss;
        }

        /* 从一行文本里解析 "1920x1080" 形式的分辨率；失败返回 false。 */
        bool parseResolution(const std::string& line, int& w, int& h)
        {
            // 逐个字符扫描，找“数字 x 数字”的组合。
            for (size_t i = 0; i + 2 < line.size(); ++i)
            {
                // 需要以数字开头。
                if (!isdigit((unsigned char)line[i])) continue;
                // 向左必须不是数字（保证是数字的开头）。
                if (i > 0 && isdigit((unsigned char)line[i - 1])) continue;
                // 找这一串数字的结尾。
                size_t j = i;
                // 连续数字。
                while (j < line.size() && isdigit((unsigned char)line[j])) ++j;
                // 数字后必须是 x 或 X。
                if (j >= line.size() || (line[j] != 'x' && line[j] != 'X')) continue;
                // x 后必须是数字。
                size_t k = j + 1;
                // 这里要至少一位数字。
                if (k >= line.size() || !isdigit((unsigned char)line[k])) continue;
                // 找第二个数字的结尾。
                size_t m = k;
                // 连续数字。
                while (m < line.size() && isdigit((unsigned char)line[m])) ++m;
                // 后面必须是结束符或分隔符，避免把 "10x20x30" 误判。
                if (m < line.size())
                {
                    // 允许的分隔符集合。
                    char c = line[m];
                    // 只接受空白、逗号、方括号、圆括号。
                    if (!(c == ' ' || c == ',' || c == '[' || c == '(' || c == '\t' || c == '\r')) continue;
                }
                // 转成整数：宽。
                w = atoi(line.substr(i, j - i).c_str());
                // 高。
                h = atoi(line.substr(k, m - k).c_str());
                // 合理性检查：分辨率不可能小于 16，也不可能大于 20000。
                if (w >= 16 && h >= 16 && w <= 20000 && h <= 20000) return true;
            }
            // 没解析到。
            return false;
        }

        /* 在文本里找 "rotation" 角度（ffmpeg 输出形如 "rotation of -90"）。 */
        int parseRotationText(const std::string& text)
        {
            // 找关键字。
            size_t pos = text.find("rotation of");
            // 没找到就当作 0 度。
            if (pos == std::string::npos) return 0;
            // 关键字后面的部分。
            const char* p = text.c_str() + pos + 11;
            // 跳过空白。
            while (*p == ' ') ++p;
            // 转成整数（可能带负号）。
            return atoi(p);
        }

        /* 用 ffprobe 的 flat 输出解析媒体信息；解析不到返回 false。 */
        bool probeWithFfprobe(const std::wstring& ffprobe, const std::wstring& path, MediaInfo& info)
        {
            // 组装命令：只取需要的字段，flat 输出是逐行的 key=value，最好解析。
            std::wstring cmd = xuQuoteArg(ffprobe);
            // 只输出错误级别日志，避免刷屏。
            cmd += L" -v error -show_entries stream=codec_type,width,height,duration"
                L":stream_tags=rotate:stream_side_data=rotation:format=duration";
            // flat 输出格式。
            cmd += L" -of flat ";
            // 输入文件路径（带引号）。
            cmd += xuQuoteArg(path);
            // 执行并取输出。
            std::string out;
            // 退出码。
            int rc = runCapture(cmd, out);
            // ffprobe 失败或没输出，交给上层走 ffmpeg 兜底。
            if (rc != 0 || out.empty()) return false;
            // 每个流的信息：索引 → 结构。
            struct StreamBits
            {
                std::string type; // codec_type
                int width = 0; // 宽
                int height = 0; // 高
                double duration = 0; // 流时长
                int rotation = 0; // 旋转角
            };
            // 最多 32 个流，够任何容器用了。
            std::map<int, StreamBits> streams;
            // 容器时长（format.duration 最准）。
            double formatDuration = 0.0;
            // 按行解析。
            size_t pos = 0;
            // 逐行扫描。
            while (pos <= out.size())
            {
                // 找行尾。
                size_t nl = out.find('\n', pos);
                // 最后一行没有换行符。
                if (nl == std::string::npos) nl = out.size();
                // 取出这一行并去掉回车。
                std::string line = out.substr(pos, nl - pos);
                // 去掉行尾 \r（Windows 换行）。
                while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) line.pop_back();
                // 推进到下一行。
                pos = nl + 1;
                // 空行跳过。
                if (line.empty()) continue;
                // 拆 key=value。
                std::string key, value;
                // 调用拆分工具。
                splitKeyValue(line, key, value);
                // 容器时长单独处理。
                if (key == "format.duration")
                {
                    // 转成浮点。
                    formatDuration = atof(value.c_str());
                    // 继续下一行。
                    continue;
                }
                // 只关心 streams.stream.N.<field> 这种键。
                const std::string prefix = "streams.stream.";
                // 前缀不匹配就跳过。
                if (key.compare(0, prefix.size(), prefix) != 0) continue;
                // 取索引部分：prefix 之后到下一个点。
                size_t dot = key.find('.', prefix.size());
                // 没有字段部分说明格式不认识，跳过。
                if (dot == std::string::npos) continue;
                // 流索引。
                int idx = atoi(key.substr(prefix.size(), dot - prefix.size()).c_str());
                // 字段名（可能带 tags./side_data_list. 前缀）。
                std::string field = key.substr(dot + 1);
                // 按字段填值。
                if (field == "codec_type")
                {
                    // 记录流类型，用于判断“第一条视频流”。
                    streams[idx].type = value;
                }
                else if (field == "width")
                {
                    // 宽。
                    streams[idx].width = atoi(value.c_str());
                }
                else if (field == "height")
                {
                    // 高。
                    streams[idx].height = atoi(value.c_str());
                }
                else if (field == "duration")
                {
                    // 流时长（容器没写 format.duration 时用它）。
                    streams[idx].duration = atof(value.c_str());
                }
                else if (field == "tags.rotate")
                {
                    // 老式旋转元数据（标签形式）。
                    streams[idx].rotation = atoi(value.c_str());
                }
                else if (field.size() > 17 && field.compare(0, 17, "side_data_list.0.") == 0
                    && field.substr(17) == "rotation")
                {
                    // 新式旋转元数据（side data 形式），角度可能是浮点。
                    streams[idx].rotation = int(atof(value.c_str()));
                }
            }
            // 第一条视频流的下标，-1 表示没有。
            int videoIdx = -1;
            // 遍历所有流。
            for (const auto& kv : streams)
            {
                // 找到第一条视频流就记住下标。
                if (kv.second.type == "video" && videoIdx < 0) videoIdx = kv.first;
                // 任意音频流都认为有声音。
                if (kv.second.type == "audio") info.hasAudio = true;
            }
            // 没有视频流：返回 false 让上层用 ffmpeg 兜底再试一次。
            if (videoIdx < 0) return false;
            // 取视频流的宽高。
            info.width = streams[videoIdx].width;
            // 高。
            info.height = streams[videoIdx].height;
            // 时长为 0 时退回用流自己的时长。
            info.duration = formatDuration > 0.0 ? formatDuration : streams[videoIdx].duration;
            // 旋转 90/270 度要交换宽高，否则字符画比例会歪。
            int rot = streams[videoIdx].rotation % 360;
            // 负角度统一成 0~359。
            if (rot < 0) rot += 360;
            // 90/270 才需要交换。
            if (rot == 90 || rot == 270) std::swap(info.width, info.height);
            // 宽高非法视为解析失败。
            if (info.width <= 0 || info.height <= 0) return false;
            // 解析成功。
            return true;
        }

        /* 用 `ffmpeg -i` 的文本输出兜底解析（没有 ffprobe 时）。 */
        void probeWithFfmpegText(const std::wstring& ffmpeg, const std::wstring& path, MediaInfo& info)
        {
            // 组装命令：-i 只读输入，退出码非 0 是正常的。
            std::wstring cmd = xuQuoteArg(ffmpeg) + L" -hide_banner -nostdin -v info -i " + xuQuoteArg(path);
            // 收集输出。
            std::string out;
            // 退出码不关心（读输入必然返回 1）。
            runCapture(cmd, out);
            // 时长：优先用 Duration 行。
            info.duration = parseDurationText(out);
            // 逐行找视频流/音频流。
            bool videoFound = false;
            // 行扫描位置。
            size_t pos = 0;
            // 逐行处理。
            while (pos <= out.size())
            {
                // 找行尾。
                size_t nl = out.find('\n', pos);
                // 最后一行。
                if (nl == std::string::npos) nl = out.size();
                // 取行。
                std::string line = out.substr(pos, nl - pos);
                // 下一行起点。
                pos = nl + 1;
                // 有音频流就记下来。
                if (line.find("Audio:") != std::string::npos) info.hasAudio = true;
                // 第一条不是封面图的视频流行里解析分辨率。
                if (!videoFound && line.find("Video:") != std::string::npos
                    && line.find("attached pic") == std::string::npos)
                {
                    // 尝试解析宽x高。
                    if (parseResolution(line, info.width, info.height)) videoFound = true;
                }
            }
            // 旋转信息在这一段输出里，单独解析一次。
            int rot = parseRotationText(out) % 360;
            // 负数归一。
            if (rot < 0) rot += 360;
            // 90/270 需要交换宽高。
            if (rot == 90 || rot == 270) std::swap(info.width, info.height);
            // 没找到视频流就写好错误原因。
            if (!videoFound || info.width <= 0 || info.height <= 0)
            {
                info.error = "no usable video stream in file";
            }
        }

        /* 在候选目录里找某个工具的 exe。 */
        std::wstring findToolInDirs(const std::wstring& exeName, const std::vector<std::wstring>& dirs)
        {
            // 逐个目录拼路径检查。
            for (const std::wstring& d : dirs)
            {
                // 空目录跳过（避免拼出 "\ffmpeg.exe"）。
                if (d.empty()) continue;
                // 拼完整路径。
                std::wstring p = xuJoinPath(d, exeName);
                // 存在即命中。
                if (xuIsFile(p)) return p;
            }
            // 都没找到。
            return std::wstring();
        }

        /* 候选目录列表：程序自带优先，其次是常见安装位置（与 SPEC 第 1 节第 11 条一致）。 */
        std::vector<std::wstring> candidateDirs()
        {
            // exe 所在目录。
            const std::wstring exeDir = xuExeDir();
            // 上一级目录（开发态：exe 在 build/ 下，ffmpeg 在工程根目录）。
            const std::wstring parent = xuDirOf(exeDir);
            // 按优先级排列。
            std::vector<std::wstring> dirs;
            // 环境变量 XU_FFMPEG 优先（便于批处理临时指定）。
            wchar_t env[1024];
            // 读取环境变量。
            DWORD n = GetEnvironmentVariableW(L"XU_FFMPEG", env, 1024);
            // 读到就把它的目录插到最前面（可能直接指向 exe，也可能指向目录）。
            if (n > 0 && n < 1024)
            {
                // 转成 wstring。
                std::wstring v(env, n);
                // 是文件就取目录，是目录就原样使用。
                dirs.push_back(xuIsFile(v) ? xuDirOf(v) : v);
            }
            // 程序目录下的 ffmpeg 子目录（随包分发）。
            dirs.push_back(xuJoinPath(exeDir, L"ffmpeg"));
            // 有些发行版多一层 bin。
            dirs.push_back(xuJoinPath(exeDir, L"ffmpeg\\bin"));
            // exe 同级（绿色版常见）。
            dirs.push_back(exeDir);
            // exe 同级的 bin。
            dirs.push_back(xuJoinPath(exeDir, L"bin"));
            // 开发态的上一级 ffmpeg。
            dirs.push_back(xuJoinPath(parent, L"ffmpeg"));
            // Windows 常见安装位置。
            dirs.push_back(L"C:\\ffmpeg\\bin");
            // Program Files 下。
            dirs.push_back(L"C:\\Program Files\\ffmpeg\\bin");
            // 直接装在 C:\ffmpeg 的情况。
            dirs.push_back(L"C:\\ffmpeg");
            // 返回候选列表。
            return dirs;
        }
    } // namespace

    // 给参数加双引号：路径含空格/中文时必须，且 ffmpeg 支持带引号的参数。
    std::wstring xuQuoteArg(const std::wstring& arg)
    {
        // 已经在引号里就不重复加。
        if (!arg.empty() && arg.front() == L'"' && arg.back() == L'"') return arg;
        // 常规情况：两边加引号。
        return L"\"" + arg + L"\"";
    }

    // ffmpeg 通用参数。
    std::vector<std::wstring> xuFfmpegBaseFlags()
    {
        // -hide_banner 去掉版本横幅，-nostdin 防止后台等待键盘导致卡死。
        return {L"-hide_banner", L"-nostdin"};
    }

    // 同步执行命令并收集输出：自检里生成测试视频要用。
    int xuRunCommand(const std::wstring& cmd, std::string& out, unsigned long timeoutMs)
    {
        // 直接转发到内部实现（捕获输出到临时文件，避免管道阻塞）。
        return runCapture(cmd, out, (DWORD)timeoutMs);
    }

    // 定位 ffmpeg。
    std::wstring xuFindFfmpeg()
    {
        // 1) 注册表里用户手动指定的路径（最优先，用户明确选择过）。
        const std::wstring remembered = regGetString(L"ffmpeg");
        // 路径还有效就直接用（文件可能被用户删了，所以要再校验）。
        if (!remembered.empty() && xuIsFile(remembered)) return remembered;
        // 2) 候选目录（含环境变量、程序目录、常见安装位置）。
        std::wstring found = findToolInDirs(L"ffmpeg.exe", candidateDirs());
        // 找到就返回。
        if (!found.empty()) return found;
        // 3) 系统 PATH。
        wchar_t buf[1024];
        // SearchPathW 会按 PATH 与 PATHEXT 搜索。
        DWORD n = SearchPathW(nullptr, L"ffmpeg.exe", nullptr, 1024, buf, nullptr);
        // 命中则返回绝对路径。
        if (n > 0 && n < 1024) return std::wstring(buf, n);
        // 全都没找到。
        return std::wstring();
    }

    // 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。
    std::wstring xuFindFfprobe(const std::wstring& ffmpegPath)
    {
        // 有 ffmpeg 路径就先看它旁边。
        if (!ffmpegPath.empty())
        {
            // 同目录下的 ffprobe.exe。
            std::wstring p = xuJoinPath(xuDirOf(ffmpegPath), L"ffprobe.exe");
            // 存在就用它。
            if (xuIsFile(p)) return p;
        }
        // 退回到候选目录与 PATH。
        std::wstring found = findToolInDirs(L"ffprobe.exe", candidateDirs());
        // 命中返回。
        if (!found.empty()) return found;
        // 最后查 PATH。
        wchar_t buf[1024];
        // 搜索 ffprobe。
        DWORD n = SearchPathW(nullptr, L"ffprobe.exe", nullptr, 1024, buf, nullptr);
        // 命中返回。
        if (n > 0 && n < 1024) return std::wstring(buf, n);
        // 没有 ffprobe（程序会用 ffmpeg -i 兜底）。
        return std::wstring();
    }

    // 定位 ffplay：只用于播放原视频声音。
    std::wstring xuFindFfplay(const std::wstring& ffmpegPath)
    {
        // 先看 ffmpeg 旁边。
        if (!ffmpegPath.empty())
        {
            // 同目录的 ffplay.exe。
            std::wstring p = xuJoinPath(xuDirOf(ffmpegPath), L"ffplay.exe");
            // 存在即用。
            if (xuIsFile(p)) return p;
        }
        // 候选目录。
        std::wstring found = findToolInDirs(L"ffplay.exe", candidateDirs());
        // 命中返回。
        if (!found.empty()) return found;
        // PATH 搜索。
        wchar_t buf[1024];
        // 搜索 ffplay。
        DWORD n = SearchPathW(nullptr, L"ffplay.exe", nullptr, 1024, buf, nullptr);
        // 命中返回。
        if (n > 0 && n < 1024) return std::wstring(buf, n);
        // 没有 ffplay（则只显示画面、不发声）。
        return std::wstring();
    }

    // 校验用户手动指定的 ffmpeg：跑一次 -version，成功才写入记忆。
    bool xuValidateAndRememberFfmpeg(const std::wstring& path)
    {
        // 路径必须存在且是文件。
        if (!xuIsFile(path)) return false;
        // 组装 `ffmpeg -version`，-nostdin 防止卡住。
        std::string out;
        // 执行并取退出码。
        int rc = runCapture(xuQuoteArg(path) + L" -version", out, 15000);
        // 退出码非 0 视为不可用。
        if (rc != 0) return false;
        // 输出里必须提到 ffmpeg，排除选错文件（比如选成 ffplay 或记事本）。
        if (out.find("ffmpeg") == std::string::npos) return false;
        // 校验通过，记进注册表，下次启动直接命中。
        regSetString(L"ffmpeg", path);
        // 返回成功。
        return true;
    }

    // 媒体探测：ffprobe 优先，ffmpeg -i 兜底。
    MediaInfo xuProbeMedia(const std::wstring& path)
    {
        // 结果结构。
        MediaInfo info;
        // 输入不存在时直接给出明确错误。
        if (!xuIsFile(path))
        {
            // 错误信息（英文，便于命令行与日志阅读）。
            info.error = "input file not found";
            // 直接返回。
            return info;
        }
        // 找 ffmpeg。
        const std::wstring ffmpeg = xuFindFfmpeg();
        // 找 ffprobe（可能不存在）。
        const std::wstring ffprobe = xuFindFfprobe(ffmpeg);
        // 有 ffprobe 就用它（字段齐全、解析稳定）。
        if (!ffprobe.empty())
        {
            // 尝试解析。
            MediaInfo probeInfo;
            // 成功就返回。
            if (probeWithFfprobe(ffprobe, path, probeInfo)) return probeInfo;
        }
        // 没有 ffprobe 或解析失败，用 ffmpeg -i 文本兜底。
        if (!ffmpeg.empty())
        {
            // 兜底解析。
            MediaInfo textInfo;
            // 解析（失败会在 textInfo.error 里写原因）。
            probeWithFfmpegText(ffmpeg, path, textInfo);
            // 只要拿到宽高就算成功。
            if (textInfo.width > 0 && textInfo.height > 0) return textInfo;
            // 否则把错误信息带回去。
            if (textInfo.error.empty()) textInfo.error = "cannot parse media info";
            // 返回失败结果。
            return textInfo;
        }
        // ffmpeg 也没找到。
        info.error = "ffmpeg / ffprobe not found";
        // 返回。
        return info;
    }

    // 实测编码器是否可用：用 1 帧黑画面真的编码一次。
    bool xuProbeEncoder(const std::wstring& ffmpeg, const std::string& encoder, int width, int height)
    {
        // 没有 ffmpeg 就不用试。
        if (ffmpeg.empty()) return false;
        // 宽高至少 2（有些编码器不接受 1 像素）。
        if (width < 2) width = 2;
        // 同上。
        if (height < 2) height = 2;
        // 组装一条最小可用的编码命令：黑色 1 帧 → null 输出。
        std::wstring cmd = xuQuoteArg(ffmpeg) + L" -hide_banner -nostdin -v error";
        // lavfi 生成纯黑画面（0.1 秒足够初始化编码器）。
        cmd += L" -f lavfi -i color=c=black:s=" + std::to_wstring(width) + L"x"
            + std::to_wstring(height) + L":r=1:d=0.1";
        // 只编 1 帧。
        cmd += L" -frames:v 1 -c:v " + xuWiden(encoder);
        // yuv420p 是最通用的像素格式。
        cmd += L" -pix_fmt yuv420p -f null -";
        // 执行并吞掉输出。
        std::string out;
        // 超时 20 秒：显卡驱动异常时可能卡住，必须给上限。
        int rc = runCapture(cmd, out, 20000);
        // 退出码 0 才算真的可用。
        return rc == 0;
    }

    // 编码器候选：用户偏好 → 显卡 → CPU。
    std::vector<std::string> xuEncoderCandidates(const std::string& pref, bool hevc)
    {
        // 显卡编码器的前缀。
        const std::string prefix = hevc ? "hevc_" : "h264_";
        // CPU 编码器（永远作为最后的兜底）。
        const std::string cpu = hevc ? "libx265" : "libx264";
        // 偏好统一小写，兼容界面传上来的大写。
        std::string p = pref;
        // 转小写。
        for (char& c : p) c = char(tolower((unsigned char)c));
        // 空值按 auto 处理。
        if (p.empty()) p = "auto";
        // 结果列表。
        std::vector<std::string> out;
        // 用户没强制 CPU 时才尝试显卡编码器。
        if (p != "cpu")
        {
            // auto 表示三种显卡编码器都试。
            const bool autoMode = (p == "auto");
            // NVENC（NVIDIA）。
            if (autoMode || p == "nvenc") out.push_back(prefix + "nvenc");
            // QSV（Intel）。
            if (autoMode || p == "qsv") out.push_back(prefix + "qsv");
            // AMF（AMD）。
            if (autoMode || p == "amf") out.push_back(prefix + "amf");
        }
        // 最后一定追加 CPU 编码器。
        out.push_back(cpu);
        // 去重但保持顺序（避免用户传 "cpu,cpu" 之类的怪参数）。
        std::vector<std::string> uniq;
        // 逐个检查。
        for (const std::string& e : out)
        {
            // 没出现过才加入。
            if (std::find(uniq.begin(), uniq.end(), e) == uniq.end()) uniq.push_back(e);
        }
        // 返回候选。
        return uniq;
    }

    // 质量参数：CPU 用 CRF，显卡编码器用码率（兼容性最好）。
    std::vector<std::wstring> xuQualityArgs(const std::string& encoder, int quality)
    {
        // 质量限制在 0~2。
        if (quality < 0) quality = 0;
        // 同上。
        if (quality > 2) quality = 2;
        // CPU 编码器（libx264/libx265）用 CRF。
        if (encoder.compare(0, 4, "libx") == 0)
        {
            // 三档 CRF：H.265 同画质下比 H.264 高 2~5，这里分别取值，与原版一致。
            static const int kCrf264[3] = {18, 23, 28};
            // H.265 的 CRF 表。
            static const int kCrf265[3] = {20, 26, 30};
            // 按编码器选表。
            const int crf = (encoder == "libx265") ? kCrf265[quality] : kCrf264[quality];
            // preset 用 medium，速度/画质平衡。
            return {L"-preset", L"medium", L"-crf", std::to_wstring(crf)};
        }
        // 显卡编码器统一用码率。
        const wchar_t* bitrate = (quality == 0) ? L"10M" : (quality == 1 ? L"6M" : L"3M");
        // 返回码率参数。
        return {L"-b:v", bitrate};
    }

    /* ---------------------------------------------------------------------------
 * XuProcess：子进程管道封装
 * -------------------------------------------------------------------------*/

    // 构造：全部句柄置空。
    XuProcess::XuProcess() = default;

    // 析构：只关闭句柄，不主动杀进程（调用方负责 Kill，避免误杀）。
    XuProcess::~XuProcess()
    {
        // 关闭所有残留句柄。
        closeAll();
    }

    // 关闭并清空句柄。
    void XuProcess::closeAll()
    {
        // stdin 写入端。
        if (inWrite_)
        {
            CloseHandle((HANDLE)inWrite_);
            inWrite_ = nullptr;
        }
        // stdout 读取端。
        if (outRead_)
        {
            CloseHandle((HANDLE)outRead_);
            outRead_ = nullptr;
        }
        // 进程句柄。
        if (process_)
        {
            CloseHandle((HANDLE)process_);
            process_ = nullptr;
        }
        // 线程句柄。
        if (thread_)
        {
            CloseHandle((HANDLE)thread_);
            thread_ = nullptr;
        }
    }

    // 启动进程。
    bool XuProcess::start(const std::wstring& cmd, bool wantStdin, bool wantStdout,
                          const std::wstring& errLog)
    {
        // 先清理上一次的句柄，允许对象复用。
        closeAll();
        // 安全属性：管道句柄需要可继承。
        SECURITY_ATTRIBUTES sa;
        // 结构大小。
        sa.nLength = sizeof(sa);
        // 默认安全描述符。
        sa.lpSecurityDescriptor = nullptr;
        // 可继承。
        sa.bInheritHandle = TRUE;
        // 子进程 stdin 的读取端 / 父进程写入端。
        HANDLE inRead = nullptr, inWrite = nullptr;
        // 子进程 stdout 的写入端 / 父进程读取端。
        HANDLE outRead = nullptr, outWrite = nullptr;
        // 需要可写 stdin 时建管道。
        if (wantStdin)
        {
            // 建管道。
            if (!CreatePipe(&inRead, &inWrite, &sa, 0)) return false;
            // 父进程这一端不能被继承，否则关闭后子进程也收不到 EOF。
            SetHandleInformation(inWrite, HANDLE_FLAG_INHERIT, 0);
        }
        // 需要可读 stdout 时建管道。
        if (wantStdout)
        {
            // 建管道。
            if (!CreatePipe(&outRead, &outWrite, &sa, 0))
            {
                // 失败要把已建的 stdin 管道关掉，防止泄漏。
                if (inRead) CloseHandle(inRead);
                // 同上。
                if (inWrite) CloseHandle(inWrite);
                // 返回失败。
                return false;
            }
            // 父进程读取端不可继承。
            SetHandleInformation(outRead, HANDLE_FLAG_INHERIT, 0);
        }
        // stderr 重定向目标：有日志路径就写文件，否则丢弃到 NUL。
        HANDLE errHandle = INVALID_HANDLE_VALUE;
        // 打开日志文件（可继承，追加写无所谓，每次导出用新文件名）。
        if (!errLog.empty())
        {
            // CREATE_ALWAYS：同名覆盖（临时日志名带随机码，不会撞）。
            errHandle = CreateFileW(errLog.c_str(), GENERIC_WRITE,
                                    FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, CREATE_ALWAYS,
                                    FILE_ATTRIBUTE_NORMAL, nullptr);
        }
        // NUL 设备：给不需要的方向使用，避免句柄为 NULL 时子进程行为异常。
        HANDLE nulHandle = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE,
                                       FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                                       OPEN_EXISTING, 0, nullptr);
        // 启动信息。
        STARTUPINFOW si;
        // 清零。
        ZeroMemory(&si, sizeof(si));
        // 结构大小。
        si.cb = sizeof(si);
        // 使用指定句柄。
        si.dwFlags = STARTF_USESTDHANDLES;
        // stdin：需要就给管道读端，否则给 NUL。
        si.hStdInput = wantStdin ? inRead : nulHandle;
        // stdout：需要就给管道写端，否则给 NUL。
        si.hStdOutput = wantStdout ? outWrite : nulHandle;
        // stderr：日志文件优先，否则 NUL（绝不接管道，长视频会塞满）。
        si.hStdError = (errHandle != INVALID_HANDLE_VALUE) ? errHandle : nulHandle;
        // 进程信息。
        PROCESS_INFORMATION pi;
        // 清零。
        ZeroMemory(&pi, sizeof(pi));
        // 命令行需要可写缓冲。
        std::vector<wchar_t> cmdBuf(cmd.begin(), cmd.end());
        // 结尾 0。
        cmdBuf.push_back(L'\0');
        // 创建进程。
        BOOL ok = CreateProcessW(nullptr, cmdBuf.data(), nullptr, nullptr, TRUE,
                                 CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi);
        // 关闭父进程侧的“子端”句柄（子进程已经继承了自己的副本）。
        if (inRead) CloseHandle(inRead);
        // stdout 写端同理。
        if (outWrite) CloseHandle(outWrite);
        // 关闭日志句柄（子进程已继承）。
        if (errHandle != INVALID_HANDLE_VALUE) CloseHandle(errHandle);
        // 关闭 NUL 句柄。
        if (nulHandle != INVALID_HANDLE_VALUE) CloseHandle(nulHandle);
        // 创建失败：关掉父进程侧的管道，返回 false。
        if (!ok)
        {
            // stdin 写入端。
            if (inWrite) CloseHandle(inWrite);
            // stdout 读取端。
            if (outRead) CloseHandle(outRead);
            // 失败。
            return false;
        }
        // 保存句柄。
        process_ = pi.hProcess;
        // 线程句柄。
        thread_ = pi.hThread;
        // stdin 写入端。
        inWrite_ = inWrite;
        // stdout 读取端。
        outRead_ = outRead;
        // 成功。
        return true;
    }

    // 读满 n 字节（管道可能一次只给一部分，必须循环）。
    bool XuProcess::readExact(void* buf, size_t n, size_t& got)
    {
        // 已读字节数。
        got = 0;
        // 没有读取端就直接失败。
        if (!outRead_) return false;
        // 转成字节指针方便偏移。
        unsigned char* p = reinterpret_cast<unsigned char*>(buf);
        // 循环直到读满或遇到 EOF。
        while (got < n)
        {
            // 本次想读多少。
            DWORD want = DWORD(std::min<size_t>(n - got, 1u << 20));
            // 实际读到多少。
            DWORD readBytes = 0;
            // 阻塞读（管道里没数据时会等待，这正是我们要的“跟随解码速度”）。
            if (!ReadFile((HANDLE)outRead_, p + got, want, &readBytes, nullptr)) break;
            // 读到 0 字节说明对端关闭（EOF）。
            if (readBytes == 0) break;
            // 累加。
            got += readBytes;
        }
        // 正好读满才算成功（不足一帧说明视频提前结束，调用方必须当异常处理）。
        return got == n;
    }

    // 写全部字节（阻塞形成背压）。
    bool XuProcess::writeAll(const void* buf, size_t n)
    {
        // 没有写入端就失败。
        if (!inWrite_) return false;
        // 字节指针。
        const unsigned char* p = reinterpret_cast<const unsigned char*>(buf);
        // 已写字节数。
        size_t written = 0;
        // 循环写满。
        while (written < n)
        {
            // 本次写入长度。
            DWORD chunk = DWORD(std::min<size_t>(n - written, 1u << 20));
            // 实际写入。
            DWORD wrote = 0;
            // 写管道：阻塞直到编码器消费掉，这就是背压。
            if (!WriteFile((HANDLE)inWrite_, p + written, chunk, &wrote, nullptr)) return false;
            // 写入 0 字节也算失败（管道断了）。
            if (wrote == 0) return false;
            // 累加。
            written += wrote;
        }
        // 全部写完。
        return true;
    }

    // 关闭 stdin。
    bool XuProcess::closeStdin()
    {
        // 没写入端说明已经关过。
        if (!inWrite_) return false;
        // 关闭句柄，子进程会读到 EOF 并开始收尾。
        CloseHandle((HANDLE)inWrite_);
        // 置空，避免重复关闭。
        inWrite_ = nullptr;
        // 成功。
        return true;
    }

    // 等待进程结束。
    int XuProcess::wait()
    {
        // 没有进程句柄就失败。
        if (!process_) return -1;
        // 无限等待（导出编码收尾可能要几分钟，不能设短超时）。
        WaitForSingleObject((HANDLE)process_, INFINITE);
        // 退出码。
        DWORD code = (DWORD) - 1;
        // 取退出码。
        GetExitCodeProcess((HANDLE)process_, &code);
        // 返回。
        return int(code);
    }

    // 进程是否还在跑。
    bool XuProcess::alive()
    {
        // 没有句柄视为已结束。
        if (!process_) return false;
        // 0 超时探测。
        return WaitForSingleObject((HANDLE)process_, 0) == WAIT_TIMEOUT;
    }

    // 强制终止进程。
    void XuProcess::kill()
    {
        // 没有句柄就没啥可做。
        if (!process_) return;
        // 还在跑才需要终止。
        if (alive())
        {
            // 强制结束（退出码随便给一个非 0 值）。
            TerminateProcess((HANDLE)process_, (UINT) - 1);
            // 等 2 秒回收，避免僵尸进程。
            WaitForSingleObject((HANDLE)process_, 2000);
        }
    }
} // namespace xu