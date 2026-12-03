# =============================================================================
# 徐某 ASCII 视频渲染器 · 图集模块（R + tcltk 桌面版）
# 文件：src/xu_atlas.R        作者：徐某
#
# 这个文件只做一件事：把 shared/atlas_base64.txt 里那份“跨语言共用图集”解码成
# R 里好用的结构（95 个字符的 4×8 alpha 蒙版、字符顺序、256 项亮度查找表）。
#
# 为什么要内嵌 base64 而不是读外部文件：
#   1. 单文件 exe 解压后目录里少一个依赖，程序不会因为“少了一个 bin 文件”而渲染错乱；
#   2. SPEC 要求所有语言版本内嵌同一份数据，写死在源码里最不容易被误改；
#   3. base R 没有 base64 解码函数（base64enc 是第三方包，我们不允许依赖外部包），
#      所以下面自己写了一个纯 R 的解码器 —— 只用 base 包，零安装。
#
# 图集布局（3391 字节，与 shared/ascii_atlas.json 完全一致）：
#   [1 .. 3040]  95 个字符 × 8 行 × 4 列 的 alpha 蒙版字节（0~255）
#   [3041 .. 3135] 95 个字符的排序结果（ASCII 序号，从“最淡”到“最浓”）
#   [3136 .. 3391] 256 字节亮度查找表（下标=亮度 0~255，值=字符序号 0~94）
# =============================================================================

# ---- 1. 内嵌的图集数据（base64 文本，按 96 字符分行书写，便于人工核对） ----
# 这些字符串会被 paste0 拼成一整条 base64 文本再解码，分行只是为了源码可读。
# 数据来源：shared/atlas_base64.txt（构建时由 gen_atlas.py 生成，所有人共用）。
xu_atlas_b64_chunks <- c(
  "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",
  "O5WcjfS8lLr/TQAAx//OWQdYzf8AAAPu177Z7YWZfSage8ii/9F5/f05AK7/JgC0/2Jj//vazW3/LwAAtiQCBrYmAAL/KAoA",
  "87Txyv+7SfH/MACo/CIAwf+GjfyLwLVKADmMnIHwoZP/SgAA+MHXqPl6Te3/EQCy1s+k9RR+kjckiIon67O97d0AAOj/X1bo",
  "lNe87gAALv+9w/immY1JAFxtajH/oL7z/QAE//+iusL7r/9j/AaF+v8nGf1bEABGKpKcWOype/PkABHoqE7v1+nvSXP/JgDH",
  "3Lmx7BuHjCRSZW1t9965u/lfAADs27y+8qxmafllAAD0897gUmJmZxxIBVZlvxP56PPb/LOOX9vYvanq763M1ukhkIxWDz8t",
  "XG1tQf+er/z7AAD1/8Lf3f5+euX6BQDQ/8LN7VtrXR0+mJxp8o1y+P87Au6I//2turOw5/8AANnwtaLvMIyRO4fCphf1SduY",
  "5CPkder/fArN6XujVBTy+Nhp2P+XxXRhSLH0te+s0o/5k5cAtf/vggCaxfYqtmXc7/r0wDjWLgBfzsy2/0pC//dKSv/ctK5W",
  "9IJjOOm6s/PyIhXPptLOnSBgLictXzp+LF4iPTs+ITwrKltcXXwvfXIoKXt3dm1UP2M3dUxZV3huTVVqdGZzQ29IaTF6ZWFs",
  "Vkl5SkZQJURPTlozaFhkUTJxQUdrNEtANVNwYjY5UjBFI0I4JiRnAAAAAAAAAAAAAAAAAAAAAAAAAAEBAQEBAQEBAgICAgQE",
  "BAUFBQUFBQUFBQUFBQYHCAgICAkJCQkJCQoKCgoKCgoKCwsLCwsLDAwNDg8QEBAQEBUVFhYWFhgYGRoaHB0eHh8gICAhISIl",
  "JSYoKSssLS4xMjI1NTY4Ojs7PT9AQEBBREVHSUpLTk5OT1BTVFRVVVVVV1lZWVlZWVlZWVpbW1xcXV1dXl5eXl5eXl5eXl5e",
  "Xl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5e",
  "Xl5eXl5eXg==",
  ""                                                                          # 末尾补一个空串，防止拼接时出现 NA
)

# ---- 2. 图集常量 -------------------------------------------------------------
# 字符格宽 4 像素：与原版 task6_3 的 4×8 字符格完全一致，改了这个数所有版本就对不上了。
xu_glyph_cell_w <- 4L
# 字符格高 8 像素。
xu_glyph_cell_h <- 8L
# 可打印 ASCII 32~126 共 95 个字符。
xu_glyph_count <- 95L
# 一个字符的蒙版字节数 = 4×8 = 32，用于切分 blob。
xu_glyph_bytes <- xu_glyph_cell_w * xu_glyph_cell_h


# ---- 3. 纯 R 的 base64 解码器 -------------------------------------------------
# 参数 txt：任意长度的 base64 文本（允许换行/空格，会被忽略）
# 返回：raw 向量（原始字节）。解码失败会 stop()，因为图集坏了程序没法工作。
xu_base64_decode <- function(txt) {
  # 把向量拼成一整串：调用方可能传的是分行后的字符向量。
  s <- paste0(txt, collapse = "")
  # 去掉换行、空格等所有非 base64 字符（gsub 用正则，速度足够快）。
  s <- gsub("[^A-Za-z0-9+/=]", "", s)
  # 空串直接返回空 raw，避免后面 matrix() 报错。
  if (nchar(s) == 0L) return(raw(0))
  # 长度不足 4 的倍数时用 '=' 补齐：base64 规定每 4 个字符一组。
  pad <- (4L - nchar(s) %% 4L) %% 4L
  # strrep 重复 '=' 生成补齐串。
  if (pad > 0L) s <- paste0(s, strrep("=", pad))
  # 逐字符切开：R 的 substr 逐位取也可以，但 strsplit 一次搞定更快。
  chars <- strsplit(s, "", fixed = TRUE)[[1]]
  # base64 字母表：A-Z(0..25) a-z(26..51) 0-9(52..61) + (62) / (63)。
  alphabet <- c(LETTERS, letters, as.character(0:9), "+", "/")
  # match 得到 1..64 的位置，减 1 变成 0..63 的 6 位值；'=' 匹配不到得到 NA。
  vals <- match(chars, alphabet) - 1L
  # 把 NA（来自 '='）先当 0，最后按填充个数裁掉多余字节即可。
  vals[is.na(vals)] <- 0L
  # 每 4 个 6 位值一组：matrix(..., nrow=4) 是列优先填充，正好一组一列。
  m <- matrix(vals, nrow = 4L)
  # 第 1 个字节 = 第 1 个值的高 6 位 + 第 2 个值的高 2 位。
  b1 <- m[1L,] * 4L + (m[2L,] %/% 16L)
  # 第 2 个字节 = 第 2 个值的低 4 位 + 第 3 个值的高 4 位。
  b2 <- (m[2L,] %% 16L) * 16L + (m[3L,] %/% 4L)
  # 第 3 个字节 = 第 3 个值的低 2 位 + 第 4 个值的全部 6 位。
  b3 <- (m[3L,] %% 4L) * 64L + m[4L,]
  # rbind 成 3 行后 as.vector 是列优先，正好还原 b1,b2,b3 的字节顺序。
  bytes <- as.vector(rbind(b1, b2, b3))
  # 统计尾部填充符 '=' 的个数，1 个 '=' 少 1 字节，2 个 '=' 少 2 字节。
  pad_n <- attr(regexpr("=+$", s), "match.length")
  # regexpr 不匹配时返回 -1，这里统一成 0。
  if (pad_n < 0L) pad_n <- 0L
  # 按填充个数裁掉尾部多余字节，并转成 raw。
  as.raw(head(as.integer(bytes), length(bytes) - pad_n))
}


# ---- 4. 图集加载（进程内只做一次，缓存起来） ----------------------------------
# 用环境当缓存容器：R 的 <<- 赋值需要一个可变对象，environment 最合适。
xu_atlas_cache <- new.env(parent = emptyenv())

# 返回图集列表，字段：
#   masks    4×8×95 的 numeric 数组（已除以 255），索引顺序 masks[列, 行, 字符]
#   masks32  32×95 的 matrix，行序 k = 行 + 8*(列-1)，便于向量化拼图
#   order    95 个字符的字符向量（渲染时按序号取字）
#   lookup   256 个整数（0..94，1 基使用时 +1）
#   coverage 95 个字符的墨量（0~1），用于反推背景亮度
xu_atlas <- function() {
  # 已经加载过就直接返回缓存，避免每帧重复解码 3KB blob。
  if (!is.null(xu_atlas_cache$data)) return(xu_atlas_cache$data)
  # 拼接 + 解码成 3391 字节原始数据。
  blob <- xu_base64_decode(xu_atlas_b64_chunks)
  # 长度校验：少于 3391 说明数据被截断，直接报错，不带着坏数据继续跑。
  if (length(blob) < 3391L) {
    stop("图集数据不完整：期望 3391 字节，实际 ", length(blob), " 字节")
  }
  # 前 3040 字节是蒙版；as.integer 把 raw 转成 0..255 的整数向量。
  mask_bytes <- as.integer(blob[1:(xu_glyph_count * xu_glyph_bytes)])
  # 重排成 4×8×95：R 是列优先存储，第 1 维（列）变化最快，正好对应 blob 的
  # 每字符 8 行 × 4 列的字节顺序（行内先 4 列），所以直接 dim 赋值即可。
  masks <- array(mask_bytes / 255, dim = c(xu_glyph_cell_w, xu_glyph_cell_h, xu_glyph_count))
  # 中间 95 字节是字符顺序，rawToChar 转字符串后再逐字符切开。
  order_chars <- strsplit(
    rawToChar(blob[(xu_glyph_count * xu_glyph_bytes + 1L):(xu_glyph_count * xu_glyph_bytes + xu_glyph_count)]),
    "", fixed = TRUE)[[1]]
  # 最后 256 字节是查找表，值域 0..94。
  lookup <- as.integer(blob[(xu_glyph_count * xu_glyph_bytes +
    xu_glyph_count +
    1L):length(blob)])
  # 每个字符的墨量：32 个蒙版字节的平均值 ÷ 255，等价于 Python 的 _MASKS.mean(axis=(1,2))。
  coverage <- apply(masks, 3L, mean)
  # 把 masks 从 [列,行,字符] 重排成 32×95 的矩阵，行序 = 行 + 8*(列-1)，
  # 这个顺序与 render 里 aperm 的维度顺序对应，向量化路径要用。
  masks32 <- matrix(0, nrow = 32L, ncol = xu_glyph_count)
  # 双重循环只有 32 次，执行一次就缓存，开销可以忽略。
  for (cx in 0:3) for (cy in 0:7) {
    # 行号 k：cy 变化最快，所以 k = cy + 8*cx（cx 从 0 开始）。
    k <- cy + 8L * cx
    # 取所有字符在 (cx,cy) 这个像素上的 alpha 值。
    masks32[k + 1L,] <- masks[cx + 1L, cy + 1L,]
  }
  # 组装结果列表。
  data <- list(masks = masks, masks32 = masks32, order = order_chars,
               lookup = lookup, coverage = coverage, bytes = length(blob))
  # 存入缓存环境，后续调用直接命中。
  xu_atlas_cache$data <- data
  # 返回给调用方。
  data
}
