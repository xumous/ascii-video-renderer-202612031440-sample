/* ============================================================================
 * XuAsciiEngine.cpp —— 徐某 ASCII 字符画渲染引擎实现（C++17，纯计算，无窗口依赖）
 *
 * 逐行照抄 SPEC 第 2 节 / python-tk 参考实现 xu_ascii.py 的算法：
 *   1) 图集（95 个可打印 ASCII 的 4×8 蒙版）直接来自内嵌字节数组 atlas_blob.h，
 *      运行时零文件依赖，保证跨语言逐像素一致；
 *   2) 亮度用 Rec.709：(0.2126R + 0.7152G + 0.0722B)/255；
 *   3) 查表：target = min(luma, 0.82)，取 coverage ≤ target 的最后一个字符；
 *   4) 前景色 = 保持色相把原色缩放到 min(1, luma+0.26)；
 *   5) 背景色（可关）由“平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度”反解；
 *   6) 每个像素在 bg→fg 之间按蒙版 alpha 线性插值，输出不透明 RGB。
 * ==========================================================================*/
#include "XuAsciiEngine.h"

#include "../atlas_blob.h"   // 内嵌图集：3391 字节，由 shared/atlas_blob.h 原样复制而来

#include <algorithm>         // std::clamp / std::min / std::max
#include <cmath>             // std::lround / std::round
#include <cstring>           // memset / memcpy

namespace xu
{
    namespace
    {
        /* 把 0~255 的浮点通道值四舍五入并裁到 [0,255]。
 * 为什么不用 std::clamp<int>：浮点先 round 再转整数，才不会因为截断导致整体偏暗。 */
        inline unsigned char clampRound(double v)
        {
            // 先四舍五入，避免 254.7 被截成 254 造成整体偏暗。
            long r = std::lround(v);
            // 下越界（负数）直接取 0，防止转 unsigned char 时回绕成 255。
            if (r < 0) return 0;
            // 上越界取 255，防止过曝后回绕成 0 出现黑点。
            if (r > 255) return 255;
            // 落在合法范围内，直接转成字节。
            return static_cast<unsigned char>(r);
        }

        /* Rec.709 亮度，返回 0~1 的浮点。和原版 QColor::luminance 的权重完全一致。 */
        inline double lumaOf(unsigned char r, unsigned char g, unsigned char b)
        {
            // 三个通道按 0.2126 / 0.7152 / 0.0722 加权后除以 255，得到归一化亮度。
            return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
        }

        /* 0~255 的整数亮度，作为 256 项查找表的下标。
 * 四舍五入后裁剪，与 python 版 np.rint + clip 的行为一致（最多差 1 级，肉眼不可见）。 */
        inline int luma255Of(unsigned char r, unsigned char g, unsigned char b)
        {
            // 先加权求和再四舍五入成整数。
            long v = std::lround(0.2126 * r + 0.7152 * g + 0.0722 * b);
            // 下越界保护。
            if (v < 0) return 0;
            // 上越界保护。
            if (v > 255) return 255;
            // 正常情况直接返回。
            return static_cast<int>(v);
        }

        /* 保持色相，把 rgb 整体缩放到目标亮度 yTarget（0~1）。
 * 峰值超过 255 时三个通道同乘系数压回，避免“只有红通道溢出”造成的偏色。
 * 对应原版 Xyx::scaledColor / python 的 _scale_color。 */
        inline void scaleColor(unsigned char r, unsigned char g, unsigned char b, double yTarget,
                               unsigned char out[3])
        {
            // 先求当前亮度，作为缩放分母。
            double y = lumaOf(r, g, b);
            // 原色本身接近全黑时无法缩放（除以 0），统一输出黑色。
            if (y < 1e-6)
            {
                // 全黑三通道。
                out[0] = out[1] = out[2] = 0;
                // 提前返回，省掉后续运算。
                return;
            }
            // 目标亮度 / 当前亮度 = 统一缩放系数，三个通道同乘才能保住色相。
            double scale = yTarget / y;
            // 分别缩放三个通道。
            double rr = r * scale, gg = g * scale, bb = b * scale;
            // 求最大通道值，判断是否溢出。
            double peak = std::max(rr, std::max(gg, bb));
            // 溢出时按比例压回 255，否则保持原样。
            if (peak > 255.0)
            {
                // 压回系数。
                double k = 255.0 / peak;
                // 三个通道同乘，色相依旧不变。
                rr *= k;
                gg *= k;
                bb *= k;
            }
            // 统一四舍五入并裁到合法范围后写出。
            out[0] = clampRound(rr);
            out[1] = clampRound(gg);
            out[2] = clampRound(bb);
        }

        /* 取某个字符在 (x,y) 处的蒙版值（0~1）。
 * 字符格是 4×8 时直接查表（热路径，播放/导出都走这里）；
 * 其它尺寸（命令行 --render 允许自定义）用双线性从 4×8 蒙版插值，保证算法仍是同一套。 */
        inline double maskAt(const XuAtlas& a, int glyph, int x, int y, int cellW, int cellH)
        {
            // 标准 4×8：一次数组访问，最快。
            if (cellW == kCellW && cellH == kCellH) return a.mask[glyph][y][x];
            // 非标准尺寸：先把目标像素中心映射回 4×8 的浮点坐标。
            double sx = (x + 0.5) * double(kCellW) / double(cellW) - 0.5;
            double sy = (y + 0.5) * double(kCellH) / double(cellH) - 0.5;
            // 左/上整数部分，负值裁到 0。
            int x0 = static_cast<int>(std::floor(sx));
            if (x0 < 0) x0 = 0;
            int y0 = static_cast<int>(std::floor(sy));
            if (y0 < 0) y0 = 0;
            // 右/下邻居，越界时贴边复制（clamp 边界），避免读到数组外。
            int x1 = std::min(x0 + 1, kCellW - 1);
            int y1 = std::min(y0 + 1, kCellH - 1);
            // 小数部分作为插值权重。
            double fx = sx - x0, fy = sy - y0;
            // 左上、右上、左下、右下四个邻点。
            double v00 = a.mask[glyph][y0][x0], v10 = a.mask[glyph][y0][x1];
            double v01 = a.mask[glyph][y1][x0], v11 = a.mask[glyph][y1][x1];
            // 先横向插值两行，再纵向合成，得到双线性结果。
            double top = v00 + (v10 - v00) * fx;
            double bot = v01 + (v11 - v01) * fx;
            // 返回最终蒙版值。
            return top + (bot - top) * fy;
        }

        /* 一次性把内嵌 blob 解码成 XuAtlas。
 * 放在函数内的 static 变量里，C++11 起保证“首次调用时初始化且只初始化一次”，
 * 因此渲染线程与导出线程同时首次调用也不会重复解码或数据竞争。 */
        const XuAtlas& buildAtlasOnce()
        {
            // 静态对象：线程安全的惰性初始化。
            static XuAtlas atlas;
            // 是否已经解码过（用局部静态初始化标记替代，靠 magic static 保证唯一）。
            static bool built = []
            {
                // blob 前 95*32 字节是蒙版，逐字节除以 255 归一化到 0~1 的浮点。
                for (int g = 0; g < kGlyphCount; ++g)
                {
                    // 单字符的蒙版均值，用于后面算墨量。
                    double sum = 0.0;
                    // 逐行逐列解码 4×8 = 32 个字节。
                    for (int y = 0; y < kCellH; ++y)
                    {
                        for (int x = 0; x < kCellW; ++x)
                        {
                            // 字节在 blob 里的线性下标：字符序号 * 32 + 行 * 4 + 列。
                            int idx = g * (kCellW * kCellH) + y * kCellW + x;
                            // 转成 0~1 的浮点覆盖度。
                            atlas.mask[g][y][x] = xu_atlas_blob[idx] / 255.0f;
                            // 累加用于计算墨量。
                            sum += atlas.mask[g][y][x];
                        }
                    }
                    // 墨量 = 32 个蒙版值的平均，和生成图集时的排序依据严格一致。
                    atlas.coverage[g] = static_cast<float>(sum / (kCellW * kCellH));
                }
                // 中间 95 字节是“按墨量升序排列的字符”，直接拷成字符串。
                const int orderOffset = kGlyphCount * kCellW * kCellH;
                for (int g = 0; g < kGlyphCount; ++g)
                {
                    // 逐字节复制 ASCII 字符。
                    atlas.order[g] = static_cast<char>(xu_atlas_blob[orderOffset + g]);
                }
                // 补一个 0，方便调试时当 C 字符串打印。
                atlas.order[kGlyphCount] = '\0';
                // 最后 256 字节是亮度查找表：下标 = 亮度，值 = 字符序号。
                const int lookupOffset = orderOffset + kGlyphCount;
                for (int v = 0; v < 256; ++v)
                {
                    // 直接拷贝，不在运行时重新推导，保证与其它语言版本完全一致。
                    atlas.lookup[v] = xu_atlas_blob[lookupOffset + v];
                }
                // 初始化完成，返回 true 让 built 有意义（值不重要，只为触发 lambda）。
                return true;
            }();
            // 消除“未使用变量”的编译告警。
            (void)built;
            // 返回全局唯一实例。
            return atlas;
        }
    } // namespace

    // 对外暴露图集：所有渲染函数都通过它取蒙版/查找表。
    const XuAtlas& xuAtlas()
    {
        // 直接转发到惰性构造的单例。
        return buildAtlasOnce();
    }

    // 版本名，与其它语言版本保持同样的措辞风格。
    const char* xuStyleName()
    {
        // 静态字符串常量，生命周期贯穿整个程序。
        return "V6 字符视频·Win32·视频/TXT 导出";
    }

    // 版本说明正文（关于对话框使用）。
    const char* xuStyleDetail()
    {
        // 用一段 UTF-8 多行文本说明所有能力，方便用户查看。
        return
            "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音用 ffplay 同步输出。\n"
            "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
            "显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），"
            "字符格固定 4×8 像素，画面比例不变。\n"
            "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，"
            "不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n"
            "导出文本：可把当前画面导出为 TXT 字符画。\n"
            "长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；"
            "帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。";
    }

    // 行数换算：保证输出画面与原视频等比。
    int xuRowCount(int srcW, int srcH, int columns, int cellW, int cellH)
    {
        // 源尺寸或列数非法时返回 0，调用方据此显示“无图像”，顺便避免除零。
        if (srcW <= 0 || srcH <= 0 || columns <= 0) return 0;
        // 字符格至少 1 像素，防止外部传入 0 导致除零。
        if (cellW < 1) cellW = 1;
        // 同上，高度方向也要保护。
        if (cellH < 1) cellH = 1;
        // 核心公式：cols * srcH * cellW / (srcW * cellH)，四舍五入。
        double rows = double(columns) * double(srcH) * double(cellW)
            / (double(srcW) * double(cellH));
        // 四舍五入成整数，最少 1 行（极扁的图也要能显示）。
        int r = static_cast<int>(std::lround(rows));
        // 保证至少一行。
        return r < 1 ? 1 : r;
    }

    // 双线性/三角滤波缩放实现：预览、TXT、导出静态图都依赖它，必须平滑不留锯齿。
    XuImage xuResizeBilinear(const XuImage& src, int dstW, int dstH)
    {
        // 输出图先建好，失败时返回空图由调用方提示。
        XuImage dst;
        // 源图为空或目标尺寸非法，直接返回空图。
        if (src.empty() || dstW <= 0 || dstH <= 0) return dst;
        // 记录目标尺寸。
        dst.width = dstW;
        dst.height = dstH;
        // 分配紧凑 RGB 缓冲（w*h*3 字节）。
        dst.rgb.resize(size_t(dstW) * size_t(dstH) * 3);

        /* 关键知识：从 1920 宽缩到 300 列是 6 倍下采样，如果只取 2×2 邻域做插值，
     * 会丢掉 96% 的像素，画面出现严重“摩尔纹/噪点”。正确做法是把滤波核的支撑
     * 按缩小倍数放大（三角形核 + 归一化），等价于 PIL 的 BILINEAR 与 Qt 的
     * SmoothTransformation 在做缩小变换时的行为，这样四种语言版本画面才一致。 */
        const double scaleX = double(dstW) / double(src.width);
        const double scaleY = double(dstH) / double(src.height);
        // 支撑半径（源像素数）：放大时退化成普通双线性（半径 1），缩小时按倍数放大。
        const double supX = scaleX < 1.0 ? 1.0 / scaleX : 1.0;
        const double supY = scaleY < 1.0 ? 1.0 / scaleY : 1.0;

        // 一个目标像素对应的“源像素下标 + 权重”列表。
        struct Contributions
        {
            std::vector<int> idx; // 源下标
            std::vector<double> wgt; // 归一化权重
        };
        // 预先算好每一列的贡献，避免在双重循环里重复计算。
        std::vector<Contributions> cols(static_cast<size_t>(dstW));
        // 逐列计算。
        for (int x = 0; x < dstW; ++x)
        {
            // 目标像素中心映射回源坐标。
            const double center = (x + 0.5) / scaleX;
            // 支撑范围（源坐标）。
            int lo = int(std::floor(center - supX));
            // 右边界。
            int hi = int(std::ceil(center + supX));
            // 左边贴边。
            if (lo < 0) lo = 0;
            // 右边贴边。
            if (hi > src.width) hi = src.width;
            // 权重和，用于归一化。
            double sum = 0.0;
            // 收集权重。
            for (int i = lo; i < hi; ++i)
            {
                // 三角核：距离（换算回目标尺度）越远权重越小。
                const double t = std::fabs((i + 0.5 - center) * scaleX);
                // 超出支撑半径为 0。
                const double w = t < 1.0 ? (1.0 - t) : 0.0;
                // 记录下标与权重。
                cols[size_t(x)].idx.push_back(i);
                // 记录权重。
                cols[size_t(x)].wgt.push_back(w);
                // 累加。
                sum += w;
            }
            // 全部权重为 0（理论上不会）时退化成最近邻，防止除 0。
            if (sum <= 0.0)
            {
                // 清空后放一个最近像素。
                cols[size_t(x)].idx.assign(1, std::min(src.width - 1, int(center)));
                // 权重为 1。
                cols[size_t(x)].wgt.assign(1, 1.0);
            }
            else
            {
                // 归一化，保证亮度不被改变。
                for (double& w : cols[size_t(x)].wgt) w /= sum;
            }
        }
        // 同理预计算每一行的贡献。
        std::vector<Contributions> rows(static_cast<size_t>(dstH));
        // 逐行计算。
        for (int y = 0; y < dstH; ++y)
        {
            // 目标像素中心映射回源坐标。
            const double center = (y + 0.5) / scaleY;
            // 支撑范围。
            int lo = int(std::floor(center - supY));
            // 右边界。
            int hi = int(std::ceil(center + supY));
            // 贴边。
            if (lo < 0) lo = 0;
            // 贴边。
            if (hi > src.height) hi = src.height;
            // 权重和。
            double sum = 0.0;
            // 收集。
            for (int i = lo; i < hi; ++i)
            {
                // 三角核权重。
                const double t = std::fabs((i + 0.5 - center) * scaleY);
                // 支撑外为 0。
                const double w = t < 1.0 ? (1.0 - t) : 0.0;
                // 记录。
                rows[size_t(y)].idx.push_back(i);
                // 记录。
                rows[size_t(y)].wgt.push_back(w);
                // 累加。
                sum += w;
            }
            // 兜底。
            if (sum <= 0.0)
            {
                // 最近行。
                rows[size_t(y)].idx.assign(1, std::min(src.height - 1, int(center)));
                // 权重 1。
                rows[size_t(y)].wgt.assign(1, 1.0);
            }
            else
            {
                // 归一化。
                for (double& w : rows[size_t(y)].wgt) w /= sum;
            }
        }

        // 第一遍：水平方向把源图缩到 dstW × src.height，用 float 中间结果避免反复量化。
        std::vector<float> tmp(size_t(dstW) * size_t(src.height) * 3, 0.0f);
        // 逐源行。
        for (int y = 0; y < src.height; ++y)
        {
            // 源行首。
            const unsigned char* srcRow = src.rgb.data() + size_t(y) * size_t(src.width) * 3;
            // 目标行首（float）。
            float* dstRow = tmp.data() + size_t(y) * size_t(dstW) * 3;
            // 逐目标列。
            for (int x = 0; x < dstW; ++x)
            {
                // 该列的贡献。
                const Contributions& c = cols[size_t(x)];
                // 三通道累加器。
                double acc0 = 0.0, acc1 = 0.0, acc2 = 0.0;
                // 遍历贡献像素。
                for (size_t k = 0; k < c.idx.size(); ++k)
                {
                    // 源像素地址。
                    const unsigned char* p = srcRow + size_t(c.idx[k]) * 3;
                    // 加权累加三个通道。
                    acc0 += p[0] * c.wgt[k];
                    // 绿。
                    acc1 += p[1] * c.wgt[k];
                    // 蓝。
                    acc2 += p[2] * c.wgt[k];
                }
                // 写入中间结果。
                dstRow[size_t(x) * 3 + 0] = float(acc0);
                // 绿。
                dstRow[size_t(x) * 3 + 1] = float(acc1);
                // 蓝。
                dstRow[size_t(x) * 3 + 2] = float(acc2);
            }
        }
        // 第二遍：垂直方向把 tmp 缩到 dstW × dstH，并四舍五入成字节。
        for (int y = 0; y < dstH; ++y)
        {
            // 该行的贡献。
            const Contributions& c = rows[size_t(y)];
            // 目标行首。
            unsigned char* dstRow = dst.rgb.data() + size_t(y) * size_t(dstW) * 3;
            // 逐列。
            for (int x = 0; x < dstW; ++x)
            {
                // 三通道累加器。
                double acc0 = 0.0, acc1 = 0.0, acc2 = 0.0;
                // 遍历贡献行。
                for (size_t k = 0; k < c.idx.size(); ++k)
                {
                    // 中间结果中对应像素。
                    const float* p = tmp.data() + (size_t(c.idx[k]) * size_t(dstW) + size_t(x)) * 3;
                    // 加权累加。
                    acc0 += p[0] * c.wgt[k];
                    // 绿。
                    acc1 += p[1] * c.wgt[k];
                    // 蓝。
                    acc2 += p[2] * c.wgt[k];
                }
                // 四舍五入写回（clampRound 内部处理越界）。
                dstRow[size_t(x) * 3 + 0] = clampRound(acc0);
                // 绿。
                dstRow[size_t(x) * 3 + 1] = clampRound(acc1);
                // 蓝。
                dstRow[size_t(x) * 3 + 2] = clampRound(acc2);
            }
        }
        // 返回缩放结果。
        return dst;
    }

    // 网格渲染：导出视频时 ffmpeg 已经把帧缩到“列×行”，这里直接按格渲染，省掉一次缩放。
    XuImage xuRenderGrid(const unsigned char* grid, int columns, int rows,
                         int cellW, int cellH, bool fillBackground)
    {
        // 结果图，失败时为空图。
        XuImage out;
        // 参数校验：没有网格或行列非法，直接返回空图。
        if (!grid || columns <= 0 || rows <= 0) return out;
        // 字符格宽度限制在 2~32，避免离谱参数把内存打爆（与原版 clamp 一致）。
        cellW = std::clamp(cellW, 2, 32);
        // 字符格高度限制在 4~64，同上。
        cellH = std::clamp(cellH, 4, 64);
        // 输出尺寸 = 列数×格宽、行数×格高。
        out.width = columns * cellW;
        out.height = rows * cellH;
        // 预分配输出缓冲并清零（黑色底）。
        out.rgb.assign(size_t(out.width) * size_t(out.height) * 3, 0);
        // 取只读图集。
        const XuAtlas& a = xuAtlas();
        // 每行输出的字节步长（紧凑存储，无对齐填充）。
        const size_t outStride = size_t(out.width) * 3;
        // 逐字符行处理。
        for (int gy = 0; gy < rows; ++gy)
        {
            // 逐字符列处理。
            for (int gx = 0; gx < columns; ++gx)
            {
                // 该格源像素在 grid 里的下标（每像素 3 字节）。
                const unsigned char* px = grid + (size_t(gy) * size_t(columns) + size_t(gx)) * 3;
                // 取源格三通道。
                const unsigned char r = px[0], g = px[1], b = px[2];
                // 0~1 的浮点亮度，用于算前景/背景亮度。
                const double t = lumaOf(r, g, b);
                // 查表得到这一格用哪个字符。
                const int gi = a.lookup[luma255Of(r, g, b)];
                // 该字符的墨量（0~1），背景反解要用。
                const double cov = a.coverage[gi];
                // 前景亮度：比原亮度再亮 0.26，让笔画浮起来，最多 1.0。
                const double wantFg = std::min(1.0, t + 0.26);
                // 前景色：保持色相缩放到 wantFg。
                unsigned char fg[3];
                // 调用统一的颜色缩放函数。
                scaleColor(r, g, b, wantFg, fg);
                // 背景色默认纯黑（不勾选“背景颜色填充”时就是它）。
                unsigned char bg[3] = {0, 0, 0};
                // 勾选背景填充时，按墨量反解背景亮度。
                if (fillBackground)
                {
                    // 由“平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度”解出背景亮度。
                    double bgY = (t - cov * wantFg) / std::max(1e-6, 1.0 - cov);
                    // 裁到 0~1，防止出现负色或过曝。
                    bgY = std::clamp(bgY, 0.0, 1.0);
                    // 背景同样保持色相，只是亮度更低（同色暗光补齐底色）。
                    scaleColor(r, g, b, bgY, bg);
                }
                // 该字符格在输出图里的左上角坐标。
                const int ox = gx * cellW;
                const int oy = gy * cellH;
                // 逐像素画这一格。
                for (int y = 0; y < cellH; ++y)
                {
                    // 目标行首地址。
                    unsigned char* row = out.rgb.data() + size_t(oy + y) * outStride + size_t(ox) * 3;
                    // 逐像素。
                    for (int x = 0; x < cellW; ++x)
                    {
                        // 蒙版值（0~1）：0 = 纯背景，1 = 纯笔画。
                        const double alpha = maskAt(a, gi, x, y, cellW, cellH);
                        // 目标像素地址。
                        unsigned char* dstPx = row + size_t(x) * 3;
                        // 三通道在 bg→fg 之间线性插值，输出不透明像素。
                        for (int c = 0; c < 3; ++c)
                        {
                            // 加权插值。
                            dstPx[c] = clampRound(bg[c] + (fg[c] - bg[c]) * alpha);
                        }
                    }
                }
            }
        }
        // 返回渲染好的字符画。
        return out;
    }

    // 任意尺寸帧的渲染：先缩到“一格一像素”，再复用网格渲染，避免维护两套颜色逻辑。
    XuImage xuRender(const XuImage& frame, int columns, int cellW, int cellH, bool fillBackground)
    {
        // 空帧直接返回空图，调用方保持界面不变。
        if (frame.empty()) return XuImage();
        // 列数限制在合法范围，防止外部传 0 或超大值拖垮内存。
        columns = std::clamp(columns, kMinColumns, kMaxColumns);
        // 按原图宽高比换算字符行数。
        const int rows = xuRowCount(frame.width, frame.height, columns, cellW, cellH);
        // 行数非法（源尺寸异常）时返回空图。
        if (rows <= 0) return XuImage();
        // 双线性缩到“列×行”，每个像素正好对应一个字符格。
        XuImage small = xuResizeBilinear(frame, columns, rows);
        // 缩放出错（内存不足等）时返回空图。
        if (small.empty()) return XuImage();
        // 交给网格渲染完成最后的字符画。
        return xuRenderGrid(small.rgb.data(), columns, rows, cellW, cellH, fillBackground);
    }

    // 文本字符画：与图像字符画共用同一套查表，保证 TXT 与 PNG 的画面构图一致。
    std::string xuTextArt(const XuImage& frame, int columns, int cellW, int cellH)
    {
        // 空帧返回空串，调用方据此提示失败。
        if (frame.empty()) return std::string();
        // 列数同样限制在 10~800。
        columns = std::clamp(columns, kMinColumns, kMaxColumns);
        // 行数按比例换算。
        const int rows = xuRowCount(frame.width, frame.height, columns, cellW, cellH);
        // 行数非法直接返回空串。
        if (rows <= 0) return std::string();
        // 缩到网格尺寸后查表取字符。
        XuImage small = xuResizeBilinear(frame, columns, rows);
        // 缩放失败返回空串。
        if (small.empty()) return std::string();
        // 走网格版文本生成。
        return xuTextArtGrid(small.rgb.data(), columns, rows);
    }

    // 网格版文本：播放/导出时直接调用，避免二次缩放导致文字与图像比例错乱。
    std::string xuTextArtGrid(const unsigned char* grid, int columns, int rows)
    {
        // 参数校验：网格为空或行列非法，返回空串。
        if (!grid || columns <= 0 || rows <= 0) return std::string();
        // 取图集（字符顺序 + 亮度查找表）。
        const XuAtlas& a = xuAtlas();
        // 预留足够空间：每格 1 字符 + 每行 1 个换行，减少反复扩容。
        std::string text;
        // 预留容量，长视频导出 TXT 时能省不少拷贝。
        text.reserve(size_t(rows) * (size_t(columns) + 1));
        // 逐行拼接。
        for (int y = 0; y < rows; ++y)
        {
            // 逐列查表取字符。
            for (int x = 0; x < columns; ++x)
            {
                // 该格像素地址。
                const unsigned char* px = grid + (size_t(y) * size_t(columns) + size_t(x)) * 3;
                // 亮度下标 → 字符序号 → 字符本身。
                text.push_back(a.order[a.lookup[luma255Of(px[0], px[1], px[2])]]);
            }
            // 行末换行（与 python 版一致，最后一行也有换行）。
            text.push_back('\n');
        }
        // 返回完整文本。
        return text;
    }
} // namespace xu