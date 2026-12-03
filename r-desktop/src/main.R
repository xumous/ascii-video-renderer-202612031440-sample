# =============================================================================
# 徐某 ASCII 视频渲染器 · 入口与命令行（R + tcltk 桌面版）
# 文件：src/main.R            作者：徐某
#
# 运行方式：
#   Rscript src/main.R                                  打开图形界面
#   Rscript src/main.R --selftest                       自检（含长视频修复验证）
#   Rscript src/main.R --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
#   Rscript src/main.R --export-text <图片> <输出txt> [列数]
#   Rscript src/main.R --probe <视频>
#   Rscript src/main.R --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf]
#                                      [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
#   Rscript src/main.R --ui-snapshot <图片> <输出png> [列数]
#
# 这个文件只做三件事：
#   1. 找到自己所在的 src/ 目录，把四个模块 source 进来（用 UTF-8 读取，中文注释不乱码）；
#   2. 用 commandArgs(trailingOnly=TRUE) 解析命令行，分发到对应功能；
#   3. --selftest 做全链路自检：图集、渲染、TXT、错误路径，以及“4 秒视频 + 1 秒音频”
#      的导出验证（证明 -af apad + -shortest 真的按视频长度收尾）和同名不覆盖验证。
# =============================================================================

# ---- 1. 定位脚本目录 ---------------------------------------------------------
# Rscript 运行时 commandArgs(FALSE) 里会有 --file=... 这一项，取它的目录就是 src/。
xu_script_dir <- function() {
  # 完整命令行参数（不含 trailingOnly 过滤）。
  a <- commandArgs(FALSE)
  # 找出 --file= 开头的那一项。
  f <- grep("^--file=", a, value = TRUE)
  # 找到就规范化成绝对路径再取目录。
  if (length(f) > 0L) return(dirname(normalizePath(sub("^--file=", "", f[1L]), winslash = "\\", mustWork = FALSE)))
  # 交互式 source 时的兜底：当前工作目录。
  getwd()
}

# ---- 2. 加载模块 -------------------------------------------------------------
# 脚本目录。
xu_src <- xu_script_dir()
# 程序根目录 = src 的上一级；ffmpeg 定位、打包等都以它为基准。
xu_root <- dirname(xu_src)
# 写进全局 options，xu_ffmpeg.R 里的 xu_base_dir() 会读它。
options(xu.base_dir = xu_root)
# 依赖顺序：图集 → 渲染 → ffmpeg → 界面（界面最后加载，避免无显示环境下也初始化 Tk）。
for (f in c("xu_atlas.R", "xu_ascii.R", "xu_ffmpeg.R", "xu_app.R")) {
  # 用 UTF-8 显式读取：Windows 上即使系统代码页不是 UTF-8，中文注释和字符串也不会乱码。
  source(file.path(xu_src, f), encoding = "UTF-8")
}

# ---- 3. 小工具 ---------------------------------------------------------------
# 取命令行数组的第 i 个参数，缺省时返回默认值（R 没有 ?? 运算符，自己写一个）。
xu_arg <- function(argv, i, default = "") {
  # 长度够且非空就用真实参数。
  if (length(argv) >= i && nzchar(argv[i])) argv[i] else default
}

# 把 "0"/"1" 这类字符串转成逻辑值（缺省时用 default）。
xu_arg_bool <- function(argv, i, default = FALSE) {
  # 参数不存在就用默认值。
  if (length(argv) < i || !nzchar(argv[i])) return(default)
  # 兼容 1/0、true/false、yes/no。
  v <- tolower(trimws(argv[i]))
  # 判定为真的一组写法。
  v %in% c("1", "true", "yes", "on")
}

# 把字符串转成整数并夹在 [lo, hi] 区间内（列数/帧率/质量都用它）。
xu_arg_int <- function(argv, i, default, lo, hi) {
  # 参数缺失或不是数字时用默认值。
  v <- suppressWarnings(as.integer(xu_arg(argv, i, as.character(default))))
  # 解析失败（NA）也用默认值。
  if (length(v) != 1L || is.na(v)) v <- as.integer(default)
  # 夹到合法区间。
  as.integer(max(lo, min(hi, v)))
}

# 打印一行带前缀的信息（命令行模式下用）。
xu_say <- function(...) {
  # paste0 拼成一行，立即刷到 stdout（Rscript 默认行缓冲，加 flush 更保险）。
  cat(paste0(..., "\n"))
  # 有些终端只在 flush 后才显示。
  flush.console()
}

# 构造一张“渐变 + 彩色”的测试图（自检用，不依赖任何图片文件）。
xu_make_test_image <- function(w = 320L, h = 180L) {
  # 横向渐变 0~255（每个像素的红色分量）。
  xs <- seq(0, 255, length.out = w)
  # 纵向渐变（绿色分量），让每个角落颜色都不同。
  ys <- seq(0, 255, length.out = h)
  # 预分配三维数组。
  img <- array(0, dim = c(h, w, 3L))
  # 红色：横向线性渐变（用 rep 生成 h×w 的矩阵）。
  img[, , 1L] <- matrix(rep(xs, each = h), nrow = h, ncol = w)
  # 绿色：纵向线性渐变。
  img[, , 2L] <- matrix(rep(ys, times = w), nrow = h, ncol = w)
  # 蓝色：对角线渐变（横向+纵向取平均），保证画面有亮有暗。
  img[, , 3L] <- (img[, , 1L] + img[, , 2L]) / 2
  # 返回测试图。
  img
}

# ---- 4. --render / --ui-snapshot：图片 → 字符画 PNG --------------------------
xu_cli_render <- function(argv, snapshot = FALSE) {
  # 输入图片路径。
  img_path <- xu_arg(argv, 2L)
  # 输出 PNG 路径。
  out_path <- xu_arg(argv, 3L)
  # 列数（10~800，默认 300）。
  columns <- xu_arg_int(argv, 4L, 300L, xu_min_columns, xu_max_columns)
  # 字符格宽（默认 4）。
  cell_w <- xu_arg_int(argv, 5L, xu_cell_w, 1L, 32L)
  # 字符格高（默认 8）。
  cell_h <- xu_arg_int(argv, 6L, xu_cell_h, 1L, 64L)
  # 背景填充开关（默认开）。
  fill <- if (length(argv) >= 7L) xu_arg_bool(argv, 7L, TRUE) else TRUE
  # 参数缺失直接报错并给出用法。
  if (!nzchar(img_path) || !nzchar(out_path)) {
    xu_say("用法：--render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]")
    return(2L)
  }
  # 文件必须存在。
  if (!file.exists(img_path)) {
    xu_say("图片不存在：", img_path)
    return(2L)
  }
  # 定位 ffmpeg（解码图片、写 PNG 都靠它）。
  ffmpeg <- xu_find_ffmpeg()
  # 探测源图尺寸（ffprobe 对静态图片同样能给出宽高）。
  info <- xu_probe(img_path)
  # 尺寸拿不到就用 ffmpeg 兜底也不行，直接报错。
  if (info$width <= 0L || info$height <= 0L) {
    xu_say("无法读取图片信息：", info$error)
    return(3L)
  }
  # 按比例算字符行数。
  rows <- xu_row_count(info$width, info$height, columns, cell_w, cell_h)
  # 让 ffmpeg 直接把图片缩到“列×行”（lanczos 平滑采样）。
  grid <- xu_load_media_grid(img_path, columns, rows)
  # 解码失败就没有后续。
  if (is.null(grid)) {
    xu_say("ffmpeg 解码图片失败：", img_path)
    return(3L)
  }
  # 渲染成字符画。
  art <- xu_render_grid(grid, columns, rows, cell_w, cell_h, fill)
  # 输出尺寸校验（布局是 通道×宽×高，第 3 维就是图像高度）。
  if (dim(art)[3L] <= 0L) {
    xu_say("渲染结果为空")
    return(4L)
  }
  # 写 PNG。
  ok <- xu_save_png(art, out_path, ffmpeg)
  # 落盘失败要明确报出来。
  if (!isTRUE(ok)) {
    xu_say("保存 PNG 失败：", out_path)
    return(5L)
  }
  # 打印结果信息（供自动化脚本解析）。
  xu_say(sprintf("%s：%s  %d 列 × %d 行  输出 %d×%d  填充=%s",
                 if (isTRUE(snapshot)) "界面快照" else "渲染完成", out_path,
                 columns, rows, dim(art)[2L], dim(art)[3L],
                 if (isTRUE(fill)) "开" else "关"))
  # 成功。
  0L
}

# ---- 5. --export-text：图片 → TXT 字符画 -------------------------------------
xu_cli_export_text <- function(argv) {
  # 输入图片。
  img_path <- xu_arg(argv, 2L)
  # 输出文本。
  out_path <- xu_arg(argv, 3L)
  # 列数。
  columns <- xu_arg_int(argv, 4L, 300L, xu_min_columns, xu_max_columns)
  # 参数检查。
  if (!nzchar(img_path) || !nzchar(out_path)) {
    xu_say("用法：--export-text <图片> <输出txt> [列数]")
    return(2L)
  }
  # 文件必须存在。
  if (!file.exists(img_path)) {
    xu_say("图片不存在：", img_path)
    return(2L)
  }
  # 探测尺寸。
  info <- xu_probe(img_path)
  # 尺寸无效直接失败。
  if (info$width <= 0L || info$height <= 0L) {
    xu_say("无法读取图片信息：", info$error)
    return(3L)
  }
  # 行数。
  rows <- xu_row_count(info$width, info$height, columns)
  # 网格解码。
  grid <- xu_load_media_grid(img_path, columns, rows)
  # 失败提示。
  if (is.null(grid)) {
    xu_say("ffmpeg 解码图片失败：", img_path)
    return(3L)
  }
  # 网格 → TXT。
  txt <- xu_text_art_grid(grid, columns, rows)
  # 空文本说明失败。
  if (!nzchar(txt)) {
    xu_say("TXT 内容为空")
    return(4L)
  }
  # 用 UTF-8 写文件（内容全是 ASCII，UTF-8 兼容所有编辑器）。
  con <- file(out_path, open = "wb")
  # 写入文本字节。
  writeBin(charToRaw(txt), con)
  # 关闭文件。
  close(con)
  # 汇报行列数。
  xu_say(sprintf("导出 TXT 完成：%s  %d 列 × %d 行", out_path, columns, rows))
  # 成功。
  0L
}

# ---- 6. --probe：输出媒体信息 ------------------------------------------------
xu_cli_probe <- function(argv) {
  # 待探测文件。
  path <- xu_arg(argv, 2L)
  # 参数检查。
  if (!nzchar(path)) {
    xu_say("用法：--probe <视频>")
    return(2L)
  }
  # 探测。
  info <- xu_probe(path)
  # 失败时把错误原样输出（自动化脚本按非 0 退出码判断）。
  if (info$width <= 0L) {
    xu_say("探测失败：", info$error)
    return(3L)
  }
  # 打印关键字段。
  xu_say(sprintf("尺寸：%d×%d", info$width, info$height))
  # 时长保留两位小数。
  xu_say(sprintf("时长：%.2f 秒", info$duration))
  # 是否有音轨。
  xu_say(sprintf("音频：%s", if (isTRUE(info$has_audio)) "有" else "无"))
  # 300 列时的字符行数与输出像素尺寸（界面状态栏显示的也是这组数）。
  rows <- xu_row_count(info$width, info$height, 300L)
  # 打印字符网格与输出尺寸。
  xu_say(sprintf("300 列 → %d 行，输出 %d×%d 像素", rows, 300L * xu_cell_w, rows * xu_cell_h))
  # 成功。
  0L
}

# ---- 7. --export-video：命令行导出 ------------------------------------------
xu_cli_export_video <- function(argv) {
  # 输入视频。
  input <- xu_arg(argv, 2L)
  # 输出视频。
  output <- xu_arg(argv, 3L)
  # 列数。
  columns <- xu_arg_int(argv, 4L, 300L, xu_min_columns, xu_max_columns)
  # 帧率 1~60。
  fps <- xu_arg_int(argv, 5L, 24L, 1L, 60L)
  # 显卡偏好。
  gpu <- tolower(xu_arg(argv, 6L, "auto"))
  # 编码格式 h264 / hevc。
  codec <- tolower(xu_arg(argv, 7L, "h264"))
  # 质量 0~2。
  quality <- xu_arg_int(argv, 8L, 1L, 0L, 2L)
  # 背景填充。
  fill <- if (length(argv) >= 9L) xu_arg_bool(argv, 9L, TRUE) else TRUE
  # 封装格式 mp4 / mkv。
  container <- tolower(xu_arg(argv, 10L, "mp4"))
  # 参数检查。
  if (!nzchar(input) || !nzchar(output)) {
    xu_say("用法：--export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf]",
           " [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
    return(2L)
  }
  # 组装配置。
  cfg <- list(input = input, output = output, columns = columns, fps = fps,
              gpu = gpu, hevc = identical(codec, "hevc"), quality = quality,
              fill = fill, mkv = identical(container, "mkv"), audio = TRUE)
  # 上一次打印的百分比，避免刷屏。
  last <- -1
  # 进度回调：命令行下用单行覆盖显示百分比。
  cb <- function(done, total, msg) {
    # 百分比（total 为 0 时按 0 算）。
    pct <- if (total > 0) as.integer(done * 100 / total) else 0L
    # 百分比变了才刷新，避免一行刷几千次。
    if (pct != last) {
      # 写进度（\r 回到行首覆盖）；末尾补空格把上一次更长的文字盖掉，避免残留。
      cat(sprintf("\r[%3d%%] %-72s", pct, substr(msg, 1L, 72L)))
      # 立刻刷出去。
      flush.console()
      # 记住这次的百分比。
      last <<- pct
    }
  }

  # 取消回调：命令行下永远不取消（Ctrl+C 由 R 自己中断）。
  nf <- function() FALSE
  # 执行导出，捕获错误与取消。
  res <- tryCatch(
    # 正常导出。
    xu_export_video(cfg, cb, nf),
    # 取消条件单独处理。
    xu_cancel = function(e) {
      # 换行，避免和进度行粘在一起。
      cat("\n")
      # 提示取消。
      xu_say("已取消导出")
      # 返回 NULL。
      NULL
    },
    # 其它错误统一展示。
    error = function(e) {
      # 换行。
      cat("\n")
      # 打印错误原因。
      xu_say("导出失败：", conditionMessage(e))
      # 返回 NULL。
      NULL
    }
  )
  # 没拿到结果就是失败。
  if (is.null(res)) return(3L)
  # 结束后换行。
  cat("\n")
  # 汇报使用的编码器、帧数和最终文件名（同名会自动加 _1）。
  xu_say(sprintf("导出完成：%s  编码器=%s  帧数=%s", res$path, res$encoder,
                 format(res$frames, scientific = FALSE)))
  # 成功。
  0L
}

# ---- 8. --selftest：全链路自检 ----------------------------------------------
xu_selftest <- function() {
  # 自检总开关，任何一项失败就置 FALSE。
  ok <- TRUE
  # 单项检查函数：打印 PASS/FAIL，并更新总开关。
  chk <- function(cond, msg) {
    # 结果转成严格逻辑值（避免 NULL 造成 if 报错）。
    good <- isTRUE(cond)
    # 打印一行结果，宽度对齐好看。
    cat(sprintf("[%s] %s\n", if (good) "PASS" else "FAIL", msg))
    # 失败时更新总开关。
    if (!good) ok <<- FALSE
    # 返回是否通过，便于链式判断。
    good
  }

  # 自检标题。
  cat("==== 徐某 ASCII 视频渲染器 · R/tcltk 版自检 ====\n")
  # R 版本信息（排查环境问题用）。
  cat(sprintf("R 版本：%s\n", R.version.string))
  # 1) 图集完整性。
  at <- xu_atlas()
  # blob 必须是 3391 字节（与 shared/atlas_base64.txt 一致）。
  chk(identical(at$bytes, 3391L), sprintf("图集解码：%d 字节（期望 3391）", at$bytes))
  # 95 个字符。
  chk(length(at$order) == 95L, sprintf("字符顺序：%d 个（期望 95）", length(at$order)))
  # 256 项查找表。
  chk(length(at$lookup) == 256L, sprintf("亮度查找表：%d 项（期望 256）", length(at$lookup)))
  # 2) 渲染：渐变测试图 → 字符画。
  img <- xu_make_test_image(320L, 180L)
  # 60 列渲染（行数由比例自动算）。
  art <- xu_render_frame(img, 60L, TRUE)
  # 行数应与公式一致。
  rows <- xu_row_count(320L, 180L, 60L)
  # 尺寸检查：布局是 通道×宽×高，宽 = 列×4，高 = 行×8。
  chk(identical(dim(art), c(3L, as.integer(60L * xu_cell_w), as.integer(rows * xu_cell_h))),
      sprintf("渲染尺寸：%d×%d（60 列 → %d 行）", dim(art)[2L], dim(art)[3L], rows))
  # 画面不能全黑（全黑说明图集或亮度查找出问题）。
  chk(mean(art) > 1, sprintf("渲染非空：平均亮度 %.2f", mean(art)))
  # 3) TXT 字符画。
  txt <- xu_text_art(img, 60L)
  # 行数应该等于字符行数（末尾换行会被 strsplit 吃掉一个空行）。
  chk(nchar(txt) > 0 && length(strsplit(txt, "\n", fixed = TRUE)[[1]]) >= rows,
      sprintf("TXT 字符画：%d 行 / %d 字符", length(strsplit(txt, "\n", fixed = TRUE)[[1]]), nchar(txt)))
  # 4) 错误路径：尺寸对不上的网格必须返回空数组而不是崩溃。
  bad <- xu_render_grid(array(0, dim = c(3L, 5L, 3L)), 60L, rows)
  # 空数组长度为 0。
  chk(length(bad) == 0L, "错误路径：网格尺寸不符时安全返回空")
  # 不存在的文件探测必须给出错误而不是抛异常。
  pinfo <- xu_probe(file.path(tempdir(), "xu-not-exists-12345.mp4"))
  # 错误信息非空。
  chk(nzchar(pinfo$error) && pinfo$width == 0L, "错误路径：不存在的文件返回明确错误")
  # 5) ffmpeg 是否可用。
  ffmpeg <- xu_find_ffmpeg()
  # ffmpeg 路径打印出来，方便确认用的是随包版本。
  cat(sprintf("ffmpeg：%s\n", if (nzchar(ffmpeg)) ffmpeg else "未找到"))
  # 没有 ffmpeg 时只能跳过导出相关自检（其余功能仍可验证）。
  if (!nzchar(ffmpeg)) {
    # 提示跳过。
    cat("[SKIP] 未找到 ffmpeg，跳过导出链路自检\n")
    # 视觉模块单独检查：让 ffmpeg 转一张 PNG，确认 PPM→PNG 通路可用。
    chk(FALSE, "ffmpeg 缺失，导出链路无法验证")
  } else {
    # 6) 造一段“4 秒画面 + 1 秒音频”的测试视频：
    #    这正是原版长视频被截断的典型场景（音轨比视频短），用来验证修复是否生效。
    src <- file.path(tempdir(), "xu-selftest-src.mp4")
    # 先删掉可能存在的旧文件。
    unlink(src)
    # 生成命令：测试画面 4 秒 + 正弦音 1 秒，用 -t 4 让容器总长 4 秒。
    r <- xu_run(ffmpeg, c("-hide_banner", "-nostdin", "-v", "error", "-y",
                          "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=4",
                          "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                          "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                          "-c:a", "aac", "-t", "4", src), timeout = 120)
    # 生成失败就没法继续后面的验证。
    if (!chk(identical(r$status, 0L) && file.exists(src), "生成测试视频（4 秒画面 + 1 秒音频）")) {
      # 打印 ffmpeg 的错误输出便于排查。
      cat(r$output, "\n")
    } else {
      # 探测源视频：确认时长约 4 秒、确实带音轨。
      sinfo <- xu_probe(src)
      # 时长应在 3.5~4.5 秒之间。
      chk(sinfo$duration > 3.5 && sinfo$duration < 4.5,
          sprintf("源视频时长：%.2f 秒", sinfo$duration))
      # 必须有音轨（否则验证不到 apad 逻辑）。
      chk(isTRUE(sinfo$has_audio), "源视频带音轨（音频比视频短 1 秒）")
      # 输出文件：放在临时目录，用固定名字方便验证“同名加 _1”。
      out <- file.path(tempdir(), "xu-selftest-out.mp4")
      # 清掉上一次的产物（包括可能的 _1）。
      unlink(c(out, sub("\\.mp4$", "_1.mp4", out)))
      # 导出参数：40 列、8 fps（4 秒 → 32 帧），画质中档，带音频。
      cfg <- list(input = src, output = out, columns = 40L, fps = 8L, gpu = "cpu",
                  hevc = FALSE, quality = 1L, fill = TRUE, mkv = FALSE, audio = TRUE)
      # 静默进度回调（自检不需要进度条）。
      cb <- function(done, total, msg) invisible(NULL)
      # 第一次导出。
      res1 <- tryCatch(xu_export_video(cfg, cb, function() FALSE), error = function(e) e)
      # 导出成功性检查。
      if (inherits(res1, "error")) {
        # 失败就打印原因。
        chk(FALSE, paste0("导出字符视频：", conditionMessage(res1)))
      } else {
        # 导出成功。
        chk(file.exists(res1$path), sprintf("导出字符视频：%s（%s 帧）", basename(res1$path),
                                            format(res1$frames, scientific = FALSE)))
        # 帧数校验：4 秒 × 8fps = 32 帧，允许 2% 误差。
        chk(res1$frames >= 32 * 0.98, sprintf("帧数校验：%d 帧 ≥ 期望 32 帧×0.98",
                                              as.integer(res1$frames)))
        # 产物时长校验：这是“长视频不截断”的直接证据（有 bug 时这里只有 1 秒）。
        pinfo2 <- xu_probe(res1$path)
        chk(pinfo2$duration > 4 * 0.985,
            sprintf("时长校验：产物 %.2f 秒（未被 1 秒音轨截断，容差 1.5%%）", pinfo2$duration))
        # 第二次导出到完全相同的文件名：必须自动变成 _1，且原文件不被覆盖。
        res2 <- tryCatch(xu_export_video(cfg, cb, function() FALSE), error = function(e) e)
        # 第二次导出是否成功。
        if (inherits(res2, "error")) {
          # 失败打印原因。
          chk(FALSE, paste0("同名再次导出：", conditionMessage(res2)))
        } else {
          # 新文件必须是 _1 结尾。
          chk(grepl("_1\\.mp4$", res2$path), sprintf("同名不覆盖：新文件 %s", basename(res2$path)))
          # 第一个文件必须还在。
          chk(file.exists(res1$path), sprintf("同名不覆盖：原文件仍然存在（%s）", basename(res1$path)))
          # 两份文件大小应一致（同样的输入、同样的参数）。
          chk(file.info(res1$path)$size == file.info(res2$path)$size,
              sprintf("两次导出结果一致：%s 字节", format(file.info(res1$path)$size, scientific = FALSE)))
          # 清理第二次的产物。
          unlink(res2$path)
        }
        # 清理第一次的产物。
        unlink(res1$path)
      }
      # 检查临时目录里有没有残留的半成品（.名字-ascii-*.mp4）。
      leftover <- list.files(tempdir(), pattern = "^\\.xu-selftest-out-ascii-", all.files = TRUE)
      # 必须为空，否则说明失败路径没清理干净。
      chk(length(leftover) == 0L, sprintf("失败路径清理：临时文件残留 %d 个", length(leftover)))
      # 清理测试源视频。
      unlink(src)
    }
  }
  # 6) 界面模块是否能加载（有 Tcl/Tk 才算通过，无显示环境下也算过，只要库在）。
  chk(isTRUE(capabilities("tcltk")), sprintf("tcltk 可用：%s", capabilities("tcltk")))
  # 汇总。
  cat(sprintf("==== 自检结果：%s ====\n", if (ok) "全部通过" else "存在失败项"))
  # 返回退出码：0 表示全通过。
  if (ok) 0L else 1L
}

# ---- 9. 帮助 -----------------------------------------------------------------
xu_usage <- function() {
  # 一次性把用法打印出来。
  cat("徐某 ASCII 视频渲染器 · R/tcltk 桌面版\n")
  # 各种子命令。
  cat("  Rscript src/main.R                                 打开图形界面\n")
  cat("  Rscript src/main.R <视频|图片>                      直接打开并播放\n")
  cat("  Rscript src/main.R --selftest                      自检（含长视频修复验证）\n")
  cat("  Rscript src/main.R --render <图片> <png> [列数] [格宽] [格高] [填充0/1]\n")
  cat("  Rscript src/main.R --export-text <图片> <txt> [列数]\n")
  cat("  Rscript src/main.R --probe <视频>\n")
  cat("  Rscript src/main.R --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf]",
      "[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]\n")
  cat("  Rscript src/main.R --ui-snapshot <图片> <png> [列数]\n")
  # 成功。
  0L
}

# ---- 10. 主分发 --------------------------------------------------------------
xu_main <- function() {
  # 只取真正传给脚本的参数（去掉 --file= 这类 R 自己的）。
  argv <- commandArgs(trailingOnly = TRUE)
  # 没有任何参数：打开图形界面。
  if (length(argv) == 0L) {
    # 界面函数在 xu_app.R 里。
    xu_app_run()
    # 界面关闭后正常退出。
    return(0L)
  }
  # 第一个参数是子命令。
  cmd <- argv[1L]
  # 分发表（用 if/else 而不是 switch，便于接受“直接给文件路径”）。
  if (identical(cmd, "--selftest")) return(xu_selftest())
  # 渲染 PNG。
  if (identical(cmd, "--render")) return(xu_cli_render(argv, snapshot = FALSE))
  # 界面快照（自动化截图用，和 --render 同一条渲染链路）。
  if (identical(cmd, "--ui-snapshot")) return(xu_cli_render(argv, snapshot = TRUE))
  # 导出 TXT。
  if (identical(cmd, "--export-text")) return(xu_cli_export_text(argv))
  # 探测。
  if (identical(cmd, "--probe")) return(xu_cli_probe(argv))
  # 导出视频。
  if (identical(cmd, "--export-video")) return(xu_cli_export_video(argv))
  # 帮助。
  if (cmd %in% c("--help", "-h", "/?")) return(xu_usage())
  # 剩下的情况：把第一个参数当文件路径，直接在界面里打开。
  if (file.exists(cmd)) {
    # 打开界面并传入初始文件。
    xu_app_run(initial_file = cmd)
    # 正常退出。
    return(0L)
  }
  # 什么都不匹配：提示用法并以非 0 退出。
  xu_say("未知参数：", cmd)
  # 打印用法。
  xu_usage()
  # 返回错误码。
  2L
}

# ---- 11. 启动 -----------------------------------------------------------------
# 把退出码传给 Rscript（命令行模式能看到，界面模式一般是 0）。
xu_status <- tryCatch(xu_main(), error = function(e) {
  # 任何未捕获异常都打印出来，避免只留一句 “Execution halted”。
  cat("运行出错：", conditionMessage(e), "\n")
  # 返回非 0 退出码。
  1L
})
# 退出（不保存工作空间，避免在程序目录里生成 .RData）。
quit(save = "no", status = xu_status)
