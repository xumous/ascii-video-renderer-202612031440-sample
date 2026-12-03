// 徐某 ASCII 字符画渲染引擎（C# .NET 版）。
// 职责：解码图集、把任意尺寸的 RGB 帧渲染成彩色字符画位图、生成纯文本字符画。
// 为什么单独一个文件：预览、保存 PNG、导出 TXT、导出视频四条路径必须共用同一套算法，
// 才能保证“屏幕上看到的”和“导出文件里的”逐像素一致（SPEC 第 2 节）。
// 用到的知识：
//   * Rec.709 亮度公式 Y = 0.2126R + 0.7152G + 0.0722B；
//   * 字符墨量 coverage = 4×8 alpha 蒙版的均值，用来在“淡→浓”之间选字符；
//   * 查找表：把 0~255 亮度直接映射成字符序号，省去每帧比较 95 次；
//   * BGRA32 位图 + LockBits 直写像素，避开 SetPixel 的逐个封送开销（快 100 倍以上）。

using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

namespace XuMouAscii.Engine
{
    /// <summary>
    /// 徐某 ASCII 渲染引擎（单例）：图集只解码一次，全进程共用。
    /// 所有方法都是线程安全的只读操作（内部只有局部变量），可以在解码线程里直接调用。
    /// </summary>
    public sealed class XuMouAsciiEngine
    {
        // 字符格宽：4 像素，与原版 task6_3 固定一致（SPEC 第 2 节）。
        public const int CellW = 4;
        // 字符格高：8 像素，所以一个字符占 4×8 的像素块。
        public const int CellH = 8;
        // 列数下限：10，和原版滑块一致，太小会看不出内容。
        public const int MinColumns = 10;
        // 列数上限：800，和原版滑块一致，再大输出位图会吃掉大量内存。
        public const int MaxColumns = 800;
        // 可打印 ASCII 个数：32(空格)~126(~)，共 95 个。
        public const int GlyphCount = 95;
        // 图集总字节数 = 95×32 蒙版 + 95 字符顺序 + 256 查找表 = 3391。
        private const int AtlasBytes = GlyphCount * CellW * CellH + GlyphCount + 256;

        // 进程级单例：图集解码是有成本的，绝不能在每帧渲染时重复做。
        public static XuMouAsciiEngine Shared { get; } = new XuMouAsciiEngine();

        // 每个字符 4×8 的 alpha 蒙版，紧密排布：glyph*32 + y*4 + x。
        private readonly byte[] _masks;
        // 图集里字符的排序字符串（按墨量从淡到浓），长度 95。
        private readonly string _order;
        // 亮度查找表：下标 0~255，值 = 字符序号。
        private readonly byte[] _lookup;
        // 每个字符的墨量（0~1），用于反解背景亮度。
        private readonly float[] _coverage;
        // 缩放器实例：缓存权重，播放/导出连续同尺寸调用时不产生额外开销。
        private readonly BilinearResampler _resampler = new BilinearResampler();

        /// <summary>构造函数：解码内嵌图集并做完整性校验，任何不一致立刻抛异常（宁可启动失败也不能渲染错）。</summary>
        private XuMouAsciiEngine()
        {
            // base64 → 原始字节；AtlasData 里的字符串与 shared/atlas_base64.txt 完全一致。
            byte[] raw = Convert.FromBase64String(AtlasData.Base64);
            // 长度必须是 3391，否则说明图集被改坏，直接抛异常提示。
            if (raw.Length != AtlasBytes)
            {
                throw new InvalidOperationException($"图集长度异常：{raw.Length}，应为 {AtlasBytes}");
            }
            // 前 3040 字节是 95 个 4×8 蒙版，直接切片保存。
            _masks = new byte[GlyphCount * CellW * CellH];
            Buffer.BlockCopy(raw, 0, _masks, 0, _masks.Length);
            // 中间 95 字节是排序后的字符（ASCII 顺序被重排过），按 Latin1 逐字节转成字符串。
            _order = System.Text.Encoding.Latin1.GetString(raw, _masks.Length, GlyphCount);
            // 最后 256 字节是亮度查找表。
            _lookup = new byte[256];
            Buffer.BlockCopy(raw, _masks.Length + GlyphCount, _lookup, 0, 256);
            // 逐字符计算墨量：32 个像素的 alpha 平均值 ÷ 255。
            _coverage = new float[GlyphCount];
            for (int i = 0; i < GlyphCount; i++)                       // 遍历 95 个字符
            {
                int sum = 0;                                           // 蒙版 alpha 累加器
                for (int j = 0; j < CellW * CellH; j++)                // 遍历 32 个像素
                {
                    sum += _masks[i * CellW * CellH + j];              // 累加 alpha
                }
                _coverage[i] = sum / (float)(CellW * CellH * 255);     // 归一化到 0~1
            }
        }

        /// <summary>把外部传入的列数钳制到 10~800，所有入口都必须先过这一关。</summary>
        public static int ClampColumns(int columns)
        {
            if (columns < MinColumns) return MinColumns;               // 下限保护
            if (columns > MaxColumns) return MaxColumns;               // 上限保护
            return columns;                                            // 合法值原样返回
        }

        /// <summary>
        /// 按原视频宽高比换算字符行数：rows = round(cols * srcH * CellW / (srcW * CellH))，至少 1 行。
        /// 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行。
        /// </summary>
        public int RowCount(int srcW, int srcH, int columns)
        {
            // 任一参数非法就返回 0，调用方显示“无图像”，避免除零崩溃。
            if (srcW <= 0 || srcH <= 0 || columns <= 0) return 0;
            // 用 double 计算再四舍五入，和原版 Python/Qt 的 round 结果一致。
            double rows = columns * (double)srcH * CellW / ((double)srcW * CellH);
            int r = (int)Math.Round(rows, MidpointRounding.AwayFromZero); // 四舍五入
            return r < 1 ? 1 : r;                                      // 至少 1 行
        }

        /// <summary>把一帧完整图像（任意尺寸）渲染成字符画位图，调用方负责 Dispose。</summary>
        public Bitmap RenderFrame(byte[] rgb, int srcW, int srcH, int columns, bool fillBackground, out int rows)
        {
            // 先钳制列数，保证任何入口传入 0 或 5000 都不会拖垮内存。
            columns = ClampColumns(columns);
            // 计算行数；为 0 说明源帧非法。
            rows = RowCount(srcW, srcH, columns);
            // 源帧为空或行数非法时返回 null，界面据此保持空状态。
            if (rgb == null || rgb.Length < (long)srcW * srcH * 3 || rows <= 0)
            {
                rows = 0;                                              // 明确置 0，避免调用方误用
                return null!;                                          // 由调用方判空
            }
            // 先缩到“一格一像素”的小网格，再走统一的格子渲染，避免两套颜色逻辑不一致。
            byte[] grid = _resampler.Resize(rgb, srcW, srcH, columns, rows);
            // 网格渲染成位图。
            return RenderGrid(grid, columns, rows, fillBackground);
        }

        /// <summary>把已经是“列×行”的 RGB 网格渲染成位图（导出视频时 ffmpeg 已缩好，省一次缩放）。</summary>
        public Bitmap RenderGrid(byte[] gridRgb, int columns, int rows, bool fillBackground)
        {
            // 先得到 RGB24 渲染结果。
            byte[]? rgb = RenderGridRgb(gridRgb, columns, rows, fillBackground);
            // 参数非法时返回 null，由调用方判空。
            if (rgb == null) return null!;
            // 转成 BGRA32 后封装成位图。
            return CreateBitmap(RgbToBgra(rgb, columns * CellW * rows * CellH), columns * CellW, rows * CellH);
        }

        /// <summary>
        /// 把“列×行”网格渲染成 RGB24 紧密字节流；导出视频时直接喂给编码器，省掉一次位图往返。
        /// 内部只有局部变量，可在工作线程安全调用。
        /// </summary>
        public byte[]? RenderGridRgb(byte[] gridRgb, int columns, int rows, bool fillBackground)
        {
            // 参数校验：行列必须为正，网格字节数必须够，否则返回 null。
            if (gridRgb == null || columns <= 0 || rows <= 0 ||
                gridRgb.Length < (long)columns * rows * 3)
            {
                return null;                                           // 由调用方判空
            }
            // 输出位图尺寸：列数×4 宽、行数×8 高。
            int width = columns * CellW;
            int height = rows * CellH;
            // RGB24 输出缓冲：每像素 3 字节。
            var rgbOut = new byte[width * height * 3];
            // 逐字符格渲染。
            for (int ry = 0; ry < rows; ry++)                          // 逐行
            {
                // 该行在网格里的起始像素偏移（每格 3 字节）。
                int gridRow = ry * columns * 3;
                // 该行在输出位图里的起始字节偏移（每格宽 4 像素 × 3 字节/像素）。
                int outRow = ry * CellH * width * 3;
                for (int cx = 0; cx < columns; cx++)                   // 逐列
                {
                    // 网格像素字节偏移。
                    int p = gridRow + cx * 3;
                    // 取出源色三个通道（0~255）。
                    double r = gridRgb[p];
                    double g = gridRgb[p + 1];
                    double b = gridRgb[p + 2];
                    // Rec.709 亮度，归一化到 0~1。
                    double luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
                    // 0~255 整数亮度，作为查找表下标（先算再钳制，防浮点误差越界）。
                    int l255 = (int)Math.Round(0.2126 * r + 0.7152 * g + 0.0722 * b,
                                               MidpointRounding.ToEven);
                    if (l255 < 0) l255 = 0;                            // 下限钳制
                    if (l255 > 255) l255 = 255;                        // 上限钳制
                    // 查表拿到该亮度应该用的字符序号。
                    int gi = _lookup[l255];
                    // 该字符的墨量，用于反解背景亮度。
                    double cov = _coverage[gi];
                    // 前景目标亮度：比原色亮 0.26，笔画才看得清（与原版 wantFg 一致）。
                    double wantFg = Math.Min(1.0, luma + 0.26);
                    // 前景色：保持色相，把亮度缩放到 wantFg。
                    ScaleColor(r, g, b, luma, wantFg, out double fgR, out double fgG, out double fgB);
                    // 背景色初值（纯黑）。
                    double bgR = 0, bgG = 0, bgB = 0;
                    if (fillBackground)                                // 勾选了“背景颜色填充”
                    {
                        // 由 “平均亮度 = 墨量×前景亮度 + (1-墨量)×背景亮度” 反解背景亮度。
                        double denom = Math.Max(1e-6, 1.0 - cov);      // 分母保护
                        double bgY = (luma - cov * wantFg) / denom;     // 反解
                        if (bgY < 0) bgY = 0;                          // 下限钳制
                        if (bgY > 1) bgY = 1;                          // 上限钳制
                        // 背景色同样保持色相缩放。
                        ScaleColor(r, g, b, luma, bgY, out bgR, out bgG, out bgB);
                    }
                    // 该字符蒙版在 _masks 里的起始下标。
                    int maskBase = gi * CellW * CellH;
                    // 该字符格左上角在输出缓冲里的字节偏移。
                    int cellBase = outRow + cx * CellW * 3;
                    for (int py = 0; py < CellH; py++)                 // 逐蒙版行（8 行）
                    {
                        // 该蒙版行在输出缓冲里的字节偏移。
                        int rowBase = cellBase + py * width * 3;
                        for (int px = 0; px < CellW; px++)             // 逐蒙版列（4 列）
                        {
                            // alpha：0=背景、255=前景。
                            int a = _masks[maskBase + py * CellW + px];
                            // 归一化 alpha。
                            double af = a / 255.0;
                            // 在该像素位置对背景色与前景色做线性插值。
                            double or = bgR + (fgR - bgR) * af;
                            double og = bgG + (fgG - bgG) * af;
                            double ob = bgB + (fgB - bgB) * af;
                            // 输出像素偏移。
                            int q = rowBase + px * 3;
                            rgbOut[q] = ToByte(or);                    // R
                            rgbOut[q + 1] = ToByte(og);                // G
                            rgbOut[q + 2] = ToByte(ob);                // B
                        }
                    }
                }
            }
            return rgbOut;                                             // 返回 RGB24 结果
        }

        /// <summary>RGB24 → BGRA32（GDI+ 用的通道顺序），顺便把 alpha 填满 255。</summary>
        public static byte[] RgbToBgra(byte[] rgb, int pixels)
        {
            var bgra = new byte[pixels * 4];                            // 输出缓冲
            for (int i = 0, s = 0, d = 0; i < pixels; i++, s += 3, d += 4)
            {
                bgra[d] = rgb[s + 2];                                   // B
                bgra[d + 1] = rgb[s + 1];                               // G
                bgra[d + 2] = rgb[s];                                   // R
                bgra[d + 3] = 255;                                      // A 固定不透明
            }
            return bgra;                                                // 返回 BGRA
        }

        /// <summary>把 BGRA32 字节缓冲封装成 32 位位图；处理行对齐（stride）差异。</summary>
        public static Bitmap CreateBitmap(byte[] bgra, int width, int height)
        {
            // 32bppRgb：不带 alpha 通道语义，绘制更快，也不会被某些显卡当半透明处理。
            var bmp = new Bitmap(width, height, PixelFormat.Format32bppRgb);
            // 锁定整幅位图，拿到首地址直接写内存（比 SetPixel 快两个数量级）。
            BitmapData data = bmp.LockBits(new Rectangle(0, 0, width, height),
                                           ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            try
            {
                // 32bpp 的行字节数一般是 width*4，但 GDI+ 可能补齐，所以按实际 stride 逐行拷。
                for (int y = 0; y < height; y++)
                {
                    // 目标行首地址按 stride 前进。
                    IntPtr dst = IntPtr.Add(data.Scan0, y * data.Stride);
                    // 源行首（源数据本身就是紧密的 width*4）。
                    int srcOff = y * width * 4;
                    // 拷一行。
                    Marshal.Copy(bgra, srcOff, dst, width * 4);
                }
            }
            finally
            {
                bmp.UnlockBits(data);                                  // 必须解锁，否则位图不可用
            }
            return bmp;                                                // 返回位图
        }

        /// <summary>把一帧任意尺寸图像转成纯文本字符画（每格一个字符，行尾换行）。</summary>
        public string TextArt(byte[] rgb, int srcW, int srcH, int columns)
        {
            // 列数钳制，保证 TXT 与 PNG 构图一致。
            columns = ClampColumns(columns);
            // 计算行数。
            int rows = RowCount(srcW, srcH, columns);
            // 非法输入返回空串，调用方提示失败。
            if (rgb == null || rows <= 0 || rgb.Length < (long)srcW * srcH * 3) return string.Empty;
            // 缩到网格尺寸。
            byte[] grid = _resampler.Resize(rgb, srcW, srcH, columns, rows);
            // 复用网格版文本渲染。
            return TextArtGrid(grid, columns, rows);
        }

        /// <summary>把已经是“列×行”的网格直接转成文本字符画，播放/导出时避免二次缩放。</summary>
        public string TextArtGrid(byte[] gridRgb, int columns, int rows)
        {
            // 参数校验。
            if (gridRgb == null || columns <= 0 || rows <= 0 ||
                gridRgb.Length < (long)columns * rows * 3)
            {
                return string.Empty;                                    // 无效网格 → 空串
            }
            // 预分配字符串构造器：列数×行数 + 换行，避免反复扩容。
            var sb = new System.Text.StringBuilder(columns * rows + rows + 8);
            // 逐行拼接。
            for (int y = 0; y < rows; y++)
            {
                // 该行在网格里的字节偏移。
                int rowBase = y * columns * 3;
                for (int x = 0; x < columns; x++)
                {
                    // 像素偏移。
                    int p = rowBase + x * 3;
                    // 整数亮度 → 查找表 → 字符序号 → 字符。
                    double lum = 0.2126 * gridRgb[p] + 0.7152 * gridRgb[p + 1] + 0.0722 * gridRgb[p + 2];
                    // 四舍五入成查找表下标。
                    int l255 = (int)Math.Round(lum, MidpointRounding.ToEven);
                    if (l255 < 0) l255 = 0;                            // 下限钳制
                    if (l255 > 255) l255 = 255;                        // 上限钳制
                    // 追加字符。
                    sb.Append(_order[_lookup[l255]]);
                }
                // 行尾换行，末尾也保留一个换行（与原版 Python 输出一致）。
                sb.Append('\n');
            }
            return sb.ToString();                                       // 返回完整文本
        }

        /// <summary>
        /// 保持色相把颜色缩放到目标亮度（0~1）。峰值超过 255 时整体等比压回，避免单通道先溢出导致偏色。
        /// 对应原版 Xyx::scaledColor 与 Python 版 _scale_color。
        /// </summary>
        private static void ScaleColor(double r, double g, double b, double luma, double target,
                                       out double outR, out double outG, out double outB)
        {
            // 原色全黑或目标亮度为 0：统一输出黑色，避免 0*inf 的数值噪声。
            if (luma < 1e-6 || target < 1e-6)
            {
                outR = 0; outG = 0; outB = 0;                            // 直接黑
                return;                                                 // 提前返回
            }
            // 缩放系数：目标亮度 / 当前亮度。
            double scale = target / luma;
            // 三通道同乘，色相不变。
            double nr = r * scale;
            double ng = g * scale;
            double nb = b * scale;
            // 取最大通道，超过 255 就整体压回（保证不发生单通道裁剪造成的偏色）。
            double peak = nr;
            if (ng > peak) peak = ng;
            if (nb > peak) peak = nb;
            if (peak > 255.0)
            {
                double k = 255.0 / peak;                                // 压缩系数
                nr *= k; ng *= k; nb *= k;                              // 等比压回
            }
            outR = nr; outG = ng; outB = nb;                             // 输出
        }

        /// <summary>0~255 浮点值转 byte：四舍五入 + 钳制。</summary>
        private static byte ToByte(double v)
        {
            if (v <= 0) return 0;                                       // 负数取 0
            if (v >= 255) return 255;                                    // 超上限取 255
            return (byte)(v + 0.5);                                      // 加 0.5 截断 = 四舍五入
        }

        /// <summary>把渲染结果存成 PNG 或 JPEG（按扩展名决定格式），成功返回 true。</summary>
        public static bool SaveBitmap(Bitmap bmp, string path)
        {
            // 空位图不保存，避免生成 0 字节文件。
            if (bmp == null || string.IsNullOrWhiteSpace(path)) return false;
            try
            {
                // 取扩展名判断格式（.jpg/.jpeg → JPEG，其它一律 PNG）。
                string ext = Path.GetExtension(path).ToLowerInvariant();
                if (ext == ".jpg" || ext == ".jpeg")
                {
                    // JPEG 需要编码参数指定质量：90 兼顾体积与清晰度。
                    var enc = GetEncoder(ImageFormat.Jpeg);               // 找 JPEG 编码器
                    if (enc == null)
                    {
                        bmp.Save(path, ImageFormat.Jpeg);                 // 兜底：用默认质量保存
                        return true;                                      // 成功
                    }
                    using (var ps = new EncoderParameters(1))             // 编码参数集合
                    {
                        ps.Param[0] = new EncoderParameter(Encoder.Quality, 90L); // 质量 90
                        bmp.Save(path, enc, ps);                          // 保存 JPEG
                    }
                }
                else
                {
                    bmp.Save(path, ImageFormat.Png);                      // 保存 PNG（无损）
                }
                return true;                                             // 保存成功
            }
            catch (Exception)
            {
                // 磁盘满、无权限、路径非法等一律返回 false，由界面弹提示。
                return false;
            }
        }

        /// <summary>按格式查 GDI+ 编码器，找不到返回 null。</summary>
        private static ImageCodecInfo? GetEncoder(ImageFormat format)
        {
            // 遍历系统已注册的编码器。
            foreach (ImageCodecInfo codec in ImageCodecInfo.GetImageEncoders())
            {
                if (codec.FormatID == format.Guid) return codec;          // 命中
            }
            return null;                                                  // 未找到
        }
    }
}
