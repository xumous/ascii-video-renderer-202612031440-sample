// 徐某图片读取/文本落盘（C# 版）。
// 职责：把任意图片文件读成 RGB24 字节流，供字符画渲染；把 TXT 字符画写到磁盘。
// 为什么需要两种解码方式：GDI+ 覆盖 bmp/png/jpg/gif/tiff，但不支持 webp；
// 遇到 GDI+ 打不开的格式就回退到随包 ffmpeg 解一帧，保证“什么图都能打开”。
// 用到的知识：Bitmap.LockBits + 行 stride（GDI+ 每行可能补齐字节）、
// Graphics.DrawImage 统一转 24bpp 去掉 alpha 与调色板、ffmpeg rawvideo 管道。

using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace XuMouAscii.Media
{
    /// <summary>图片与文本的读写工具（静态方法）。</summary>
    public static class ImageLoader
    {
        /// <summary>
        /// 读取图片为 RGB24 字节流。成功返回 true；失败时 error 里带原因。
        /// 优先 GDI+（快），失败回退 ffmpeg（支持 webp 等冷门格式）。
        /// </summary>
        public static bool LoadRgb(string path, out byte[] rgb, out int width, out int height, out string error)
        {
            rgb = Array.Empty<byte>();                                 // 默认空结果
            width = 0;                                                 // 默认宽
            height = 0;                                                // 默认高
            error = string.Empty;                                      // 默认无错误
            // 文件不存在直接失败，避免后面抛异常。
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
            {
                error = "文件不存在：" + path;                          // 错误描述
                return false;                                          // 失败
            }
            try
            {
                // GDI+ 读图（会在文件上持有句柄，直到 Bitmap 释放，所以用 using）。
                using var src = new Bitmap(path);
                // 统一转成 24bpp：去掉 alpha（透明部分补黑，符合黑底渲染）、去掉调色板。
                using var converted = new Bitmap(src.Width, src.Height, PixelFormat.Format24bppRgb);
                using (Graphics g = Graphics.FromImage(converted))
                {
                    g.Clear(Color.Black);                              // 透明区域用黑色填充
                    g.DrawImage(src, new Rectangle(0, 0, src.Width, src.Height)); // 整幅绘制
                }
                // 锁定像素数据只读访问。
                BitmapData data = converted.LockBits(new Rectangle(0, 0, converted.Width, converted.Height),
                                                     ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                try
                {
                    // GDI+ 的 24bpp 是 BGR 顺序，且每行按 4 字节对齐。
                    int stride = data.Stride;
                    var row = new byte[Math.Abs(stride)];               // 单行缓冲
                    width = converted.Width;                            // 输出宽
                    height = converted.Height;                          // 输出高
                    rgb = new byte[width * height * 3];                 // 输出 RGB24
                    for (int y = 0; y < height; y++)
                    {
                        // 该行首地址。
                        IntPtr p = IntPtr.Add(data.Scan0, y * stride);
                        Marshal.Copy(p, row, 0, row.Length);            // 拷一行到托管数组
                        int dst = y * width * 3;                        // 输出行偏移
                        for (int x = 0; x < width; x++)
                        {
                            // BGR → RGB 交换。
                            rgb[dst + x * 3] = row[x * 3 + 2];          // R
                            rgb[dst + x * 3 + 1] = row[x * 3 + 1];      // G
                            rgb[dst + x * 3 + 2] = row[x * 3];          // B
                        }
                    }
                }
                finally
                {
                    converted.UnlockBits(data);                         // 必须解锁
                }
                return true;                                            // GDI+ 读取成功
            }
            catch (Exception gdiError)
            {
                // GDI+ 不支持该格式（典型是 webp）：回退 ffmpeg 解一帧。
                if (LoadRgbByFfmpeg(path, out rgb, out width, out height, out error)) return true;
                // 两条路都失败：把 GDI+ 的原因带上，便于用户判断。
                error = "无法读取图片：" + gdiError.Message + (error.Length > 0 ? " / " + error : string.Empty);
                return false;                                            // 失败
            }
        }

        /// <summary>用随包 ffmpeg 把图片解成 RGB24（webp/tiff 等 GDI+ 不支持的格式兜底）。</summary>
        private static bool LoadRgbByFfmpeg(string path, out byte[] rgb, out int width, out int height, out string error)
        {
            rgb = Array.Empty<byte>();                                  // 默认空
            width = 0;                                                  // 默认宽
            height = 0;                                                 // 默认高
            error = string.Empty;                                       // 默认无错误
            // 没有 ffmpeg 就没法兜底。
            string ffmpeg = FfmpegTools.FindFfmpeg();
            if (ffmpeg.Length == 0)
            {
                error = "未找到 ffmpeg，无法解码该图片格式";            // 提示
                return false;                                           // 失败
            }
            // 先用 ffprobe 拿宽高（图片的 duration 可能为 0，但宽高一定在）。
            MediaInfo info = MediaProbe.Probe(path);
            if (!info.Ok)
            {
                error = info.Error.Length > 0 ? info.Error : "无法读取图片尺寸"; // 提示
                return false;                                          // 失败
            }
            width = info.Width;                                        // 宽
            height = info.Height;                                      // 高
            try
            {
                // 解码参数：只输出一帧原始 RGB，stdio 管道直接读走。
                var args = new[]
                {
                    "-v", "error",                                     // 只报错
                    "-i", Path.GetFullPath(path),                       // 输入图片
                    "-frames:v", "1",                                  // 只要第一帧（GIF/多帧图）
                    "-f", "rawvideo",                                  // 原始帧
                    "-pix_fmt", "rgb24",                               // 三通道
                    "pipe:1",                                          // 写 stdout
                };
                using Process p = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, args))!;
                var stream = p.StandardOutput.BaseStream;              // 原始字节流
                var buf = new byte[width * height * 3];                // 目标缓冲
                int off = 0;                                          // 已读字节
                while (off < buf.Length)
                {
                    int n = stream.Read(buf, off, buf.Length - off);   // 读一段
                    if (n <= 0) break;                                // EOF
                    off += n;                                         // 累加
                }
                p.WaitForExit(15000);                                  // 最多等 15 秒
                if (off < buf.Length)
                {
                    error = "ffmpeg 解码图片失败（只得到 " + off + " 字节）"; // 提示
                    return false;                                     // 失败
                }
                rgb = buf;                                            // 交给调用方
                return true;                                          // 成功
            }
            catch (Exception e)
            {
                error = "ffmpeg 解码图片异常：" + e.Message;           // 异常描述
                return false;                                         // 失败
            }
        }

        /// <summary>把文本写盘（UTF-8 无 BOM），成功返回 true。</summary>
        public static bool SaveText(string path, string text)
        {
            try
            {
                // 目录不存在时创建，方便用户直接写“新目录\a.txt”。
                string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                // UTF-8 无 BOM：Windows 记事本、Linux 编辑器都能正确识别。
                File.WriteAllText(path, text, new UTF8Encoding(false));
                return true;                                           // 成功
            }
            catch (Exception)
            {
                return false;                                          // 磁盘满/无权限等
            }
        }
    }
}
