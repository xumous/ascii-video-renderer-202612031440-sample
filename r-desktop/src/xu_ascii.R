# =============================================================================
# 徐某 ASCII 视频渲染器 · 渲染引擎（R + tcltk 桌面版）
# 文件：src/xu_ascii.R        作者：徐某
#
# 这是整个程序的核心：把一张 RGB 图（或 ffmpeg 解码出来的“列×行”小网格）变成
# 彩色 ASCII 字符画，算法逐字对齐原版 task6_3 的 Xyx 渲染器：
#
#   1. 亮度：luma = (0.2126R + 0.7152G + 0.0722B) / 255      （Rec.709）
#   2. 找字符：target = luma，用 256 项查找表拿到字符序号；
#      查找表本身就是“coverage ≤ target 的最后一个字符”，所以查表即可。
#   3. 前景色：wantFg = min(1, luma + 0.26)，保持色相按亮度缩放（scaleColor）；
#   4. 背景色：填充时由“平均亮度 = 墨量×前景 + (1-墨量)×背景”反解；
#      不填充时纯黑。
#   5. 每格 4×8 像素：按字符 alpha 蒙版在 bg→fg 之间线性插值。
#
# 难点/知识点：R 是解释型语言，如果按“每个像素 for 循环”写，300 列 × 84 行一帧
# 要上千万次循环，慢到没法用。所以这里全部用“数组 + 广播”的向量化写法：
#   先把每格的 fg/bg 算成 rows×cols×3 的数组，再用 (rows,cols,8,4,3) 的五维数组
#   一次性乘上蒙版，最后一次 aperm 把 (行,列,格高,格宽) 摊平成真实像素坐标。
# =============================================================================

# ---- 1. 常量：与 SPEC 完全一致的字符格与列数范围 -----------------------------
# 字符格宽 4 像素（所有语言版本共用，不能改）。
xu_cell_w <- 4L
# 字符格高 8 像素。
xu_cell_h <- 8L
# 列数下限：原版滑块最小值。
xu_min_columns <- 10L
# 列数上限：原版滑块最大值。
xu_max_columns <- 800L


# ---- 2. 版本文案（标题栏 / 关于对话框 / 状态栏共用） --------------------------
# 返回版本名，改一处即可全局生效。
xu_style_name <- function() "V6 字符视频·跨平台·R/tcltk 桌面版"
# 返回“关于”对话框里的功能说明文字。
xu_style_detail <- function() {
  # 用 paste0 拼多行字符串，注意每行末尾的 \n 是给 Tk 文本框换行用的。
  paste0(
    "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，ffplay 同步输出原视频声音。\n",
    "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n",
    "显示：字符画按原比例最大程度填满画布；列数滑块 10~800（默认 300），",
    "字符格固定 4×8 像素，画面比例不变。\n",
    "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，",
    "不可用时回退 libx264 / libx265；支持编码、封装、帧率、列数、质量、音频、背景填充。\n",
    "长视频修复：音频先补静音（-af apad）再 -shortest，由视频帧数决定结束；",
    "帧数/时长双重校验，残缺文件绝不报“已完成”，同名文件自动加 _1 绝不覆盖。\n",
    "作者：徐某"
  )
}


# ---- 3. 行数换算 -------------------------------------------------------------
# 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
# 公式：rows = round(cols * srcH * cellW / (srcW * cellH))，最少 1 行。
xu_row_count <- function(src_w, src_h, columns, cell_w = xu_cell_w, cell_h = xu_cell_h) {
  # 参数非法时返回 0，调用方据此显示“无图像”，同时避免除零崩溃。
  if (src_w <= 0 || src_h <= 0 || columns <= 0) return(0L)
  # 字符格至少 1 像素，防止外部传入 0 造成除零。
  cell_w <- max(1L, as.integer(cell_w))
  # 同上，格高也要保护。
  cell_h <- max(1L, as.integer(cell_h))
  # 浮点计算后四舍五入，用 max(1L, ...) 保证至少 1 行。
  max(1L, as.integer(round(columns * src_h * cell_w / (src_w * cell_h))))
}


# ---- 4. 颜色缩放（保持色相） -------------------------------------------------
# 输入 rgb：rows×cols×3 的数值数组（0~255）
#      y_target：目标亮度（0~1），长度/形状与 rgb 的前两维一致
# 输出：同样形状的数组，颜色被整体缩放到目标亮度，峰值超过 255 时等比压回。
xu_scale_color <- function(rgb, y_target) {
  # 先算当前亮度（0~1）：三个通道加权，与 luma 公式完全一致。
  y <- (rgb[, , 1L] * 0.2126 +
    rgb[, , 2L] * 0.7152 +
    rgb[, , 3L] * 0.0722) / 255
  # 缩放系数：亮度接近 0 的像素原本会被放大成天文数字，这里先把分母夹到 1e-6，
  # 再乘一个 0/1 掩码把它们直接压成 0（等价于原版的 if (y < 1e-6) return 黑，
  # 但避开了 ifelse 与逻辑下标赋值，速度差三倍以上）。
  dark <- (y <= 1e-6) * 1
  # 目标亮度 ÷ 当前亮度（保持色相缩放）；分母夹紧，避免除零。
  scale <- y_target / pmax(y, 1e-6) * (1 - dark)
  # 预分配输出数组，避免每通道 rbind 造成的反复拷贝。
  out <- array(0, dim = dim(rgb))
  # 三个通道乘同一个系数 → 色相不变，这是“保持色调只改明暗”的关键。
  out[, , 1L] <- rgb[, , 1L] * scale
  # 绿通道同样处理。
  out[, , 2L] <- rgb[, , 2L] * scale
  # 蓝通道同样处理。
  out[, , 3L] <- rgb[, , 3L] * scale
  # 找出每个像素三通道的最大值：某个通道先超过 255 就会偏色，必须整像素压回。
  peak <- pmax(out[, , 1L], out[, , 2L], out[, , 3L])
  # 压回系数：峰值 ≤255 时为 1，否则 255/峰值。
  # pmin(1, 255/峰值) 与 ifelse(peak > 255, 255/peak, 1) 完全等价，但只走一遍向量运算。
  k <- pmin(1, 255 / pmax(peak, 1e-6))
  # 三个通道统一乘压回系数（同样是向量化，一次性处理整帧）。
  out[, , 1L] <- out[, , 1L] * k
  # 绿通道压回。
  out[, , 2L] <- out[, , 2L] * k
  # 蓝通道压回。
  out[, , 3L] <- out[, , 3L] * k
  # 最后裁到 0~255 合法范围返回（不取整，留给最终输出统一 round）。
  pmin(255, pmax(0, out))
}


# ---- 5. 网格渲染：核心算法 ---------------------------------------------------
# 输入 grid：rows×cols×3 的数值数组（每个元素对应一个字符格的颜色）
# 输出：3 × (cols*4) × (rows*8) 的数值数组，布局是“通道优先”，与 PPM / rawvideo
#       的字节顺序完全一致（as.vector() 直接就是 RGBRGB…），便于快速写盘和显示。
xu_render_grid <- function(grid, columns, rows, cell_w = xu_cell_w, cell_h = xu_cell_h,
                           fill_background = TRUE) {
  # 取图集（进程内缓存，第一次解码后就不再重复解码）。
  at <- xu_atlas()
  # 尺寸校验：网格必须正好是 rows×cols，否则说明上游算错了，返回空数组让调用方提示。
  d <- dim(grid)
  if (is.null(d) ||
    length(d) != 3L ||
    d[1L] != rows ||
    d[2L] != columns ||
    d[3L] != 3L) {
    return(array(0, dim = c(3L, 0L, 0L)))
  }
  # 亮度矩阵 rows×cols（0~1），后续查表、算前景色都用它。
  lum <- (grid[, , 1L] * 0.2126 +
    grid[, , 2L] * 0.7152 +
    grid[, , 3L] * 0.0722) / 255
  # 整数亮度 0~255：round 后裁剪，作为查找表下标。
  l255 <- matrix(as.integer(pmin(255, pmax(0, round(lum * 255)))), nrow = rows, ncol = columns)
  # 查表拿字符序号（图集里存的是 0~94，R 下标从 1 开始，所以 +1）。
  idx <- matrix(at$lookup[l255 + 1L] + 1L, nrow = rows, ncol = columns)
  # 前景目标亮度：原版 wantFg = min(1, t + 0.26)，让笔画比底色亮一点，字更清楚。
  want_fg <- pmin(1, lum + 0.26)
  # 前景色：保持色相缩放到 want_fg。
  fg <- xu_scale_color(grid, want_fg)
  # 背景数组先准备好：不填充时全黑，形状与 fg 一致方便后面统一运算。
  if (isTRUE(fill_background)) {
    # 该格字符的墨量（0~1），从图集里按字符序号取。
    cov <- at$coverage[idx]
    # 由“平均亮度 = 墨量×前景亮度 + (1-墨量)×背景亮度”反解背景亮度。
    bg_y <- (lum - cov * want_fg) / pmax(1e-6, 1 - cov)
    # 裁到 0~1，避免出现负色/过曝。
    bg_y <- pmin(1, pmax(0, bg_y))
    # 背景色同样保持色相。
    bg <- xu_scale_color(grid, bg_y)
  } else {
    # 纯黑背景：直接生成同形状的 0 数组。
    bg <- array(0, dim = d)
  }
  # 前景与背景的差值：最终像素 = bg + (fg-bg) * alpha，差值只算一次省一半乘法。
  diff <- fg - bg
  # 格子总数 N：把二维网格摊平成一维，便于和 32 个像素蒙版做矩阵乘法式广播。
  n_cell <- rows * columns
  # bg 摊平成 N×3（R 列优先，行的方向变化最快，与 grid 的存储顺序一致）。
  bgv <- matrix(bg, nrow = n_cell)
  # diff 同样摊平成 N×3。
  dfv <- matrix(diff, nrow = n_cell)
  # 每个格子的字符序号摊平成长度 N 的向量（列优先，顺序与 bgv 的行一一对应）。
  iv <- as.vector(idx)
  # 取出每格 32 个像素的 alpha：at$masks32 是 32×95，取列后转置成 N×32。
  aa <- t(at$masks32[, iv])
  # 结果数组：N 个格子 × 32 个像素 × 3 个通道。
  out3 <- array(0, dim = c(n_cell, cell_w * cell_h, 3L))
  # 逐通道计算：bgv[,ch] 是长度 N 的向量，R 会按列循环补齐，正好每个格子的
  # 32 个像素共用同一个背景值，这就是 R 广播（recycling）的用法。
  out3[, , 1L] <- bgv[, 1L] + aa * dfv[, 1L]
  # 绿通道：同样的广播方式。
  out3[, , 2L] <- bgv[, 2L] + aa * dfv[, 2L]
  # 蓝通道：同样的广播方式。
  out3[, , 3L] <- bgv[, 3L] + aa * dfv[, 3L]
  # 把 (格子, 像素序号, 通道) 还原成 (行, 列, 格高, 格宽, 通道)：
  # 像素序号 k = cy + 8*(cx-1)，所以直接 dim 赋值即可对上。
  out5 <- array(out3, dim = c(rows, columns, cell_h, cell_w, 3L))
  # 关键一步（R 与 Python 最大的坑）：R 的数组是列优先（第 1 维变化最快），
  # numpy 是行优先（最后一维变化最快）。Python 版里 transpose(0,2,1,3,4) 之后
  # reshape 出来的像素顺序是“通道最快 → 格内列 → 字符列 → 格内行 → 字符行”，
  # 在 R 里必须把维度顺序整成 (通道, 格宽, 字符列, 格高, 字符行) 才能得到同样的
  # 字节序列。这一步同时把“图像行/图像列”直接排好了，后面写 PPM / rawvideo
  # 只要 as.vector() 就是正确的 RGBRGB… 顺序，不需要再做第二次 aperm。
  out5 <- aperm(out5, c(5L, 4L, 2L, 3L, 1L))
  # 摊平成 (通道, 图像宽, 图像高)：宽 = 列数 × 格宽，高 = 行数 × 格高。
  dim(out5) <- c(3L, columns * cell_w, rows * cell_h)
  # 注意：这里不再做 round/clip。原因是 fg/bg 都已经被裁到 0~255，
  # 而每个像素只是 bg 与 fg 的线性插值（权重是 0~1 的 alpha），结果必然落在
  # 0~255 区间内；取整和转字节交给 xu_image_to_raw()/PPM 写出时一次性完成，
  # 这样每帧能省掉 4 次 240 万元素的临时数组（实测快 3 倍）。
  out5
}


# ---- 6. 双线性缩放（R 侧兜底） ----------------------------------------------
# 从 ffmpeg 取帧时已经按“列×行”缩放过，正常用不到本函数；
# 但 --render、自检、以及用户直接给一张图时，需要 R 自己缩到网格尺寸。
# 双线性 = 取周围 4 个像素按距离加权，比最近邻平滑，和 Qt 的 SmoothTransformation 同类。
xu_resize_bilinear <- function(img, new_w, new_h) {
  # 源图尺寸。
  src_h <- dim(img)[1L]
  # 源图宽度。
  src_w <- dim(img)[2L]
  # 尺寸完全一致就不用缩放，省一次拷贝。
  if (src_w == new_w && src_h == new_h) return(img)
  # 源尺寸非法时返回空数组，由调用方提示“无法渲染”。
  if (src_w <= 0 ||
    src_h <= 0 ||
    new_w <= 0 ||
    new_h <= 0) return(array(0, dim = c(0L, 0L, 3L)))
  # 目标像素中心映射回源坐标：+0.5 对齐像素中心，避免整体偏移半个像素。
  xs <- (seq_len(new_w) - 0.5) * src_w / new_w - 0.5
  # 纵向同理。
  ys <- (seq_len(new_h) - 0.5) * src_h / new_h - 0.5
  # 左/上邻居的整数坐标。
  x0 <- floor(xs)
  # 上邻居。
  y0 <- floor(ys)
  # 小数部分就是插值权重 fx。
  fx <- xs - x0
  # 纵向插值权重 fy。
  fy <- ys - y0
  # 裁剪到 [0, w-1]，防止边界处越界。
  x0 <- pmin(pmax(x0, 0), src_w - 1)
  # 右邻居坐标（边界时夹到最后一列）。
  x1 <- pmin(x0 + 1, src_w - 1)
  # 上邻居裁剪。
  y0 <- pmin(pmax(y0, 0), src_h - 1)
  # 下邻居坐标（边界时夹到最后一行）。
  y1 <- pmin(y0 + 1, src_h - 1)
  # 生成采样索引：用 expand.grid 形式先得到 new_h×new_w 的坐标矩阵。
  xi0 <- rep(x0 + 1, each = new_h)
  # 右列索引重复 new_h 次，与 xi0 对齐。
  xi1 <- rep(x1 + 1, each = new_h)
  # 上行索引按行循环 new_w 次。
  yi0 <- rep(y0 + 1, times = new_w)
  # 下行索引同理。
  yi1 <- rep(y1 + 1, times = new_w)
  # 权重按列展开：同一列里每一行的 fx 相同。
  wx <- rep(fx, each = new_h)
  # 纵向权重按行展开：同一行里每一列的 fy 相同。
  wy <- rep(fy, times = new_w)
  # 预分配输出数组。
  out <- array(0, dim = c(new_h, new_w, 3L))
  # 三个通道分别插值（通道之间互不影响，所以可以写成一个循环）。
  for (ch in 1:3) {
    # 取出当前通道的二维矩阵，后面用 cbind 索引取值。
    plane <- img[, , ch]
    # 四个角像素：用两列索引矩阵一次性取 N 个值（避免 for 循环）。
    p00 <- plane[cbind(yi0, xi0)]
    # 右上角像素。
    p10 <- plane[cbind(yi0, xi1)]
    # 左下角像素。
    p01 <- plane[cbind(yi1, xi0)]
    # 右下角像素。
    p11 <- plane[cbind(yi1, xi1)]
    # 先横向插值再纵向插值：等价于标准双线性公式。
    v <- (p00 * (1 - wx) + p10 * wx) * (1 - wy) + (p01 * (1 - wx) + p11 * wx) * wy
    # 填回输出数组（按列优先顺序，正好与 new_h×new_w 的形状对应）。
    out[, , ch] <- v
  }
  # 返回插值结果。
  out
}


# ---- 7. 整帧渲染（任意尺寸输入） ---------------------------------------------
# 输入 rgb：H×W×3 的数值数组；columns：字符列数；fill：是否填充背景
xu_render_frame <- function(rgb, columns, fill_background = TRUE) {
  # 空帧直接返回空数组，调用方据此保持界面不变。
  if (is.null(rgb) ||
    length(rgb) == 0L ||
    dim(rgb)[1L] <= 0L) return(array(0, dim = c(3L, 0L, 0L)))
  # 列数限制在合法范围内，防止外部传 0 或超大值把内存吃光。
  columns <- as.integer(max(xu_min_columns, min(xu_max_columns, as.integer(columns))))
  # 源帧高宽。
  src_h <- dim(rgb)[1L]
  # 源帧宽度。
  src_w <- dim(rgb)[2L]
  # 按比例算字符行数。
  rows <- xu_row_count(src_w, src_h, columns)
  # 行数非法说明源图尺寸坏了，返回空。
  if (rows <= 0L) return(array(0, dim = c(3L, 0L, 0L)))
  # 先把原帧平滑缩到“一格一像素”的小网格，再复用网格渲染，避免两套颜色逻辑。
  small <- xu_resize_bilinear(rgb, columns, rows)
  # 网格渲染出最终字符画。
  xu_render_grid(small, columns, rows, xu_cell_w, xu_cell_h, fill_background)
}


# ---- 8. 文本字符画（TXT 导出） ----------------------------------------------
# 把已经是 rows×cols 的网格直接转成字符矩阵（每格一个 ASCII 字符）。
xu_text_art_grid <- function(grid, columns, rows) {
  # 取图集。
  at <- xu_atlas()
  # 尺寸校验：上游必须给出准确列行数，否则返回空串。
  d <- dim(grid)
  if (is.null(d) ||
    length(d) != 3L ||
    d[1L] != rows ||
    d[2L] != columns) return("")
  # 亮度矩阵（0~1）。
  lum <- (grid[, , 1L] * 0.2126 +
    grid[, , 2L] * 0.7152 +
    grid[, , 3L] * 0.0722) / 255
  # 整数亮度作为查找表下标。
  l255 <- matrix(as.integer(pmin(255, pmax(0, round(lum * 255)))), nrow = rows, ncol = columns)
  # 查表得到 1..95 的字符序号。
  idx <- matrix(at$lookup[l255 + 1L] + 1L, nrow = rows, ncol = columns)
  # 用图集的字符表按序号取值：先摊平成一维向量，再按行重组。
  chars <- at$order[idx]
  # 每行拼成一个字符串：matrix 列优先，所以先转置再按行 paste。
  lines <- apply(matrix(chars, nrow = rows, ncol = columns), 1L, paste0, collapse = "")
  # 每行末尾加换行符，方便直接写文件。
  paste0(paste(lines, collapse = "\n"), "\n")
}


# 任意尺寸图像 → TXT 字符画（先缩放成网格再取字符）。
xu_text_art <- function(rgb, columns) {
  # 空帧返回空串。
  if (is.null(rgb) ||
    length(rgb) == 0L ||
    dim(rgb)[1L] <= 0L) return("")
  # 列数限制与渲染一致，保证 TXT 和 PNG 构图完全一致。
  columns <- as.integer(max(xu_min_columns, min(xu_max_columns, as.integer(columns))))
  # 源尺寸。
  src_h <- dim(rgb)[1L]
  # 源宽度。
  src_w <- dim(rgb)[2L]
  # 字符行数。
  rows <- xu_row_count(src_w, src_h, columns)
  # 行数非法直接返回空串。
  if (rows <= 0L) return("")
  # 缩到网格尺寸后复用网格版函数。
  xu_text_art_grid(xu_resize_bilinear(rgb, columns, rows), columns, rows)
}


# ---- 9. 图片字节输出：PPM（无损、无依赖，见 Tk/ffmpeg 都能吃） ----------------
# 把 H×W×3 的图像写成 P6 二进制 PPM。
# 为什么用 PPM：R 的 png() 设备要经过图形设备、慢且依赖字体；PPM 只要按字节
# 拼一个头 + 像素，几毫秒就能写完，Tk 8.6 能直接读，ffmpeg 也能直接转 PNG。
xu_ppm_write <- function(img, path) {
  # 空图不写，避免生成 0 字节文件。
  if (is.null(img) || dim(img)[2L] <= 0L) return(FALSE)
  # 渲染结果布局是 (通道, 宽, 高)，所以第 3 维是图像高度。
  h <- dim(img)[3L]
  # 第 2 维是图像宽度。
  w <- dim(img)[2L]
  # 因为渲染输出已经是“通道最快、列次之、行最后”的布局，as.vector 后
  # 直接就是 PPM 需要的逐像素 RGB 排列，不用再 aperm。
  # 数值已保证在 0~255，所以只需四舍五入，不用再做 min/max 裁剪。
  bytes <- as.raw(round(as.vector(img)))
  # 打开二进制文件连接（"wb" 表示写二进制，Windows 下不会把 \n 转成 \r\n）。
  con <- file(path, open = "wb")
  # 写入 P6 文件头：魔数 + 宽 + 高 + 最大值 255，末尾必须有一个空格/换行分隔。
  writeBin(charToRaw(sprintf("P6\n%d %d\n255\n", w, h)), con)
  # 写入像素数据。
  writeBin(bytes, con)
  # 关闭连接（同时把缓冲刷到磁盘）。
  close(con)
  # 返回成功。
  TRUE
}


# ---- 10. PNG 保存 -------------------------------------------------------------
# 优先 PPM → ffmpeg 转 PNG（快、无损、不依赖图形设备）；ffmpeg 不可用时退回
# R 原生 png() 设备（as.raster + rasterImage），保证任何环境都能出图。
xu_save_png <- function(img, path, ffmpeg = NULL) {
  # 空图不保存。
  if (is.null(img) || dim(img)[2L] <= 0L) return(FALSE)
  # 先写一个临时 PPM，扩展名用 .ppm 便于 ffmpeg 识别。
  ppm <- tempfile(fileext = ".ppm")
  # 写 PPM 失败就直接返回失败。
  if (!xu_ppm_write(img, ppm)) return(FALSE)
  # 有 ffmpeg 时走 ffmpeg 转码，这条路径最快也最稳。
  if (!is.null(ffmpeg) &&
    nzchar(ffmpeg) &&
    file.exists(ffmpeg)) {
    # stderr 丢到空设备：ffmpeg 只写一行统计信息，不需要看。
    st <- suppressWarnings(system2(ffmpeg, c("-hide_banner", "-nostdin", "-y", "-loglevel", "error",
                                             "-i", ppm, "-frames:v", "1", path),
                                   stdout = FALSE, stderr = FALSE))
    # 删除临时 PPM，避免 temp 目录堆积。
    unlink(ppm)
    # 退出码 0 且文件存在才算成功。
    if (identical(as.integer(st), 0L) && file.exists(path)) return(TRUE)
  } else {
    # 没有 ffmpeg：先删掉临时文件，后面用 R 设备重画。
    unlink(ppm)
  }
  # 兜底路径：用 R 原生 png() 设备绘制位图。
  # 渲染结果是 (通道, 宽, 高)，这里先 aperm 成 R 图形设备需要的 (高, 宽, 通道)。
  img <- aperm(img, c(3L, 2L, 1L))
  # 图像高度。
  h <- dim(img)[1L]
  # 图像宽度。
  w <- dim(img)[2L]
  # 把 0~255 的整数组成 "#RRGGBB" 字符串，做成 R 的栅格图对象。
  hex <- sprintf("#%02X%02X%02X", as.integer(round(img[, , 1L])), as.integer(round(img[, , 2L])),
                 as.integer(round(img[, , 3L])))
  # as.raster 需要 nrow×ncol 的字符矩阵。
  ras <- as.raster(matrix(hex, nrow = h, ncol = w))
  # 打开 PNG 设备：type="cairo" 在 Windows 的 R 里通常可用，不行就自动退回默认。
  ok <- tryCatch({
    # png() 的宽高单位是像素。
    grDevices::png(path, width = w, height = h)
    # 设置无页边距的绘图区，否则图片四周会有白边。
    graphics::par(mar = c(0, 0, 0, 0))
    # 起一张空图（不画坐标轴）。
    graphics::plot.new()
    # 把栅格图铺满整个绘图区，interpolate=FALSE 保证像素不被平滑糊掉。
    graphics::rasterImage(ras, 0, 0, 1, 1, interpolate = FALSE)
    # 关闭设备才会真正写盘。
    grDevices::dev.off()
    # 走到这里说明成功。
    TRUE
  }, error = function(e) {
    # 出错时也要关设备，否则设备会一直挂着。
    try(grDevices::dev.off(), silent = TRUE)
    # 返回失败。
    FALSE
  })
  # 返回兜底结果。
  isTRUE(ok) && file.exists(path)
}
