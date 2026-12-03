// 徐某 ffmpeg 工具定位与子进程封装（C# 版）。
// 职责：找到随包的 ffmpeg/ffprobe/ffplay，记住用户手动指定的路径，安全地启动/回收子进程。
// 为什么需要这一层：目标机器不允许装任何运行库，所有媒体能力都必须来自程序目录里的 exe；
// 同时 GUI 里到处都要“跑一下命令看结果”，统一封装可以避免黑框弹出、卡死、僵尸进程。
// 用到的知识：Windows 子进程隐藏控制台的 CREATE_NO_WINDOW 标志、进程重定向管道、
// 以及“程序目录优先”的查找顺序（保证不被用户机器上旧版 ffmpeg 干扰）。

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;

namespace XuMouAscii.Media
{
    /// <summary>ffmpeg 工具集定位器：静态类，全进程共用一份记忆路径。</summary>
    public static class FfmpegTools
    {
        // Windows 下隐藏黑框的标志位（CreateNoWindow 对某些 ffmpeg 版本不够，再加这个更保险）。
        public const int CreateNoWindowFlag = 0x08000000;

        // 记忆路径文件：%APPDATA%\XuMouAscii\ffmpeg.txt，只存一行绝对路径。
        private static string SettingsFile =>
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                         "XuMouAscii", "ffmpeg.txt");

        /// <summary>程序所在目录：单文件发布时是 exe 所在目录，开发时是 bin\Debug\net8.0-windows。</summary>
        public static string AppDir
        {
            get
            {
                // AppContext.BaseDirectory 以反斜杠结尾，去掉尾部符号便于拼接。
                string d = AppContext.BaseDirectory;
                // 去掉结尾的目录分隔符，避免出现“\\”。
                return d.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            }
        }

        /// <summary>用户上次手动指定的 ffmpeg 路径；没有则返回空串。</summary>
        public static string RememberedPath
        {
            get
            {
                try
                {
                    // 设置文件不存在 → 没有记忆。
                    if (!File.Exists(SettingsFile)) return string.Empty;
                    // 读取第一行（可能有 BOM，用 Trim 去掉）。
                    string p = File.ReadAllLines(SettingsFile, Encoding.UTF8)[0].Trim();
                    // 记忆的路径可能已被用户删除，存在才算有效。
                    return File.Exists(p) ? p : string.Empty;
                }
                catch (Exception)
                {
                    // 任何读盘异常都当成“没有记忆”，不影响启动。
                    return string.Empty;
                }
            }
        }

        /// <summary>记住用户手动定位到的 ffmpeg（先校验能跑起来再存）。</summary>
        public static bool Remember(string ffmpegExe)
        {
            // 路径为空或文件不存在直接失败。
            if (string.IsNullOrWhiteSpace(ffmpegExe) || !File.Exists(ffmpegExe)) return false;
            try
            {
                // 目录不存在就创建（首次运行 %APPDATA%\XuMouAscii 不存在）。
                string dir = Path.GetDirectoryName(SettingsFile)!;
                Directory.CreateDirectory(dir);
                // 写入绝对路径，单行。
                File.WriteAllText(SettingsFile, Path.GetFullPath(ffmpegExe), Encoding.UTF8);
                return true;                                          // 记忆成功
            }
            catch (Exception)
            {
                // 无写权限等异常：记忆失败但不影响本次使用。
                return false;
            }
        }

        /// <summary>按优先级列出可能存放 ffmpeg 的目录。</summary>
        private static List<string> CandidateDirs()
        {
            // 程序目录（随包分发的位置，优先级最高）。
            string baseDir = AppDir;
            // 开发/调试时 ffmpeg 在工程根目录，所以父目录也纳入候选。
            string parent = Path.GetDirectoryName(baseDir) ?? baseDir;
            var dirs = new List<string>
            {
                Path.Combine(baseDir, "ffmpeg"),          // 随包：<程序目录>\ffmpeg（SPEC 规定）
                Path.Combine(baseDir, "ffmpeg", "bin"),   // 有些发行包多一层 bin
                baseDir,                                   // 与 exe 同级
                Path.Combine(baseDir, "bin"),              // <程序目录>\bin
                Path.Combine(parent, "ffmpeg"),            // 开发态：工程根\ffmpeg
            };
            // 环境变量 XU_FFMPEG：便于批处理/自动化临时指定（可指向目录或 exe）。
            string env = Environment.GetEnvironmentVariable("XU_FFMPEG") ?? string.Empty;
            if (env.Length > 0)
            {
                // 指向文件时取它所在目录。
                dirs.Insert(0, Directory.Exists(env) ? env : Path.GetDirectoryName(env) ?? string.Empty);
            }
            // 用户记忆路径（“自动定位失败后手动指定”的产物）。
            string remembered = RememberedPath;
            if (remembered.Length > 0)
            {
                // 记忆的是 exe，取它所在目录插到最前面（用户手动指定过就以它为准）。
                dirs.Insert(0, Path.GetDirectoryName(remembered)!);
            }
            // 常见安装位置（作者/运维手工装过的机器）。
            dirs.Add(@"C:\ffmpeg\bin");
            dirs.Add(@"C:\Program Files\ffmpeg\bin");
            dirs.Add(@"C:\ProgramData\chocolatey\bin");
            return dirs;
        }

        /// <summary>在候选目录和 PATH 中查找指定工具（不带 .exe 后缀），返回绝对路径或空串。</summary>
        public static string FindTool(string name)
        {
            // 拼上 Windows 的可执行后缀。
            string exe = name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ? name : name + ".exe";
            // 1) 候选目录逐个尝试。
            foreach (string d in CandidateDirs())
            {
                // 空目录项跳过（环境变量给了空串的情况）。
                if (string.IsNullOrWhiteSpace(d)) continue;
                // 拼出完整路径。
                string p = Path.Combine(d, exe);
                // 文件存在即命中。
                if (File.Exists(p)) return Path.GetFullPath(p);
            }
            // 2) 系统 PATH（兼容机器上已经装过 ffmpeg 的情况）。
            string? pathVar = Environment.GetEnvironmentVariable("PATH");
            if (!string.IsNullOrEmpty(pathVar))
            {
                // PATH 以分号分隔（Windows）。
                foreach (string d in pathVar.Split(';'))
                {
                    // 跳过空项。
                    if (string.IsNullOrWhiteSpace(d)) continue;
                    // 拼路径。
                    string p;
                    try
                    {
                        p = Path.Combine(d.Trim(), exe);               // 拼接
                    }
                    catch (ArgumentException)
                    {
                        continue;                                     // PATH 里有非法字符时跳过
                    }
                    // 命中返回。
                    if (File.Exists(p)) return Path.GetFullPath(p);
                }
            }
            return string.Empty;                                       // 都没找到
        }

        /// <summary>定位 ffmpeg（空串表示没找到，界面会引导手动指定）。</summary>
        public static string FindFfmpeg() => FindTool("ffmpeg");

        /// <summary>定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。</summary>
        public static string FindFfprobe(string ffmpegPath)
        {
            // ffmpeg 已定位到，就先看它旁边的 ffprobe。
            if (!string.IsNullOrEmpty(ffmpegPath))
            {
                string p = Path.Combine(Path.GetDirectoryName(ffmpegPath)!, "ffprobe.exe");
                if (File.Exists(p)) return Path.GetFullPath(p);
            }
            return FindTool("ffprobe");                                // 再走通用查找
        }

        /// <summary>定位 ffplay（只用来播放原视频声音）。</summary>
        public static string FindFfplay(string ffmpegPath)
        {
            // 同上：优先同目录，保证与 ffmpeg 版本一致。
            if (!string.IsNullOrEmpty(ffmpegPath))
            {
                string p = Path.Combine(Path.GetDirectoryName(ffmpegPath)!, "ffplay.exe");
                if (File.Exists(p)) return Path.GetFullPath(p);
            }
            return FindTool("ffplay");                                 // 再走通用查找
        }

        /// <summary>构造统一的子进程启动参数：重定向输入输出、隐藏窗口、不弹黑框。</summary>
        public static ProcessStartInfo CreateStartInfo(string exe, IEnumerable<string> args)
        {
            // FileName 用绝对路径，避免 PATH 里同名程序抢占。
            var psi = new ProcessStartInfo(exe)
            {
                UseShellExecute = false,        // 必须 false 才能重定向标准流
                CreateNoWindow = true,          // 不创建控制台窗口
                RedirectStandardInput = true,   // 编码器要从 stdin 收原始帧
                RedirectStandardOutput = true,  // 解码器要把原始帧写 stdout
                RedirectStandardError = true,   // ffmpeg 日志走 stderr
                StandardOutputEncoding = Encoding.UTF8, // 输出按 UTF-8 解析（文本模式用）
                StandardErrorEncoding = Encoding.UTF8,  // 错误按 UTF-8 解析
            };
            // 逐个追加参数：ProcessStartInfo.ArgumentList 会自动处理引号与空格。
            foreach (string a in args) psi.ArgumentList.Add(a);
            return psi;                                            // 返回启动参数
        }

        /// <summary>同步执行一个命令，返回 (退出码, stdout, stderr)；超时返回 -1。</summary>
        public static (int Code, string StdOut, string StdErr) Run(string exe, IEnumerable<string> args,
                                                                 int timeoutMs = 30000)
        {
            // 工具不存在时立刻返回 -1，避免抛 Win32 异常打断流程。
            if (string.IsNullOrEmpty(exe) || !File.Exists(exe)) return (-1, string.Empty, "找不到可执行文件：" + exe);
            try
            {
                // 组装启动参数。
                ProcessStartInfo psi = CreateStartInfo(exe, args);
                psi.RedirectStandardInput = false;                     // 同步执行不需要 stdin
                using var p = Process.Start(psi);                      // 启动进程
                if (p == null) return (-1, string.Empty, "进程启动失败");
                // 异步读两个管道，防止 stderr 塞满导致死锁（经典管道坑）。
                var errTask = p.StandardError.ReadToEndAsync();
                string stdout = p.StandardOutput.ReadToEnd();
                // 等待退出，超时就杀进程。
                if (!p.WaitForExit(timeoutMs))
                {
                    try { p.Kill(true); } catch (Exception) { }        // 杀整个进程树
                    return (-1, stdout, "执行超时");
                }
                // 取 stderr（可能很长，但都是文本，内存可接受）。
                string stderr = errTask.GetAwaiter().GetResult();
                return (p.ExitCode, stdout, stderr);                   // 返回三元组
            }
            catch (Exception e)
            {
                // 可执行文件损坏、权限不足等异常。
                return (-1, string.Empty, e.Message);
            }
        }

        /// <summary>安全终止子进程：先 Kill(整树)，再等 2 秒，任何异常都吞掉。</summary>
        public static void Kill(Process? p)
        {
            // 空引用直接返回（很多调用点允许进程不存在）。
            if (p == null) return;
            try
            {
                // 已经退出就不用管了。
                if (p.HasExited) return;
                // Kill(true)：连同子进程一起杀，避免 ffmpeg 残留。
                p.Kill(true);
                // 最多等 2 秒回收，超时也只是记录，不阻塞界面。
                p.WaitForExit(2000);
            }
            catch (Exception)
            {
                // 进程刚好自行退出或已释放，忽略即可。
            }
        }

        /// <summary>读取日志文件末尾若干字符，作为错误详情显示给用户。</summary>
        public static string TailOfFile(string path, int limit = 600)
        {
            try
            {
                // 文件不存在说明还没写日志。
                if (!File.Exists(path)) return "无详细信息";
                // 一次性读完（ffmpeg 的 error 级日志通常很短）。
                string text = File.ReadAllText(path, Encoding.UTF8).Trim();
                // 为空也当成无信息。
                if (text.Length == 0) return "无详细信息";
                // 只取末尾 limit 个字符，避免把整段日志塞进消息框。
                return text.Length <= limit ? text : text.Substring(text.Length - limit);
            }
            catch (Exception)
            {
                // 读取失败不影响主错误信息。
                return "无详细信息";
            }
        }
    }
}
