/* ============================================================================
 * xu_engine.c —— 字符画渲染引擎实现（纯 C99，无任何外部依赖）
 *
 * 算法来源：SPEC 第 2 节 + python-tk/src/xu_ascii.py（numpy 版）。这里把向量
 * 运算还原成逐格循环，数学公式一字不改，保证两者渲染结果逐像素一致。
 *
 * 关键知识：
 *   1. Rec.709 亮度：Y = 0.2126R + 0.7152G + 0.0722B；
 *   2. 墨量 coverage：字符 alpha 蒙版的平均值，用于把字符从“淡”排到“浓”，
 *      也用于反解背景亮度（让整格平均亮度尽量贴近原像素亮度）；
 *   3. 查找表：target = min(luma/255, 0.82)，取 coverage ≤ target 的最后一个
 *      字符。图集生成时已把这一步烘焙成 256 字节的 lut，运行期只查表；
 *   4. 三角滤波缩放：下采样时按缩放比例扩大滤波支撑域，等价于 Pillow 的
 *      BILINEAR / Qt 的 SmoothTransformation，缩到 300 列也不会出现锯齿。
 * ==========================================================================*/
#include "xu_engine.h"
#include "atlas_blob.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>

/* 图集布局常量：前 95*32 字节是蒙版，接着 95 字节字符顺序，最后 256 字节 lut。 */
#define XU_MASK_BYTES (XU_GLYPH_COUNT * XU_CELL_W * XU_CELL_H)

/* --------------------------------------------------------------------------
 * 内部：三角形滤波权重表
 *
 * 对每个目标像素 i 预先算出“参与加权求和的源像素区间 [start, start+count)
 * 以及归一化后的权重”，这样缩放时内层循环只剩乘加，速度最快。
 * ------------------------------------------------------------------------*/
typedef struct XuCoeffs
{
    int* start; /* 每个目标像素的第一个源下标 */
    int* count; /* 每个目标像素的采样点数 */
    int* off; /* 权重在 w 里的起始偏移，长度 n+1 */
    float* w; /* 所有目标像素的权重顺序排开 */
    int n; /* 目标长度 */
} XuCoeffs;

/* 释放权重表内部的所有数组（可对全零结构调用）。 */
static void coeffs_free(XuCoeffs* c)
{
    /* 逐个释放，free(NULL) 是安全的，所以不需要判空。 */
    free(c->start);
    free(c->count);
    free(c->off);
    free(c->w);
    /* 全部复位，防止调用方误用已释放的指针。 */
    c->start = NULL;
    c->count = NULL;
    c->off = NULL;
    c->w = NULL;
    c->n = 0;
}

/* 构建一维缩放权重表：srcN 个源点 → dstN 个目标点。成功返回 1。 */
static int coeffs_build(XuCoeffs* c, int srcN, int dstN)
{
    /* 起步先清零，后面任何一步失败都能直接 coeffs_free 清理。 */
    memset(c, 0, sizeof(*c));
    /* 源/目标长度必须为正，否则除以 0。 */
    if (srcN <= 0 || dstN <= 0) { return 0; }

    /* 缩放比：>1 表示下采样（缩小），<1 表示上采样（放大）。 */
    double scale = (double)srcN / (double)dstN;
    /* 下采样时滤波支撑域按 scale 放大，这是“抗锯齿”的关键；上采样固定 1。 */
    double filter_scale = (scale < 1.0) ? 1.0 : scale;
    /* 支撑半径 = 三角核半径 1.0 × 滤波尺度。 */
    double support = 1.0 * filter_scale;
    /* 核函数自变量还要乘 1/filter_scale 才能映射回 [-1,1] 的三角核定义域。 */
    double ss = 1.0 / filter_scale;

    /* 分配四个数组，先全部申请成功再使用。 */
    c->start = (int*)malloc(sizeof(int) * (size_t)dstN);
    c->count = (int*)malloc(sizeof(int) * (size_t)dstN);
    c->off = (int*)malloc(sizeof(int) * (size_t)(dstN + 1));
    if (c->start == NULL || c->count == NULL || c->off == NULL)
    {
        coeffs_free(c);
        return 0;
    }
    c->n = dstN;
    /* 权重总量要跑一遍才知道，先统计总点数，再一次性分配，避免 realloc。 */
    long total = 0;
    for (int i = 0; i < dstN; ++i)
    {
        /* 目标像素中心对应的源坐标（用中心对齐，避免整体偏移半个像素）。 */
        double center = ((double)i + 0.5) * scale;
        /* 采样左边界；+0.5 是四舍五入到整数下标。 */
        int xmin = (int)(center - support + 0.5);
        /* 越界裁剪。 */
        if (xmin < 0) { xmin = 0; }
        /* 采样右边界（不含）。 */
        int xmax = (int)(center + support + 0.5);
        if (xmax > srcN) { xmax = srcN; }
        /* 极端情况下一个点都没采到（浮点误差），退化成最近邻一个点。 */
        if (xmax <= xmin)
        {
            xmin = (int)center;
            if (xmin >= srcN) { xmin = srcN - 1; }
            xmax = xmin + 1;
        }
        /* 记录起点与点数。 */
        c->start[i] = xmin;
        c->count[i] = xmax - xmin;
        /* 累加总点数。 */
        total += c->count[i];
    }
    /* 按总点数分配权重数组。 */
    c->w = (float*)malloc(sizeof(float) * (size_t)total);
    if (c->w == NULL)
    {
        coeffs_free(c);
        return 0;
    }
    /* 填权重：逐个目标像素算三角核并归一化。 */
    long cursor = 0;
    for (int i = 0; i < dstN; ++i)
    {
        /* 记录该像素权重在 w 中的起始偏移。 */
        c->off[i] = (int)cursor;
        /* 重新算中心（与上面一致）。 */
        double center = ((double)i + 0.5) * scale;
        /* 权重总和，用于归一化，保证亮度不被缩放改变。 */
        double sum = 0.0;
        for (int k = 0; k < c->count[i]; ++k)
        {
            /* 三角核自变量：采样点相对中心、已归一化到核的定义域。 */
            double d = (double)(c->start[i] + k) - center + 0.5;
            /* 映射到核空间并取绝对值。 */
            double t = fabs(d * ss);
            /* 三角核 f(t)=1-t（|t|<1），超出范围取 0。 */
            double wv = (t < 1.0) ? (1.0 - t) : 0.0;
            /* 存权重。 */
            c->w[cursor++] = (float)wv;
            /* 累加。 */
            sum += wv;
        }
        /* 归一化：总和为 0 时（理论上不会）退化成平均分。 */
        if (sum <= 1e-9) { sum = (double)c->count[i]; }
        for (int k = 0; k < c->count[i]; ++k)
        {
            /* 除以总和，使每个目标像素的权重之和恰好为 1。 */
            c->w[c->off[i] + k] = (float)(c->w[c->off[i] + k] / sum);
        }
    }
    /* 末尾偏移用于边界判断（虽然本文件只用到 off[i]）。 */
    c->off[dstN] = (int)cursor;
    return 1;
}

/* --------------------------------------------------------------------------
 * 三角滤波缩放（RGB24，先水平后垂直两趟）
 * ------------------------------------------------------------------------*/
void xu_resize_rgb(const uint8_t* src, int sw, int sh, uint8_t* dst, int dw, int dh)
{
    /* 参数非法时什么都不做，避免越界写（调用方已校验，这里是最后一道防线）。 */
    if (src == NULL || dst == NULL || sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0) { return; }

    /* 尺寸完全一致时直接整块拷贝，省掉两趟滤波（播放时经常遇到）。 */
    if (sw == dw && sh == dh)
    {
        memcpy(dst, src, (size_t)sw * (size_t)sh * 3u);
        return;
    }

    /* 水平权重表（sw→dw）与垂直权重表（sh→dh）。 */
    XuCoeffs hx, vy;
    if (!coeffs_build(&hx, sw, dw)) { return; }
    if (!coeffs_build(&vy, sh, dh))
    {
        coeffs_free(&hx);
        return;
    }

    /* 水平趟的输出按 8 位保存：Pillow 的 ImagingResampleHorizontal 也是先把
     * 水平结果量化成 8 位再做垂直趟，这里保持一致，跨语言结果才能对得上。 */
    uint8_t* tmp = (uint8_t*)malloc((size_t)dw * (size_t)sh * 3u);
    if (tmp == NULL)
    {
        coeffs_free(&hx);
        coeffs_free(&vy);
        return;
    }

    /* ---- 第一趟：逐行把宽度从 sw 缩到 dw ---- */
    for (int y = 0; y < sh; ++y)
    {
        /* 源行起点（每像素 3 字节）。 */
        const uint8_t* srow = src + (size_t)y * (size_t)sw * 3u;
        /* 目标行起点。 */
        uint8_t* trow = tmp + (size_t)y * (size_t)dw * 3u;
        for (int x = 0; x < dw; ++x)
        {
            /* 三个通道分别累加。 */
            float r = 0.0f, g = 0.0f, b = 0.0f;
            /* 取该目标像素的采样起点 / 点数 / 权重偏移。 */
            int s0 = hx.start[x], n = hx.count[x], o = hx.off[x];
            for (int k = 0; k < n; ++k)
            {
                /* 源像素指针。 */
                const uint8_t* p = srow + ((size_t)(s0 + k)) * 3u;
                /* 权重。 */
                float w = hx.w[o + k];
                /* 加权累加三个通道。 */
                r += w * (float)p[0];
                g += w * (float)p[1];
                b += w * (float)p[2];
            }
            /* 四舍五入并裁剪到 0~255，写回 8 位中间缓冲。 */
            int ir = (int)(r + 0.5f), ig = (int)(g + 0.5f), ib = (int)(b + 0.5f);
            if (ir < 0) { ir = 0; }
            if (ir > 255) { ir = 255; }
            if (ig < 0) { ig = 0; }
            if (ig > 255) { ig = 255; }
            if (ib < 0) { ib = 0; }
            if (ib > 255) { ib = 255; }
            trow[x * 3 + 0] = (uint8_t)ir;
            trow[x * 3 + 1] = (uint8_t)ig;
            trow[x * 3 + 2] = (uint8_t)ib;
        }
    }

    /* ---- 第二趟：逐列把高度从 sh 缩到 dh ---- */
    for (int y = 0; y < dh; ++y)
    {
        /* 目标行起点。 */
        uint8_t* drow = dst + (size_t)y * (size_t)dw * 3u;
        /* 该目标行的采样起点 / 点数 / 权重偏移。 */
        int s0 = vy.start[y], n = vy.count[y], o = vy.off[y];
        for (int x = 0; x < dw; ++x)
        {
            /* 三个通道累加（float）。 */
            float r = 0.0f, g = 0.0f, b = 0.0f;
            for (int k = 0; k < n; ++k)
            {
                /* 源行（中间缓冲里的第 s0+k 行）。 */
                const uint8_t* trow = tmp + (size_t)(s0 + k) * (size_t)dw * 3u;
                /* 权重。 */
                float w = vy.w[o + k];
                /* 加权累加。 */
                r += w * (float)trow[x * 3 + 0];
                g += w * (float)trow[x * 3 + 1];
                b += w * (float)trow[x * 3 + 2];
            }
            /* 加 0.5 后取整 = 四舍五入；再裁剪到 0~255 防止浮点误差越界。 */
            int ir = (int)(r + 0.5f), ig = (int)(g + 0.5f), ib = (int)(b + 0.5f);
            if (ir < 0) { ir = 0; }
            if (ir > 255) { ir = 255; }
            if (ig < 0) { ig = 0; }
            if (ig > 255) { ig = 255; }
            if (ib < 0) { ib = 0; }
            if (ib > 255) { ib = 255; }
            /* 写入目标行。 */
            drow[x * 3 + 0] = (uint8_t)ir;
            drow[x * 3 + 1] = (uint8_t)ig;
            drow[x * 3 + 2] = (uint8_t)ib;
        }
    }

    /* 释放中间缓冲与权重表。 */
    free(tmp);
    coeffs_free(&hx);
    coeffs_free(&vy);
}

/* --------------------------------------------------------------------------
 * 图集初始化
 * ------------------------------------------------------------------------*/
int xu_atlas_init(XuAtlas* atlas)
{
    /* 空指针保护。 */
    if (atlas == NULL) { return 0; }
    /* 重复调用直接返回成功：图集是常量，解一次就够。 */
    if (atlas->ready) { return 1; }

    /* 前 3040 字节是 95 个字符的 4×8 蒙版，逐字节除 255 归一化。 */
    for (int g = 0; g < XU_GLYPH_COUNT; ++g)
    {
        /* 每个字符 32 字节，行优先（8 行 × 4 列）。 */
        const unsigned char* m = xu_atlas_blob + (size_t)g * (size_t)(XU_CELL_W * XU_CELL_H);
        /* 累加墨量，用于求 coverage。 */
        float sum = 0.0f;
        for (int y = 0; y < XU_CELL_H; ++y)
        {
            for (int x = 0; x < XU_CELL_W; ++x)
            {
                /* 归一化：0~255 → 0~1，与 Python 版 /255.0 完全一致。 */
                float v = (float)m[y * XU_CELL_W + x] / 255.0f;
                /* 存进蒙版表。 */
                atlas->mask[g][y][x] = v;
                /* 累加用于均值。 */
                sum += v;
            }
        }
        /* 墨量 = 32 个蒙版值的平均，和 Python 的 masks.mean(axis=(1,2)) 等价。 */
        atlas->coverage[g] = sum / (float)(XU_CELL_W * XU_CELL_H);
    }

    /* 接着 95 字节是排好序的字符序列，直接拷成 C 字符串（多留 1 字节给 0）。 */
    memcpy(atlas->order, xu_atlas_blob + XU_MASK_BYTES, (size_t)XU_GLYPH_COUNT);
    /* 结尾补 0，方便调试时当字符串打印。 */
    atlas->order[XU_GLYPH_COUNT] = 0;

    /* 最后 256 字节是亮度→字符序号的查找表，逐字节拷贝。 */
    memcpy(atlas->lut, xu_atlas_blob + XU_MASK_BYTES + XU_GLYPH_COUNT, 256u);

    /* 标记可用。 */
    atlas->ready = 1;
    return 1;
}

/* --------------------------------------------------------------------------
 * 行数换算
 * ------------------------------------------------------------------------*/
int xu_row_count(int src_w, int src_h, int columns, int cell_w, int cell_h)
{
    /* 源尺寸或列数非法时返回 0，调用方据此显示“无图像”，不会除零崩溃。 */
    if (src_w <= 0 || src_h <= 0 || columns <= 0) { return 0; }
    /* 字符格至少 1 像素：外面传 0 时防止除零。 */
    if (cell_w < 1) { cell_w = 1; }
    if (cell_h < 1) { cell_h = 1; }
    /* 核心公式：保持“字符画面宽高比 = 原画面宽高比”。
     * 宽度像素 = columns*cell_w，高度像素 = rows*cell_h，令两者之比等于源比例，
     * 解出 rows = columns*srcH*cell_w/(srcW*cell_h)。 */
    double r = (double)columns * (double)src_h * (double)cell_w /
        ((double)src_w * (double)cell_h);
    /* 四舍五入（+0.5 取整），最少 1 行。 */
    int rows = (int)(r + 0.5);
    if (rows < 1) { rows = 1; }
    return rows;
}

/* --------------------------------------------------------------------------
 * 单个颜色保持色相地缩放到目标亮度（对应 Python 的 _scale_color）
 * 输入输出都是 0~255 的浮点；结果写回 out[3]。
 * ------------------------------------------------------------------------*/
static void xu_scale_color(float r, float g, float b, float y_target, float out[3])
{
    /* 原颜色的 Rec.709 亮度（0~1）。 */
    float y = (0.2126f * r + 0.7152f * g + 0.0722f * b) / 255.0f;
    /* 原色接近纯黑时没法缩放（除零），直接输出黑色，与原版 if (y < 1e-6) 一致。 */
    if (y < 1e-6f)
    {
        /* 三通道清零。 */
        out[0] = out[1] = out[2] = 0.0f;
        return;
    }
    /* 缩放系数：三通道同乘，色相完全不变。 */
    float k = y_target / y;
    /* 乘出结果。 */
    float rr = r * k, gg = g * k, bb = b * k;
    /* 找最大通道，超过 255 说明已经过曝。 */
    float peak = rr;
    if (gg > peak) { peak = gg; }
    if (bb > peak) { peak = bb; }
    /* 过曝就整体压回：三个通道同比缩小，避免某个通道先被裁剪造成偏色。 */
    if (peak > 255.0f)
    {
        /* 压回系数（peak 一定大于 0，不存在除零）。 */
        float kk = 255.0f / peak;
        rr *= kk;
        gg *= kk;
        bb *= kk;
    }
    /* 裁剪到合法范围（负亮度目标会产生负数，必须拦掉）。 */
    if (rr < 0.0f) { rr = 0.0f; }
    if (rr > 255.0f) { rr = 255.0f; }
    if (gg < 0.0f) { gg = 0.0f; }
    if (gg > 255.0f) { gg = 255.0f; }
    if (bb < 0.0f) { bb = 0.0f; }
    if (bb > 255.0f) { bb = 255.0f; }
    /* 写回。 */
    out[0] = rr;
    out[1] = gg;
    out[2] = bb;
}

/* --------------------------------------------------------------------------
 * 网格渲染：整个程序最热的函数（每帧都要跑一遍）
 * ------------------------------------------------------------------------*/
void xu_render_grid(const XuAtlas* atlas, const uint8_t* grid, int cols, int rows,
                    int cell_w, int cell_h, int fill_bg, uint8_t* out)
{
    /* 参数校验：任何一个不合法都直接返回，宁可黑屏也不能越界写。 */
    if (atlas == NULL || grid == NULL || out == NULL) { return; }
    if (cols <= 0 || rows <= 0 || cell_w <= 0 || cell_h <= 0) { return; }

    /* 逐行处理字符格。 */
    for (int cy = 0; cy < rows; ++cy)
    {
        /* 该行字符格在输出图里的起始行像素。 */
        int py0 = cy * cell_h;
        for (int cx = 0; cx < cols; ++cx)
        {
            /* 取该格对应的源像素（已经被缩放到“一格一像素”）。 */
            const uint8_t* p = grid + ((size_t)cy * (size_t)cols + (size_t)cx) * 3u;
            /* 转成浮点，后面所有颜色运算都在浮点里做，最后一次量化。 */
            float r = (float)p[0], g = (float)p[1], b = (float)p[2];
            /* 亮度（0~1）。 */
            float luma = (0.2126f * r + 0.7152f * g + 0.0722f * b) / 255.0f;
            /* 整数亮度（0~255），四舍五入后裁剪，作为查找表下标。 */
            int l255 = (int)(0.2126f * r + 0.7152f * g + 0.0722f * b + 0.5f);
            if (l255 < 0) { l255 = 0; }
            if (l255 > 255) { l255 = 255; }
            /* 查表得到该格使用哪个字符。 */
            int gi = atlas->lut[l255];
            /* 防御：图集若被破坏，序号越界会立刻段错误，这里钳住。 */
            if (gi < 0 || gi >= XU_GLYPH_COUNT) { gi = 0; }

            /* 前景亮度：比原亮度亮 0.26，让笔画从底色里“浮”出来（原版 wantFg）。 */
            float want_fg = luma + 0.26f;
            if (want_fg > 1.0f) { want_fg = 1.0f; }
            /* 前景色。 */
            float fg[3];
            xu_scale_color(r, g, b, want_fg, fg);

            /* 背景色：默认纯黑。 */
            float bg[3] = {0.0f, 0.0f, 0.0f};
            if (fill_bg)
            {
                /* 该字符的墨量。 */
                float cov = atlas->coverage[gi];
                /* 反解背景亮度：整格平均亮度 = cov*前景 + (1-cov)*背景。
                 * 分母用 max(1e-6, 1-cov)，与 Python 完全一致（cov=1 时无法反解）。 */
                float denom = 1.0f - cov;
                if (denom < 1e-6f) { denom = 1e-6f; }
                float bg_y = (luma - cov * want_fg) / denom;
                /* 背景亮度裁剪到 0~1，避免负色/过曝。 */
                if (bg_y < 0.0f) { bg_y = 0.0f; }
                if (bg_y > 1.0f) { bg_y = 1.0f; }
                /* 背景色同样保持色相，所以整格看起来还是原画面的色调。 */
                xu_scale_color(r, g, b, bg_y, bg);
            }

            /* 用 4×8 蒙版在 bg→fg 之间线性插值，写出这一格的像素。 */
            for (int y = 0; y < cell_h; ++y)
            {
                /* 输出图里的绝对行号。 */
                int py = py0 + y;
                /* 该行像素起点（每像素 3 字节）。 */
                uint8_t* orow = out + ((size_t)py * (size_t)cols * (size_t)cell_w + (size_t)cx * (size_t)cell_w) * 3u;
                /* 取该行蒙版（蒙版固定 8 行 4 列；cell_h/cell_w 非默认时按比例取样）。 */
                int my = (cell_h == XU_CELL_H) ? y : (y * XU_CELL_H / cell_h);
                if (my >= XU_CELL_H) { my = XU_CELL_H - 1; }
                for (int x = 0; x < cell_w; ++x)
                {
                    /* 蒙版列号，同样支持非默认字符格尺寸。 */
                    int mx = (cell_w == XU_CELL_W) ? x : (x * XU_CELL_W / cell_w);
                    if (mx >= XU_CELL_W) { mx = XU_CELL_W - 1; }
                    /* alpha 蒙版值（0~1）。 */
                    float a = atlas->mask[gi][my][mx];
                    /* 线性插值：bg + (fg-bg)*a。 */
                    float rr = bg[0] + (fg[0] - bg[0]) * a;
                    float gg = bg[1] + (fg[1] - bg[1]) * a;
                    float bb = bg[2] + (fg[2] - bg[2]) * a;
                    /* 四舍五入取整。 */
                    int ir = (int)(rr + 0.5f), ig = (int)(gg + 0.5f), ib = (int)(bb + 0.5f);
                    /* 裁剪（插值理论上不会越界，但浮点误差要防）。 */
                    if (ir < 0) { ir = 0; }
                    if (ir > 255) { ir = 255; }
                    if (ig < 0) { ig = 0; }
                    if (ig > 255) { ig = 255; }
                    if (ib < 0) { ib = 0; }
                    if (ib > 255) { ib = 255; }
                    /* 写入三个通道（结果一定不透明）。 */
                    orow[x * 3 + 0] = (uint8_t)ir;
                    orow[x * 3 + 1] = (uint8_t)ig;
                    orow[x * 3 + 2] = (uint8_t)ib;
                }
            }
        }
    }
}

/* --------------------------------------------------------------------------
 * 任意帧 → 字符画
 * ------------------------------------------------------------------------*/
int xu_render_frame(const XuAtlas* atlas, const uint8_t* frame, int fw, int fh,
                    int columns, int cell_w, int cell_h, int fill_bg,
                    uint8_t** out, int* out_w, int* out_h)
{
    /* 输出参数先清空，失败时调用方不会拿到野指针。 */
    if (out != NULL) { *out = NULL; }
    if (out_w != NULL) { *out_w = 0; }
    if (out_h != NULL) { *out_h = 0; }
    /* 空帧直接失败。 */
    if (atlas == NULL || !atlas->ready || frame == NULL || fw <= 0 || fh <= 0) { return 0; }
    /* 列数限制在滑块范围内，防止外部传 0 或 100000 把内存吃光。 */
    if (columns < XU_MIN_COLUMNS) { columns = XU_MIN_COLUMNS; }
    if (columns > XU_MAX_COLUMNS) { columns = XU_MAX_COLUMNS; }
    /* 字符格尺寸兜底（外部偶尔会显式传 0）。 */
    if (cell_w <= 0) { cell_w = XU_CELL_W; }
    if (cell_h <= 0) { cell_h = XU_CELL_H; }

    /* 算行数；为 0 说明参数非法。 */
    int rows = xu_row_count(fw, fh, columns, cell_w, cell_h);
    if (rows <= 0) { return 0; }

    /* 先缩到“一格一像素”的网格，再复用网格渲染，避免两套颜色逻辑。 */
    uint8_t* grid = (uint8_t*)malloc((size_t)columns * (size_t)rows * 3u);
    if (grid == NULL) { return 0; }
    /* 缩放（三角滤波）。 */
    xu_resize_rgb(frame, fw, fh, grid, columns, rows);

    /* 分配输出位图。 */
    int ow = columns * cell_w, oh = rows * cell_h;
    uint8_t* art = (uint8_t*)malloc((size_t)ow * (size_t)oh * 3u);
    if (art == NULL)
    {
        free(grid);
        return 0;
    }
    /* 渲染。 */
    xu_render_grid(atlas, grid, columns, rows, cell_w, cell_h, fill_bg, art);
    /* 网格用完即释放（长视频逐帧处理，不能累积内存）。 */
    free(grid);

    /* 回填结果。 */
    if (out != NULL) { *out = art; }
    else { free(art); }
    if (out_w != NULL) { *out_w = ow; }
    if (out_h != NULL) { *out_h = oh; }
    return 1;
}

/* --------------------------------------------------------------------------
 * 文本字符画
 * ------------------------------------------------------------------------*/
char* xu_text_art_grid(const XuAtlas* atlas, const uint8_t* grid, int cols, int rows)
{
    /* 参数校验。 */
    if (atlas == NULL || !atlas->ready || grid == NULL || cols <= 0 || rows <= 0) { return NULL; }
    /* 每行 cols 个字符 + 1 个换行，最后再 1 个结尾 0。 */
    size_t total = (size_t)rows * ((size_t)cols + 1u) + 1u;
    char* text = (char*)malloc(total);
    if (text == NULL) { return NULL; }
    /* 写指针游标。 */
    size_t pos = 0;
    for (int y = 0; y < rows; ++y)
    {
        for (int x = 0; x < cols; ++x)
        {
            /* 取该格源像素。 */
            const uint8_t* p = grid + ((size_t)y * (size_t)cols + (size_t)x) * 3u;
            /* 整数亮度。 */
            int l255 = (int)(0.2126f * (float)p[0] + 0.7152f * (float)p[1] + 0.0722f * (float)p[2] + 0.5f);
            if (l255 < 0) { l255 = 0; }
            if (l255 > 255) { l255 = 255; }
            /* 查表得到字符序号，再取字符本体。 */
            int gi = atlas->lut[l255];
            if (gi < 0 || gi >= XU_GLYPH_COUNT) { gi = 0; }
            text[pos++] = atlas->order[gi];
        }
        /* 行尾换行（使用 \n，与 Python 版导出的 TXT 完全一致）。 */
        text[pos++] = '\n';
    }
    /* 结尾 0。 */
    text[pos] = 0;
    return text;
}

char* xu_text_art(const XuAtlas* atlas, const uint8_t* frame, int fw, int fh, int columns)
{
    /* 空帧视为失败。 */
    if (atlas == NULL || !atlas->ready || frame == NULL || fw <= 0 || fh <= 0) { return NULL; }
    /* 列数限制与渲染一致，保证 TXT 和 PNG 构图一致。 */
    if (columns < XU_MIN_COLUMNS) { columns = XU_MIN_COLUMNS; }
    if (columns > XU_MAX_COLUMNS) { columns = XU_MAX_COLUMNS; }
    /* 行数。 */
    int rows = xu_row_count(fw, fh, columns, XU_CELL_W, XU_CELL_H);
    if (rows <= 0) { return NULL; }
    /* 缩到网格。 */
    uint8_t* grid = (uint8_t*)malloc((size_t)columns * (size_t)rows * 3u);
    if (grid == NULL) { return NULL; }
    xu_resize_rgb(frame, fw, fh, grid, columns, rows);
    /* 转文本并释放网格。 */
    char* text = xu_text_art_grid(atlas, grid, columns, rows);
    free(grid);
    return text;
}