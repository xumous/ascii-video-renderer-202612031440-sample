//! 徐某 ASCII 字符画渲染引擎（Rust 版）。
//!
//! 算法与 python-tk/src/xu_ascii.py、c-win32/src/xu_engine.c 逐字一致：
//!   * 图集：95 个可打印 ASCII 的 4×8 alpha 蒙版 + 墨量 + 256 项亮度查找表；
//!   * 亮度用 Rec.709：Y = 0.2126R + 0.7152G + 0.0722B；
//!   * 行数 rows = round(cols * srcH * 4 / (srcW * 8))，保证画面比例不变；
//!   * 每格：wantFg = min(1, luma+0.26)，前景/背景都保持色相缩放到目标亮度；
//!   * 背景填充时按“整格平均亮度 = 墨量×前景 + (1-墨量)×背景”反解背景亮度。
//!
//! 为什么要自己写缩放而不用第三方 crate：本版本坚持零第三方依赖，
//! 三角滤波（triangle filter）几十行就能实现，且与 Pillow BILINEAR 的
//! “下采样时按比例扩大滤波支撑域”做法一致，缩小到 300 列不会出现锯齿。
use crate::atlas::{ATLAS_BLOB, ATLAS_BLOB_SIZE};

/// 字符格宽度（像素），与原版固定 4。
pub const CELL_W: i32 = 4;
/// 字符格高度（像素），与原版固定 8。
pub const CELL_H: i32 = 8;
/// 列数下限，与滑块一致。
pub const MIN_COLUMNS: i32 = 10;
/// 列数上限，与滑块一致。
pub const MAX_COLUMNS: i32 = 800;
/// 可打印 ASCII 个数（32..126）。
pub const GLYPH_COUNT: usize = 95;
/// 蒙版区字节数：95 × 4 × 8 = 3040。
const MASK_BYTES: usize = GLYPH_COUNT * (CELL_W as usize) * (CELL_H as usize);

/// 图集：所有渲染共用的只读数据（进程内只初始化一次）。
pub struct Atlas {
    /// 归一化后的蒙版，布局 [glyph][y][x] → 0~1 的覆盖度。
    mask: Vec<f32>,
    /// 每个字符的墨量（蒙版均值），用于反解背景亮度。
    coverage: [f32; GLYPH_COUNT],
    /// 按墨量升序排好的字符本体。
    order: Vec<u8>,
    /// 亮度 → 字符序号的查找表。
    lut: [u8; 256],
    /// 是否初始化成功（长度校验失败时为 false）。
    ready: bool,
}

impl Atlas {
    /// 解码内嵌图集。长度不对时直接标记失败，绝不画出错误字符。
    pub fn new() -> Self {
        // 先按固定长度准备容器，避免后面频繁扩容。
        let mut mask = vec![0.0f32; MASK_BYTES];
        let mut coverage = [0.0f32; GLYPH_COUNT];
        let mut order = vec![0u8; GLYPH_COUNT];
        let mut lut = [0u8; 256];
        // 长度校验：转写脚本漏字节时这里会立刻发现。
        if ATLAS_BLOB_SIZE != 3391 || ATLAS_BLOB.len() != ATLAS_BLOB_SIZE {
            return Self { mask, coverage, order, lut, ready: false };
        }
        // 逐字符、逐像素把 0~255 归一化成 0~1，同时累加墨量。
        for g in 0..GLYPH_COUNT {
            // 该字符蒙版的起始字节。
            let base = g * (CELL_W as usize) * (CELL_H as usize);
            let mut sum = 0.0f32;
            for y in 0..CELL_H as usize {
                for x in 0..CELL_W as usize {
                    // 蒙版行优先：索引 = y*4 + x。
                    let v = ATLAS_BLOB[base + y * CELL_W as usize + x] as f32 / 255.0;
                    // 写进蒙版表。
                    mask[base + y * CELL_W as usize + x] = v;
                    // 累加用于求均值。
                    sum += v;
                }
            }
            // 墨量 = 32 个蒙版值的平均（与 numpy 的 mean 完全一致）。
            coverage[g] = sum / (CELL_W * CELL_H) as f32;
        }
        // 接着 95 字节是字符顺序。
        order.copy_from_slice(&ATLAS_BLOB[MASK_BYTES..MASK_BYTES + GLYPH_COUNT]);
        // 最后 256 字节是查找表。
        lut.copy_from_slice(&ATLAS_BLOB[MASK_BYTES + GLYPH_COUNT..MASK_BYTES + GLYPH_COUNT + 256]);
        Self { mask, coverage, order, lut, ready: true }
    }

    /// 图集是否可用。
    pub fn is_ready(&self) -> bool {
        self.ready
    }

    /// 首字符（应当是可打印 ASCII 的第一个空格），自检用。
    pub fn first_char(&self) -> u8 {
        self.order.first().copied().unwrap_or(0)
    }

    /// 取某字符某行列的蒙版值；索引越界时返回 0（防御损坏的图集）。
    #[inline]
    fn alpha(&self, glyph: usize, y: usize, x: usize) -> f32 {
        let idx = glyph * (CELL_W as usize) * (CELL_H as usize) + y * CELL_W as usize + x;
        self.mask.get(idx).copied().unwrap_or(0.0)
    }

    /// 按 0~255 亮度取字符序号（查表 + 越界钳制）。
    #[inline]
    fn glyph_index(&self, luma255: i32) -> usize {
        // 亮度先裁到 0~255，避免浮点误差越界访问。
        let l = luma255.clamp(0, 255) as usize;
        let gi = self.lut[l] as usize;
        // 图集损坏时序号可能越界，这里钳住防止 panic。
        if gi >= GLYPH_COUNT {
            0
        } else {
            gi
        }
    }

    /// 取字符本体。
    #[inline]
    fn glyph_char(&self, glyph: usize) -> u8 {
        self.order.get(glyph).copied().unwrap_or(b' ')
    }
}

/// 版本名，标题栏与“关于”共用。
pub fn style_name() -> &'static str {
    "V6 字符视频·Rust 桌面版·视频/TXT导出"
}

/// 版本说明（和原版一致地介绍播放、帧率、导出能力，末尾强调长视频修复）。
pub fn style_detail() -> &'static str {
    "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n\
     帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n\
     显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），\n\
     字符格固定 4×8 像素，画面比例不变。\n\
     导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，\n\
     不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n\
     导出文本：可把当前画面导出为 TXT 字符画。\n\
     长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；\n\
     帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。"
}

/// 按字符格宽高比换算字符行数，保证输出画面与原画面比例一致。
pub fn row_count(src_w: i32, src_h: i32, columns: i32, cell_w: i32, cell_h: i32) -> i32 {
    // 参数非法返回 0，调用方据此显示“无图像”，避免除零崩溃。
    if src_w <= 0 || src_h <= 0 || columns <= 0 {
        return 0;
    }
    // 字符格至少 1 像素。
    let cw = cell_w.max(1) as f64;
    let ch = cell_h.max(1) as f64;
    // rows = cols * srcH * cellW / (srcW * cellH)，四舍五入，最少 1 行。
    let r = columns as f64 * src_h as f64 * cw / (src_w as f64 * ch);
    ((r + 0.5) as i32).max(1)
}

/// 一维缩放权重表（三角核 + 下采样支撑域放大）。
struct Coeffs {
    /// 每个目标像素的起始源下标。
    start: Vec<i32>,
    /// 每个目标像素的采样点数。
    count: Vec<i32>,
    /// 权重数组里的起始偏移。
    off: Vec<usize>,
    /// 归一化后的权重（所有目标像素顺序排开）。
    w: Vec<f32>,
}

/// 构建一维权重表：src_n 个源点 → dst_n 个目标点。
fn coeffs_build(src_n: usize, dst_n: usize) -> Coeffs {
    // 缩放比：>1 表示下采样（缩小）。
    let scale = src_n as f64 / dst_n as f64;
    // 下采样时滤波支撑域按 scale 放大（抗锯齿的关键），上采样固定 1。
    let filter_scale = if scale < 1.0 { 1.0 } else { scale };
    // 三角核半径 1.0 乘滤波尺度。
    let support = filter_scale;
    // 核自变量要乘 1/filter_scale 才能映射回 [-1,1]。
    let ss = 1.0 / filter_scale;
    // 三个表先分配好。
    let mut start = vec![0i32; dst_n];
    let mut count = vec![0i32; dst_n];
    let mut off = vec![0usize; dst_n + 1];
    // 第一遍：算区间与点数，顺便统计权重总数。
    let mut total = 0usize;
    for i in 0..dst_n {
        // 目标像素中心对应的源坐标（中心对齐，避免整体偏移半个像素）。
        let center = (i as f64 + 0.5) * scale;
        // 左边界四舍五入后裁剪。
        let mut xmin = (center - support + 0.5) as i32;
        if xmin < 0 {
            xmin = 0;
        }
        // 右边界（不含）裁剪。
        let mut xmax = (center + support + 0.5) as i32;
        if xmax > src_n as i32 {
            xmax = src_n as i32;
        }
        // 极端情况一个点都没采到：退化成最近邻。
        if xmax <= xmin {
            xmin = center as i32;
            if xmin >= src_n as i32 {
                xmin = src_n as i32 - 1;
            }
            xmax = xmin + 1;
        }
        start[i] = xmin;
        count[i] = xmax - xmin;
        total += (xmax - xmin) as usize;
    }
    // 按总点数一次分配权重数组，避免反复扩容。
    let mut w = vec![0.0f32; total];
    // 第二遍：填三角核权重并归一化。
    let mut cursor = 0usize;
    for i in 0..dst_n {
        off[i] = cursor;
        let center = (i as f64 + 0.5) * scale;
        let mut sum = 0.0f64;
        for k in 0..count[i] as usize {
            // 采样点相对中心的位置（+0.5 对齐到像素中心）。
            let d = (start[i] as usize + k) as f64 - center + 0.5;
            let t = (d * ss).abs();
            // 三角核 f(t)=1-t，超出 1 取 0。
            let wv = if t < 1.0 { 1.0 - t } else { 0.0 };
            w[cursor + k] = wv as f32;
            sum += wv;
        }
        // 归一化，保证缩放不改变整体亮度。
        if sum <= 1e-9 {
            sum = count[i] as f64;
        }
        for k in 0..count[i] as usize {
            w[cursor + k] = (w[cursor + k] as f64 / sum) as f32;
        }
        cursor += count[i] as usize;
    }
    // 末尾偏移用于边界判断。
    off[dst_n] = cursor;
    Coeffs { start, count, off, w }
}

/// 三角滤波缩放 RGB24（先水平后垂直，水平结果先量化成 8 位，与 Pillow 一致）。
pub fn resize_rgb(src: &[u8], sw: i32, sh: i32, dw: i32, dh: i32) -> Vec<u8> {
    // 参数非法时返回空，调用方会当作“渲染失败”。
    if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 {
        return Vec::new();
    }
    let (sw, sh, dw, dh) = (sw as usize, sh as usize, dw as usize, dh as usize);
    // 尺寸完全一致时直接拷贝，省掉两趟滤波。
    if sw == dw && sh == dh {
        return src.to_vec();
    }
    // 两个方向的权重表。
    let hx = coeffs_build(sw, dw);
    let vy = coeffs_build(sh, dh);
    // 水平趟输出：dw × sh × 3。
    let mut tmp = vec![0u8; dw * sh * 3];
    for y in 0..sh {
        // 源行与目标行的字节起点。
        let srow = y * sw * 3;
        let trow = y * dw * 3;
        for x in 0..dw {
            // 单独取一条权重，避免借用检查器同时借 hx 的多个字段。
            let s0 = hx.start[x] as usize;
            let n = hx.count[x] as usize;
            let o = hx.off[x];
            // 三通道分别加权累加。
            let (mut r, mut g, mut b) = (0.0f32, 0.0f32, 0.0f32);
            for k in 0..n {
                let wt = hx.w[o + k];
                let p = srow + (s0 + k) * 3;
                r += wt * src[p] as f32;
                g += wt * src[p + 1] as f32;
                b += wt * src[p + 2] as f32;
            }
            // 四舍五入 + 裁剪后写回 8 位。
            tmp[trow + x * 3] = (r + 0.5).clamp(0.0, 255.0) as u8;
            tmp[trow + x * 3 + 1] = (g + 0.5).clamp(0.0, 255.0) as u8;
            tmp[trow + x * 3 + 2] = (b + 0.5).clamp(0.0, 255.0) as u8;
        }
    }
    // 垂直趟输出。
    let mut dst = vec![0u8; dw * dh * 3];
    for y in 0..dh {
        let s0 = vy.start[y] as usize;
        let n = vy.count[y] as usize;
        let o = vy.off[y];
        let drow = y * dw * 3;
        for x in 0..dw {
            let (mut r, mut g, mut b) = (0.0f32, 0.0f32, 0.0f32);
            for k in 0..n {
                let wt = vy.w[o + k];
                let p = (s0 + k) * dw * 3 + x * 3;
                r += wt * tmp[p] as f32;
                g += wt * tmp[p + 1] as f32;
                b += wt * tmp[p + 2] as f32;
            }
            dst[drow + x * 3] = (r + 0.5).clamp(0.0, 255.0) as u8;
            dst[drow + x * 3 + 1] = (g + 0.5).clamp(0.0, 255.0) as u8;
            dst[drow + x * 3 + 2] = (b + 0.5).clamp(0.0, 255.0) as u8;
        }
    }
    dst
}

/// 保持色相把颜色缩放到目标亮度（对应原版 Xyx::scaledColor）。
#[inline]
fn scale_color(r: f32, g: f32, b: f32, y_target: f32) -> [f32; 3] {
    // 原色的 Rec.709 亮度（0~1）。
    let y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
    // 接近纯黑时无法缩放（会除零），直接输出黑色。
    if y < 1e-6 {
        return [0.0, 0.0, 0.0];
    }
    // 三通道同乘一个系数，色相完全不变。
    let k = y_target / y;
    let (mut rr, mut gg, mut bb) = (r * k, g * k, b * k);
    // 找最大通道，超过 255 说明过曝。
    let peak = rr.max(gg).max(bb);
    if peak > 255.0 {
        // 整体压回，避免某个通道先被裁剪造成偏色。
        let kk = 255.0 / peak;
        rr *= kk;
        gg *= kk;
        bb *= kk;
    }
    // 裁剪到合法范围（负目标亮度会产生负数）。
    [rr.clamp(0.0, 255.0), gg.clamp(0.0, 255.0), bb.clamp(0.0, 255.0)]
}

/// 把“列数×行数”的小网格渲染成 (rows*8) × (cols*4) 的字符画位图。
pub fn render_grid(atlas: &Atlas, grid: &[u8], cols: i32, rows: i32, cell_w: i32, cell_h: i32, fill_bg: bool) -> Vec<u8> {
    // 参数与缓冲区长度校验，宁可返回空也不越界。
    if !atlas.is_ready() || cols <= 0 || rows <= 0 || cell_w <= 0 || cell_h <= 0 {
        return Vec::new();
    }
    let (cols, rows) = (cols as usize, rows as usize);
    let (cw, ch) = (cell_w as usize, cell_h as usize);
    if grid.len() < cols * rows * 3 {
        return Vec::new();
    }
    // 输出位图尺寸。
    let out_w = cols * cw;
    let out_h = rows * ch;
    let mut out = vec![0u8; out_w * out_h * 3];
    // 逐字符格处理。
    for cy in 0..rows {
        // 该行字符格在输出图里的起始行。
        let py0 = cy * ch;
        for cx in 0..cols {
            // 该格对应的源像素（已被缩放到一格一像素）。
            let p = (cy * cols + cx) * 3;
            let (r, g, b) = (grid[p] as f32, grid[p + 1] as f32, grid[p + 2] as f32);
            // 亮度（0~1）与整数亮度（查表用，四舍五入）。
            let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
            let l255 = (0.2126 * r + 0.7152 * g + 0.0722 * b + 0.5) as i32;
            // 查表得到本格字符。
            let gi = atlas.glyph_index(l255);
            // 前景亮度比原亮度高 0.26，让笔画从底色里“浮”出来。
            let want_fg = (luma + 0.26).min(1.0);
            let fg = scale_color(r, g, b, want_fg);
            // 背景默认纯黑。
            let mut bg = [0.0f32, 0.0f32, 0.0f32];
            if fill_bg {
                // 该字符墨量。
                let cov = atlas.coverage[gi];
                // 分母保护：墨量=1 时无法反解背景。
                let denom = (1.0 - cov).max(1e-6);
                // 反解背景亮度并裁到 0~1。
                let bg_y = ((luma - cov * want_fg) / denom).clamp(0.0, 1.0);
                // 背景色同样保持色相。
                bg = scale_color(r, g, b, bg_y);
            }
            // 用 4×8 蒙版在 bg→fg 之间线性插值，写出这一格。
            for y in 0..ch {
                // 输出图绝对行号。
                let py = py0 + y;
                // 非默认字符格高度时按比例取蒙版行。
                let my = if ch == CELL_H as usize { y } else { (y * CELL_H as usize / ch).min(CELL_H as usize - 1) };
                // 行首偏移。
                let orow = (py * out_w + cx * cw) * 3;
                for x in 0..cw {
                    // 非默认字符格宽度时按比例取蒙版列。
                    let mx = if cw == CELL_W as usize { x } else { (x * CELL_W as usize / cw).min(CELL_W as usize - 1) };
                    // alpha 蒙版值。
                    let a = atlas.alpha(gi, my, mx);
                    // 线性插值 bg + (fg-bg)*a，四舍五入后裁剪。
                    let rr = bg[0] + (fg[0] - bg[0]) * a;
                    let gg = bg[1] + (fg[1] - bg[1]) * a;
                    let bb = bg[2] + (fg[2] - bg[2]) * a;
                    let o = orow + x * 3;
                    out[o] = (rr + 0.5).clamp(0.0, 255.0) as u8;
                    out[o + 1] = (gg + 0.5).clamp(0.0, 255.0) as u8;
                    out[o + 2] = (bb + 0.5).clamp(0.0, 255.0) as u8;
                }
            }
        }
    }
    out
}

/// 任意尺寸 RGB 帧 → 字符画位图；返回 (像素, 宽, 高)，失败时宽高为 0。
pub fn render_frame(atlas: &Atlas, frame: &[u8], fw: i32, fh: i32, columns: i32, cell_w: i32, cell_h: i32, fill_bg: bool) -> (Vec<u8>, i32, i32) {
    // 空帧/参数非法直接失败。
    if !atlas.is_ready() || fw <= 0 || fh <= 0 || frame.len() < (fw as usize) * (fh as usize) * 3 {
        return (Vec::new(), 0, 0);
    }
    // 列数钳到滑块范围，防止外部传 0 或超大值吃光内存。
    let columns = columns.clamp(MIN_COLUMNS, MAX_COLUMNS);
    // 字符格尺寸兜底。
    let cw = if cell_w <= 0 { CELL_W } else { cell_w };
    let chh = if cell_h <= 0 { CELL_H } else { cell_h };
    // 计算行数。
    let rows = row_count(fw, fh, columns, cw, chh);
    if rows <= 0 {
        return (Vec::new(), 0, 0);
    }
    // 先缩到“一格一像素”，再复用网格渲染，保证颜色逻辑只有一份。
    let grid = resize_rgb(frame, fw, fh, columns, rows);
    if grid.is_empty() {
        return (Vec::new(), 0, 0);
    }
    let art = render_grid(atlas, &grid, columns, rows, cw, chh, fill_bg);
    let w = columns * cw;
    let h = rows * chh;
    (art, w, h)
}

/// 把已经是“列×行”的网格直接转成 TXT 字符画。
pub fn text_art_grid(atlas: &Atlas, grid: &[u8], cols: i32, rows: i32) -> String {
    // 尺寸校验。
    if !atlas.is_ready() || cols <= 0 || rows <= 0 {
        return String::new();
    }
    let (cols, rows) = (cols as usize, rows as usize);
    if grid.len() < cols * rows * 3 {
        return String::new();
    }
    // 预分配：每行 cols 个字符 + 1 个换行。
    let mut s = String::with_capacity(rows * (cols + 1));
    for y in 0..rows {
        for x in 0..cols {
            let p = (y * cols + x) * 3;
            // 整数亮度查表。
            let l255 = (0.2126 * grid[p] as f32 + 0.7152 * grid[p + 1] as f32 + 0.0722 * grid[p + 2] as f32 + 0.5) as i32;
            let gi = atlas.glyph_index(l255);
            // 字符都是可打印 ASCII，直接当 u8 处理。
            s.push(atlas.glyph_char(gi) as char);
        }
        // 行尾换行（统一 \n，与其它版本一致）。
        s.push('\n');
    }
    s
}

/// 任意尺寸 RGB 帧 → TXT 字符画。
pub fn text_art(atlas: &Atlas, frame: &[u8], fw: i32, fh: i32, columns: i32) -> String {
    // 空帧返回空串。
    if !atlas.is_ready() || fw <= 0 || fh <= 0 || frame.len() < (fw as usize) * (fh as usize) * 3 {
        return String::new();
    }
    // 列数钳制与渲染一致，保证 TXT 与 PNG 构图一致。
    let columns = columns.clamp(MIN_COLUMNS, MAX_COLUMNS);
    let rows = row_count(fw, fh, columns, CELL_W, CELL_H);
    if rows <= 0 {
        return String::new();
    }
    // 缩到网格后查表。
    let grid = resize_rgb(frame, fw, fh, columns, rows);
    text_art_grid(atlas, &grid, columns, rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 行数公式验证：1920×1080、300 列 → 84 行（与 SPEC 示例一致）。
    #[test]
    fn rows_formula() {
        assert_eq!(row_count(1920, 1080, 300, CELL_W, CELL_H), 84);
    }

    /// 图集首字符必须是空格。
    #[test]
    fn atlas_first_char() {
        let a = Atlas::new();
        assert!(a.is_ready());
        assert_eq!(a.first_char(), b' ');
    }
}
