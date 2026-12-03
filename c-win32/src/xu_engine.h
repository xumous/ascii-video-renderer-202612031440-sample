/* ============================================================================
 * xu_engine.h —— 徐某 ASCII 字符画渲染引擎（纯 C99，逐像素对齐原版 Xyx）
 *
 * 为什么独立成一层：预览、静态导出、视频导出、TXT 导出四条路径都要用同一套
 * 算法，只有集中实现才能保证“预览看到的 = 导出的 = 视频里的”。本层不做任何
 * 文件 IO，也不碰 ffmpeg：输入是内存里的 RGB24 像素，输出也是内存像素。
 *
 * 与别处的关系：xu_ui（画布）、xu_export（视频逐帧）、xu_cli（自检）都调用它；
 * 图集字节来自 atlas_blob.h（与其它 22 个语言版本完全同一份）。
 * ==========================================================================*/
#ifndef XU_ENGINE_H
#define XU_ENGINE_H

#include <stdint.h>

/* 字符格固定 4×8 像素：与原版 task6_3 完全一致，跨语言版本必须相同。 */
#define XU_CELL_W 4
#define XU_CELL_H 8
/* 可打印 ASCII 32~126，共 95 个字符。 */
#define XU_GLYPH_COUNT 95
/* 列数滑块范围，与 SPEC 第 1 节一致。 */
#define XU_MIN_COLUMNS 10
#define XU_MAX_COLUMNS 800
/* 图集总字节数：95*32 蒙版 + 95 字符顺序 + 256 查找表 = 3391。 */
#define XU_ATLAS_SIZE 3391

/* ---------------------------------------------------------------------------
 * 图集：程序启动时解码一次，之后所有帧共用（避免每帧重复解析）。
 * ------------------------------------------------------------------------- */
typedef struct XuAtlas
{
    /* 每个字符 8 行 × 4 列的 alpha 蒙版，已归一化成 0~1 的浮点覆盖度。 */
    float mask[XU_GLYPH_COUNT][XU_CELL_H][XU_CELL_W];
    /* 按 coverage 升序排好的字符顺序（下标 → ASCII 字符）。 */
    char order[XU_GLYPH_COUNT + 1];
    /* 亮度查找表：下标是 0~255 的整数亮度，值是字符序号。 */
    unsigned char lut[256];
    /* 每个字符的墨量（蒙版均值），用于反解背景色。 */
    float coverage[XU_GLYPH_COUNT];
    /* 初始化完成标记，1 表示可以安全渲染。 */
    int ready;
} XuAtlas;

/* 解码内嵌图集；返回 1 成功。进程内重复调用是安全的（幂等）。 */
int xu_atlas_init(XuAtlas* atlas);

/* 按源宽高比算出字符行数：rows = round(cols*srcH*cellW/(srcW*cellH))，最少 1 行。 */
int xu_row_count(int src_w, int src_h, int columns, int cell_w, int cell_h);

/* 三角形（双线性）滤波缩放：把 src 的 RGB24 缩到 dst 尺寸。
 * 为什么不用最近邻：缩到 300 列时最近邻会大量丢细节、出现锯齿；
 * 这里复刻 Pillow/Qt SmoothTransformation 的三角滤波（下采样时按比例扩大
 * 采样支撑域），保证与 Python/Qt 版本的画面观感一致。 */
void xu_resize_rgb(const uint8_t* src, int sw, int sh, uint8_t* dst, int dw, int dh);

/* 把“列数×行数”的小网格渲染成 (rows*cell_h) × (cols*cell_w) 的彩色字符画。
 * out 必须至少 cols*cell_w*rows*cell_h*3 字节；fill_bg!=0 时按覆盖率反解底色。 */
void xu_render_grid(const XuAtlas* atlas, const uint8_t* grid, int cols, int rows,
                    int cell_w, int cell_h, int fill_bg, uint8_t* out);

/* 一步到位：任意尺寸 RGB 帧 → 字符画。成功返回 1，并写回 out/out_w/out_h。
 * 返回的 out 是 malloc 分配的，调用方负责 free。 */
int xu_render_frame(const XuAtlas* atlas, const uint8_t* frame, int fw, int fh,
                    int columns, int cell_w, int cell_h, int fill_bg,
                    uint8_t** out, int* out_w, int* out_h);

/* 把一帧图像转成纯文本字符画（每个字符格一个 ASCII 字符，行尾 \n）。
 * 返回 malloc 出来的 UTF-8/ASCII 串，调用方 free；失败返回 NULL。 */
char* xu_text_art(const XuAtlas* atlas, const uint8_t* frame, int fw, int fh, int columns);

/* 把已经是“列×行”的网格直接转文本（视频导出时避免二次缩放造成比例错乱）。 */
char* xu_text_art_grid(const XuAtlas* atlas, const uint8_t* grid, int cols, int rows);

#endif /* XU_ENGINE_H */