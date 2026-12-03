# =============================================================================
# 徐某 ASCII 视频渲染器 · ffmpeg 工具层（R + tcltk 桌面版）
# 文件：src/xu_ffmpeg.R       作者：徐某
#
# 这一层负责四件事：
#   1. 定位随包分发的 ffmpeg / ffprobe / ffplay（目标机器零安装）；
#   2. 探测媒体信息（ffprobe 优先，没有 ffprobe 用 `ffmpeg -i` 文本兜底）；
#   3. 导出字符视频：解码进程 → R 渲染 → 编码进程，全程流式，长视频不占内存；
#   4. 实时播放：ffmpeg 解码到临时 raw 文件 + ffplay 出声，R 轮询最新的完整帧。
#
# 长视频被截断的根因与修复（SPEC 第 3 节，每个版本都必须实现）：
#   * 根因 1：-shortest 让输出停在较短音轨结束处，视频被砍断，ffmpeg 却正常退出；
#   * 根因 2：-y 直接覆盖 + 没有帧数/时长校验，残缺文件被当成完整结果；
#   * 修复 1：音频加 -af apad（无限补静音）再 -shortest，由视频帧数决定结束；
#   * 修复 2：先写临时文件（名字带随机码），校验通过后原子改名，同名自动加 _1；
#   * 修复 3：逐帧计数，实际帧数 < 期望×0.98 直接判“导出中断”，绝不报完成；
#   * 修复 4：导出结束再用 ffprobe 读产物时长，与源时长差 >1.5% 也判失败并删文件。
#
# Windows 细节（不难但很容易踩）：
#   * R 没有“启动子进程并拿到 PID/退出码”的能力，所以需要退出码时把命令写进
#     .bat，让 cmd 把 %ERRORLEVEL% 回显到状态文件，R 再读那个文件；
#   * .bat 用短路径（8.3）书写，避免中文/空格在 cmd 代码页里变成乱码；
#   * 管道用 R 的 pipe() 连接：Windows 下它通过 cmd /c 执行命令，二进制模式不改字节。
# =============================================================================

# ---- 1. 可执行文件后缀 -------------------------------------------------------
# Windows 上补 .exe，其它平台原样返回（本版本主要面向 Windows，但代码保持可移植）。
xu_exe_name <- function(name) {
  # .Platform$OS.type 在 Windows 上是 "windows"。
  if (identical(.Platform$OS.type, "windows")) paste0(name, ".exe") else name
}

# ---- 2. 程序基准目录 ---------------------------------------------------------
# main.R 启动时会把“程序根目录”写进 options(xu.base_dir)，这里读出来；
# 没设置时退回当前工作目录，保证单独 source 这个文件也不会报错。
xu_base_dir <- function() {
  # getOption 第二个参数是默认值。
  d <- getOption("xu.base_dir")
  # 空值兜底成工作目录。
  if (is.null(d) || !nzchar(d)) getwd() else d
}

# ---- 3. 候选目录：随包目录永远优先于系统安装 --------------------------------
# 顺序：环境变量 XU_FFMPEG → 程序目录/ffmpeg → 程序目录/ffmpeg/bin →
#       上一级/ffmpeg（开发态从 src 运行时 ffmpeg 在工程根）→ 程序目录本身 →
#       程序目录/bin → Windows 常见安装目录 → Linux 常见目录。
xu_tool_dirs <- function() {
  # 程序根目录。
  base <- xu_base_dir()
  # 上一级目录（开发态用）。
  parent <- dirname(base)
  # 环境变量：可能指向目录，也可能直接指向 ffmpeg.exe。
  env <- Sys.getenv("XU_FFMPEG", "")
  # 候选列表从这里开始拼。
  dirs <- character(0)
  # 环境变量有效就插到最前面（方便批处理临时指定版本）。
  if (nzchar(env)) {
    # 指向文件时取它所在的目录。
    if (file.exists(env) && !dir.exists(env)) dirs <- c(dirs, dirname(env)) else dirs <- c(dirs, env)
  }
  # 依次追加各候选目录（file.path 会自动处理分隔符）。
  dirs <- c(dirs,
            file.path(base, "ffmpeg"),
            file.path(base, "ffmpeg", "bin"),
            file.path(parent, "ffmpeg"),
            base,
            file.path(base, "bin"),
            "C:/ffmpeg/bin",
            "C:/Program Files/ffmpeg/bin",
            "/usr/bin",
            "/usr/local/bin",
            "/opt/ffmpeg/bin")
  # 去重（重复查找没意义，还会拖慢启动）。
  unique(dirs)
}

# ---- 4. 查找单个工具 ---------------------------------------------------------
# 返回绝对路径；找不到返回空串（界面据此提示用户手动定位）。
xu_find_tool <- function(name) {
  # 目标文件名带平台后缀。
  exe <- xu_exe_name(name)
  # 先按候选目录逐个试（随包目录优先，保证用的是我们分发的版本）。
  for (d in xu_tool_dirs()) {
    # 拼出完整路径。
    p <- file.path(d, exe)
    # 命中就规范化为绝对路径返回。
    if (file.exists(p)) return(normalizePath(p, winslash = "\\", mustWork = FALSE))
  }
  # 最后查系统 PATH（Sys.which 会自动处理 PATHEXT）。
  w <- Sys.which(exe)
  # 找到就返回（as.character 去掉 names 属性）。
  if (nzchar(w)) return(as.character(w))
  # 都没有返回空串。
  ""
}

# 便捷函数：ffmpeg / ffprobe / ffplay 的定位。
xu_find_ffmpeg <- function() xu_find_tool("ffmpeg")
# ffprobe 优先和 ffmpeg 同目录，保证版本一致。
xu_find_ffprobe <- function(ffmpeg = xu_find_ffmpeg()) {
  # ffmpeg 路径已知时先在同目录找。
  if (nzchar(ffmpeg)) {
    # 同目录的 ffprobe.exe。
    p <- file.path(dirname(ffmpeg), xu_exe_name("ffprobe"))
    # 存在就直接用。
    if (file.exists(p)) return(normalizePath(p, winslash = "\\", mustWork = FALSE))
  }
  # 退回到通用查找。
  xu_find_tool("ffprobe")
}

# ffplay 同理（只用来放原视频声音）。
xu_find_ffplay <- function(ffmpeg = xu_find_ffmpeg()) {
  # 同目录优先。
  if (nzchar(ffmpeg)) {
    # 同目录的 ffplay.exe。
    p <- file.path(dirname(ffmpeg), xu_exe_name("ffplay"))
    # 命中即返回。
    if (file.exists(p)) return(normalizePath(p, winslash = "\\", mustWork = FALSE))
  }
  # 通用查找兜底。
  xu_find_tool("ffplay")
}

# ---- 5. 执行命令并取回退出码 + 文本输出 -------------------------------------
# 参数 cmd：可执行文件路径；args：参数向量；timeout：超时秒数。
# 返回 list(status=退出码, output=合并后的文本)。
xu_run <- function(cmd, args, timeout = 60) {
  # system2 的 stdout/stderr 都设 TRUE 表示合并捕获；out 里会带 "status" 属性。
  out <- tryCatch(
    # suppressWarnings：ffmpeg 往 stderr 写“乱码”提示时 R 会警告，这里屏蔽掉。
    suppressWarnings(system2(cmd, args, stdout = TRUE, stderr = TRUE, timeout = timeout)),
    # 可执行文件不存在/无法启动时，构造一条带退出码 -1 的结果。
    error = function(e) structure(paste("ERROR:", conditionMessage(e)), status = -1L)
  )
  # 取出退出码；为 NULL 说明命令正常结束（system2 只在非 0 时设置该属性）。
  st <- attr(out, "status")
  # NULL 当成 0。
  if (is.null(st)) st <- 0L
  # 返回退出码和文本。
  list(status = as.integer(st), output = paste(out, collapse = "\n"))
}

# ---- 6. 媒体探测 -------------------------------------------------------------
# 返回 list(width, height, duration, has_audio, error)。
xu_probe <- function(path, timeout = 60) {
  # 结果结构先按“失败”初始化，后面逐项填。
  info <- list(width = 0L, height = 0L, duration = 0, has_audio = FALSE, error = "")
  # 文件不存在直接给明确错误，不用再去调 ffprobe。
  if (!nzchar(path) || !file.exists(path)) {
    info$error <- "文件不存在"
    return(info)
  }
  # 定位工具。
  ffmpeg <- xu_find_ffmpeg()
  # ffprobe 用来做精确探测。
  ffprobe <- xu_find_ffprobe(ffmpeg)
  # 有 ffprobe 时走“字段齐全、解析稳定”的路径。
  if (nzchar(ffprobe)) {
    # 视频流宽高：default=nw=1 输出 "width=1920" 这种 key=value 文本。
    r <- xu_run(ffprobe, c("-v", "error", "-select_streams", "v:0",
                           "-show_entries", "stream=width,height",
                           "-of", "default=nw=1", path), timeout)
    # 用正则从文本里抠出宽度（不需要 jsonlite 这种第三方包）。
    mw <- regmatches(r$output, regexpr("width=[0-9]+", r$output))
    # 抠出高度。
    mh <- regmatches(r$output, regexpr("height=[0-9]+", r$output))
    # 两个都拿到才认为探测成功。
    if (length(mw) == 1L && length(mh) == 1L) {
      # 去掉 "width=" 前缀转整数。
      info$width <- as.integer(sub("width=", "", mw))
      # 去掉 "height=" 前缀转整数。
      info$height <- as.integer(sub("height=", "", mh))
      # 容器总时长（格式层的 duration 通常最准）。
      rd <- xu_run(ffprobe, c("-v", "error", "-show_entries", "format=duration",
                              "-of", "default=nw=1:nk=1", path), timeout)
      # nk=1 表示只输出值，所以直接转数值；解析失败给 0。
      dur <- suppressWarnings(as.numeric(trimws(rd$output)))
      # 有效就写入。
      if (length(dur) == 1L && !is.na(dur) && dur > 0) info$duration <- dur
      # 音频流检测：有 a:0 才会输出 "audio"。
      ra <- xu_run(ffprobe, c("-v", "error", "-select_streams", "a:0",
                              "-show_entries", "stream=codec_type",
                              "-of", "default=nw=1:nk=1", path), timeout)
      # 文本里出现 audio 就认为有音轨。
      info$has_audio <- grepl("audio", ra$output, fixed = TRUE)
      # 旋转信息：手机竖拍的视频会带 rotation，需要交换宽高。
      rr <- xu_run(ffprobe, c("-v", "error", "-select_streams", "v:0",
                              "-show_entries", "stream_side_data=rotation",
                              "-of", "default=nw=1", path), timeout)
      # 抠出 rotation 的值。
      mr <- regmatches(rr$output, regexpr("rotation=-?[0-9]+", rr$output))
      # 解析成功且是 90/270 度时交换宽高，保证后面比例算对。
      if (length(mr) == 1L) {
        # 取角度。
        deg <- as.integer(sub("rotation=", "", mr))
        # 归一化到 0~359 再判断。
        if ((deg %% 360) %in% c(90L, 270L)) {
          # R 里交换两个变量需要临时变量。
          tmp <- info$width
          # 宽变高。
          info$width <- info$height
          # 高变宽。
          info$height <- tmp
        }
      }
      # 宽高有效就算探测成功，直接返回。
      if (info$width > 0L && info$height > 0L) return(info)
    }
  }
  # 没有 ffprobe（或上面失败）时用 `ffmpeg -i` 的文本兜底。
  if (nzchar(ffmpeg)) {
    # 只给输入不给输出时 ffmpeg 会以非 0 退出，这是正常现象，我们只关心文本。
    r <- xu_run(ffmpeg, c("-hide_banner", "-nostdin", "-v", "info", "-i", path), timeout)
    # 把 stdout+stderr 合并后的文本交给解析函数。
    info <- xu_parse_ffmpeg_info(r$output)
    # 解析出宽度就算成功。
    if (info$width > 0L) return(info)
    # 没解析出来但也没有错误描述时补一个通用错误。
    if (!nzchar(info$error)) info$error <- "无法解析视频信息"
    # 返回。
    return(info)
  }
  # 两个工具都没有。
  info$error <- "未找到可用的 ffmpeg / ffprobe"
  # 返回失败结果。
  info
}

# 从 `ffmpeg -i` 的文本里解析分辨率、时长、是否有音频（没有 ffprobe 时的兜底）。
xu_parse_ffmpeg_info <- function(text) {
  # 先建失败结构。
  info <- list(width = 0L, height = 0L, duration = 0, has_audio = FALSE, error = "")
  # Duration: 00:01:23.45 → 转成秒。
  m <- regmatches(text, regexpr("Duration: [0-9]+:[0-9]{2}:[0-9]{2}([.,][0-9]+)?", text))
  # 解析成功就把时分秒换成总秒数。
  if (length(m) == 1L) {
    # 去掉前缀后按冒号切开。
    parts <- strsplit(sub("Duration: ", "", m), ":", fixed = TRUE)[[1]]
    # 逗号小数点统一成点号再转数值。
    info$duration <- as.integer(parts[1]) * 3600 +
      as.integer(parts[2]) * 60 +
      as.numeric(sub(",", ".", parts[3], fixed = TRUE))
  }
  # 逐行扫描，找第一条真正的视频流（跳过封面图 attached pic）。
  lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
  # 标记是否已经找到视频流，找到第一条就够（多视频轨时以主轨为准）。
  found <- FALSE
  # 循环每一行。
  for (ln in lines) {
    # 含 Audio: 说明有音轨。
    if (grepl("Audio:", ln, fixed = TRUE)) info$has_audio <- TRUE
    # 还没找到视频流、且这一行是 Video: 且不是封面图。
    if (!found &&
      grepl("Video:", ln, fixed = TRUE) &&
      !grepl("attached pic", ln, fixed = TRUE)) {
      # 标记已找到。
      found <- TRUE
      # 形如 1920x1080 的分辨率。
      sm <- regmatches(ln, regexpr("[0-9]{2,5}x[0-9]{2,5}", ln))
      # 拿到就拆成宽高。
      if (length(sm) == 1L) {
        # 用 x 分割。
        wh <- strsplit(sm, "x", fixed = TRUE)[[1]]
        # 宽度。
        info$width <- as.integer(wh[1])
        # 高度。
        info$height <- as.integer(wh[2])
      }
    }
  }
  # 旋转 90/270 度时交换宽高。
  rot <- regmatches(text, regexpr("rotation of -?[0-9]+", text))
  # 解析到旋转角度就处理。
  if (length(rot) == 1L) {
    # 取数字部分。
    deg <- as.integer(sub("rotation of ", "", rot))
    # 归一化后判断。
    if ((deg %% 360) %in% c(90L, 270L)) {
      # 临时变量做交换。
      tmp <- info$width
      # 宽变高。
      info$width <- info$height
      # 高变宽。
      info$height <- tmp
    }
  }
  # 没找到视频流时给出明确错误。
  if (!found || info$width <= 0L || info$height <= 0L) info$error <- "文件中没有可用的视频流"
  # 返回结果。
  info
}

# ---- 7. 编码器候选与参数 -----------------------------------------------------
# 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选；hevc=TRUE 时用 hevc_* / libx265。
xu_encoder_candidates <- function(pref = "auto", hevc = FALSE) {
  # 显卡编码器的前缀。
  prefix <- if (isTRUE(hevc)) "hevc_" else "h264_"
  # CPU 兜底编码器。
  cpu <- if (isTRUE(hevc)) "libx265" else "libx264"
  # 偏好统一小写，空值当 auto。
  pref <- tolower(trimws(if (is.null(pref) || !nzchar(pref)) "auto" else pref))
  # 结果向量。
  out <- character(0)
  # 只要不是强制 CPU，就先试显卡编码器。
  if (!identical(pref, "cpu")) {
    # auto 表示三种都试。
    auto <- identical(pref, "auto")
    # NVENC（NVIDIA）。
    if (auto || identical(pref, "nvenc")) out <- c(out, paste0(prefix, "nvenc"))
    # QSV（Intel 核显）。
    if (auto || identical(pref, "qsv")) out <- c(out, paste0(prefix, "qsv"))
    # AMF（AMD 显卡）。
    if (auto || identical(pref, "amf")) out <- c(out, paste0(prefix, "amf"))
  }
  # 最后永远追加 CPU 编码器，保证一定有一个能用的。
  out <- c(out, cpu)
  # 去重但保持顺序。
  unique(out)
}

# 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
xu_quality_args <- function(encoder, quality) {
  # 质量限制在 0~2。
  quality <- as.integer(max(0L, min(2L, as.integer(quality))))
  # CPU 编码器用 CRF：数值越小画质越好、文件越大。
  if (grepl("^libx", encoder)) {
    # H.265 同画质下 CRF 要比 H.264 高一点，所以两套表分开。
    crf <- if (identical(encoder, "libx265")) c(20L, 26L, 30L)[quality + 1L] else c(18L, 23L, 28L)[quality + 1L]
    # preset medium：速度/压缩率的平衡点，长视频导出不会太慢。
    return(c("-preset", "medium", "-crf", as.character(crf)))
  }
  # 显卡编码器统一用目标码率，兼容性最好（各驱动对 qp 参数支持不一致）。
  c("-b:v", c("10M", "6M", "3M")[quality + 1L])
}

# 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠得多）。
# 为什么必须实测：显卡驱动不匹配时编码器虽然出现在列表里，初始化仍会失败；
# 原版正是靠这一步才敢自动回退 CPU。
xu_probe_encoder <- function(ffmpeg, encoder, width, height, timeout = 20) {
  # 用 lavfi 生成一帧黑画面，编码一帧后丢到 null 封装，只要能跑通就是可用。
  r <- xu_run(ffmpeg, c("-hide_banner", "-nostdin", "-v", "error",
                        "-f", "lavfi", "-i",
                        sprintf("color=c=black:s=%dx%d:r=1:d=0.1", max(2L, width), max(2L, height)),
                        "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p",
                        "-f", "null", "-"), timeout)
  # 退出码 0 才算可用。
  identical(r$status, 0L)
}

# ---- 8. 输出路径：同名绝不覆盖 -------------------------------------------------
# 目标已存在时自动追加 _1、_2…，这是“绝不覆盖旧文件”的核心实现。
xu_unique_path <- function(path) {
  # 不存在就直接用原名。
  if (!file.exists(path)) return(path)
  # 拆出主名和扩展名（tools 是 base R 自带包）。
  base <- tools::file_path_sans_ext(path)
  # 扩展名带点。
  ext <- paste0(".", tools::file_ext(path))
  # 从 1 开始试，遇到不存在的就返回。
  for (i in 1:9999) {
    # 候选名：原名_序号.扩展名。
    cand <- paste0(base, "_", i, ext)
    # 不存在就用它。
    if (!file.exists(cand)) return(cand)
  }
  # 极端情况用时间戳兜底（几乎不会发生）。
  paste0(base, "_", format(Sys.time(), "%Y%m%d%H%M%S"), ext)
}

# ---- 9. Windows 短路径与 .bat 生成 -------------------------------------------
# 把路径转成 8.3 短路径，避免中文/空格在 cmd 的 OEM 代码页里出问题。
xu_short_path <- function(path) {
  # 非 Windows 直接返回。
  if (!identical(.Platform$OS.type, "windows")) return(path)
  # shortPathName 对不存在的文件会原样返回，所以下面再补一次“父目录短路径”。
  sp <- tryCatch(utils::shortPathName(path), error = function(e) path)
  # NA/空值兜底。
  if (length(sp) != 1L || is.na(sp) || !nzchar(sp)) path else sp
}

# 取任意路径（含尚不存在的输出文件）的短路径表示。
xu_bat_path <- function(path) {
  # 已存在就直接取短路径。
  if (file.exists(path)) return(xu_short_path(path))
  # 不存在时：父目录取短路径，文件名（我们自己生成的 ASCII 名）原样拼上。
  d <- xu_short_path(dirname(path))
  # 拼回完整路径，注意去掉父目录末尾多余的分隔符。
  file.path(sub("[/\\\\]+$", "", d), basename(path))
}

# 写一个 .bat 批处理文件（纯 ASCII，CRLF 换行）。
xu_write_bat <- function(path, lines) {
  # 以二进制方式写，避免 Windows 文本模式把 \n 变 \r\n 造成重复转换。
  con <- file(path, open = "wb")
  # 每行用 \r\n 结尾，这是 cmd 的标准换行。
  writeBin(charToRaw(paste0(paste(lines, collapse = "\r\n"), "\r\n")), con)
  # 关闭连接，确保内容落盘后再启动它。
  close(con)
  # 返回路径便于链式调用。
  path
}

# ---- 10. 终止子进程 ----------------------------------------------------------
# base R 拿不到子进程 PID，所以按“映像名”结束：程序内部同一时刻只会有一组
# ffmpeg/ffplay 在跑（播放与导出互斥），这样处理简单且足够可靠。
xu_kill_tool <- function(name) {
  # 非 Windows 用 pkill（保持可移植）。
  if (!identical(.Platform$OS.type, "windows")) {
    # pkill 找不到进程会返回非 0，静默忽略。
    suppressWarnings(system2("pkill", c("-f", name), stdout = FALSE, stderr = FALSE))
    # 返回。
    return(invisible(NULL))
  }
  # Windows 用 taskkill /F /IM 强制结束。
  suppressWarnings(system2("taskkill", c("/F", "/IM", xu_exe_name(name)),
                           stdout = FALSE, stderr = FALSE))
  # 无返回值。
  invisible(NULL)
}

# 从管道精确读满 n 个字节；只有真正到 EOF 时才返回更短的向量。
# 为什么必须自己写这个循环：Windows 的管道（_read/ReadFile）是“有多少给多少”，
# readBin 一次调用经常只返回部分数据。如果直接把它当成一帧，就会误判成解码结束，
# 提前关掉管道 → ffmpeg 报 Broken pipe（退出码 -32）。这是本版本真实踩过的坑。
xu_read_exact <- function(con, n) {
  # 预分配缓冲，避免反复拼接（c() 在 raw 上是 O(n²)）。
  buf <- raw(n)
  # 已读字节数。
  got <- 0L
  # 一直读到满或 EOF。
  while (got < n) {
    # 只请求还缺的字节数。
    chunk <- readBin(con, "raw", n = n - got)
    # 一个字节都没有 = 真的到 EOF（解码器结束）。
    if (length(chunk) == 0L) break
    # 写入缓冲区对应位置。
    buf[got + seq_along(chunk)] <- chunk
    # 累加已读字节。
    got <- got + length(chunk)
  }
  # 不足 n 说明是结尾的半帧/空帧，按实际长度返回，由调用方判断。
  if (got < n) buf[seq_len(got)] else buf
}

# ---- 11. 解压/读取原始帧 -----------------------------------------------------
# ffmpeg 输出的 rawvideo RGB24 字节 → rows×cols×3 的数值数组。
# 坑：rawvideo 的字节顺序是“行优先”（第 1 行所有像素，再第 2 行…），
# 而 R 的数组是列优先。所以必须先按 (通道, 列, 行) 解释再 aperm 一次，
# 否则画面会变成竖直条纹（这是本版本调试时真实踩过的坑）。
xu_raw_to_grid <- function(bytes, rows, columns) {
  # 字节数不对说明这一帧不完整，返回 NULL 让调用方放弃这帧。
  if (length(bytes) != rows * columns * 3L) return(NULL)
  # 按 (通道, 列, 行) 建数组：此时第 1 维（通道）变化最快，正好是 rawvideo 的字节序。
  a <- array(as.integer(bytes), dim = c(3L, columns, rows))
  # aperm 成 (行, 列, 通道)，与渲染引擎约定的“网格布局”一致。
  aperm(a, c(3L, 2L, 1L))
}

# 渲染结果（通道优先布局 3×宽×高）→ 可直接写 PPM/管道的 raw 字节（RGBRGB…）。
xu_image_to_raw <- function(img) {
  # 渲染输出本身就是“通道最快、列次之、行最后”的字节顺序，as.vector 直接可用；
  # 数值已保证在 0~255，所以只需要四舍五入，不用再裁剪。
  as.raw(round(as.vector(img)))
}

# ---- 12. 图片/视频抽帧 → 网格 -------------------------------------------------
# 用 ffmpeg 把图片（或视频第一帧）直接缩放到“列×行”，输出 rawvideo 再读回来。
# 好处：缩放用 ffmpeg 的 lanczos，质量与原版一致，而且还顺带支持 bmp/gif/webp 等格式。
xu_load_media_grid <- function(path, columns, rows, video_frame = 0, timeout = 120) {
  # 找 ffmpeg，找不到就没法解码图片。
  ffmpeg <- xu_find_ffmpeg()
  # 没有 ffmpeg 返回 NULL，调用方提示“缺少 ffmpeg”。
  if (!nzchar(ffmpeg)) return(NULL)
  # 尺寸校验。
  if (columns <= 0L || rows <= 0L) return(NULL)
  # 临时 raw 文件（放系统临时目录，读完全部删掉）。
  tmp <- tempfile(fileext = ".raw")
  # 参数：-frames:v 1 只取一帧；scale 用 lanczos 平滑缩放。
  args <- c("-hide_banner", "-nostdin", "-v", "error", "-y")
  # 视频抽帧时可以指定第几帧（0 表示第一帧）。
  if (video_frame > 0) args <- c(args, "-ss", as.character(video_frame))
  # 输入、滤镜、输出格式。
  args <- c(args, "-i", path, "-frames:v", "1",
            "-vf", sprintf("scale=%d:%d:flags=lanczos", columns, rows),
            "-f", "rawvideo", "-pix_fmt", "rgb24", tmp)
  # 执行并等待（一帧解码很快，可以直接同步等）。
  r <- xu_run(ffmpeg, args, timeout)
  # 失败或文件大小不对就返回 NULL。
  if (!identical(r$status, 0L) || !file.exists(tmp)) {
    # 删掉可能的残留文件。
    unlink(tmp)
    # 返回失败。
    return(NULL)
  }
  # 读回原始字节。
  bytes <- readBin(tmp, "raw", n = columns * rows * 3L)
  # 删除临时文件。
  unlink(tmp)
  # 转成网格数组。
  xu_raw_to_grid(bytes, rows, columns)
}

# ---- 13. 导出字符视频（流式管道 + 长视频强校验） ------------------------------
# cfg 字段：
#   input / output / columns / fps / gpu(auto|cpu|nvenc|qsv|amf) /
#   hevc(TRUE/FALSE) / quality(0~2) / fill(TRUE/FALSE) / mkv(TRUE/FALSE) /
#   audio(TRUE/FALSE)
# progress(done, total, msg)：进度回调，界面用它刷新进度条
# cancel_fun()：返回 TRUE 表示用户点了取消
# 成功返回 list(path=最终路径, encoder=编码器, frames=帧数)，失败 stop()，
# 取消抛出类为 xu_cancel 的条件（界面单独提示“已取消”）。
xu_export_video <- function(cfg, progress = function(done, total, msg) { }, cancel_fun = function() FALSE) {
  # 进度回调的本地包装，避免回调本身抛错把导出流程带崩。
  report <- function(done, total, msg) try(progress(done, total, msg), silent = TRUE)
  # 检查取消的统一入口：一旦取消就抛出带 xu_cancel 类的条件。
  check_cancel <- function() {
    # 用户点了取消。
    if (isTRUE(cancel_fun())) {
      # 条件对象带 xu_cancel 类，上层据此区分“取消”和“失败”。
      stop(structure(class = c("xu_cancel", "error", "condition"),
                     list(message = "已取消", call = NULL)))
    }
  }

  # 输入校验。
  if (!nzchar(cfg$input) || !file.exists(cfg$input)) stop("输入视频不存在：", cfg$input)
  # 输出路径校验。
  if (!nzchar(cfg$output)) stop("输出文件路径为空")
  # 输出不能和输入是同一个文件（否则会把自己的源文件毁掉）。
  if (identical(normalizePath(cfg$input, winslash = "/", mustWork = FALSE),
                normalizePath(cfg$output, winslash = "/", mustWork = FALSE))) {
    stop("输出文件不能与原视频相同")
  }
  # 定位 ffmpeg。
  ffmpeg <- xu_find_ffmpeg()
  # 没有 ffmpeg 无法导出。
  if (!nzchar(ffmpeg)) stop("未找到 ffmpeg，无法导出视频")
  # 探测源视频信息（宽高、时长、有无音频）。
  info <- xu_probe(cfg$input)
  # 宽高无效说明不是可用的视频文件。
  if (info$width <= 0L || info$height <= 0L) stop("无法读取视频信息：", info$error)
  # 列数限制在 10~800。
  columns <- as.integer(max(xu_min_columns, min(xu_max_columns, as.integer(cfg$columns))))
  # 按比例算字符行数。
  rows <- xu_row_count(info$width, info$height, columns)
  # 输出像素宽 = 列数 × 4。
  width <- columns * xu_cell_w
  # 输出像素高 = 行数 × 8。
  height <- rows * xu_cell_h
  # 帧率限制 1~60。
  fps <- as.integer(max(1L, min(60L, as.integer(cfg$fps))))
  # 期望帧数 = 时长 × 帧率；时长未知时为 0（此时跳过比例校验）。
  expected <- if (info$duration > 0) as.integer(round(info$duration * fps)) else 0L
  # 一帧原始画面（网格尺寸，不是输出尺寸）的字节数。
  grid_bytes <- rows * columns * 3L
  # 只有源视频真有音轨、且用户勾选了“保留音频”才带音频。
  with_audio <- isTRUE(cfg$audio) && isTRUE(info$has_audio)
  # 封装格式与扩展名。
  ext <- if (isTRUE(cfg$mkv)) "mkv" else "mp4"
  # 输出绝对路径。
  out_abs <- normalizePath(cfg$output, winslash = "\\", mustWork = FALSE)
  # 输出目录。
  out_dir <- dirname(out_abs)
  # 输出目录必须存在（不自动创建，避免把文件写到意外的位置）。
  if (!dir.exists(out_dir)) stop("输出目录不存在：", out_dir)
  # 临时文件名：同目录、点开头、带随机码，中途失败也不会被误认为是成品。
  stem <- tools::file_path_sans_ext(basename(out_abs))
  # 随机码用时间戳 + 进程号，够唯一。
  tag <- paste0(format(Sys.time(), "%H%M%S"), "_", Sys.getpid())
  # 组装临时输出路径（同目录保证最后改名是原子操作，不跨磁盘）。
  temp_out <- file.path(out_dir, paste0(".", stem, "-ascii-", tag, ".", ext))
  # 解码/编码日志放临时目录（长视频导出几个小时，日志绝不能走管道，会塞满阻塞）。
  log_dec <- tempfile(pattern = "xu-decode-", fileext = ".log")
  # 编码日志。
  log_enc <- tempfile(pattern = "xu-encode-", fileext = ".log")
  # 解码器退出码文件（由 .bat 写入）。
  st_dec <- tempfile(pattern = "xu-decstatus-", fileext = ".txt")
  # 编码器退出码文件。
  st_enc <- tempfile(pattern = "xu-encstatus-", fileext = ".txt")
  # 编码参数（先拼好，编码器名后填）。
  enc_args <- c("-hide_banner", "-v", "error", "-y",
                "-f", "rawvideo", "-pix_fmt", "rgb24",
                "-s", sprintf("%dx%d", width, height), "-r", as.character(fps),
                "-i", "pipe:0")
  # 有音频时：第二个输入是源文件，音频补静音后 -shortest 由视频收尾（长视频修复核心）。
  if (with_audio) {
    enc_args <- c(enc_args, "-i", xu_bat_path(cfg$input),
                  "-map", "0:v:0", "-map", "1:a:0?",
                  "-c:a", "aac", "-b:a", "192k", "-af", "apad", "-shortest")
  } else {
    # 没有音频时只映射管道的视频流。
    enc_args <- c(enc_args, "-map", "0:v:0")
  }
  # 编码器占位，循环里替换成真实编码器。
  enc_args <- c(enc_args, "-c:v", "__ENCODER__", "-pix_fmt", "yuv420p")
  # HEVC + MP4 时打 hvc1 标签，QuickTime/Safari 才认。
  if (isTRUE(cfg$hevc) && !isTRUE(cfg$mkv)) enc_args <- c(enc_args, "-tag:v", "hvc1")
  # MP4 加 faststart，把索引放到文件头，网页边下边播更友好。
  if (!isTRUE(cfg$mkv)) enc_args <- c(enc_args, "-movflags", "+faststart")
  # 封装格式与临时输出路径。
  enc_args <- c(enc_args, "-f", if (isTRUE(cfg$mkv)) "matroska" else "mp4",
                xu_bat_path(temp_out))
  # 解码参数：把源视频缩放到“列×行”网格并按 fps 抽帧，输出 rawvideo 到 stdout。
  dec_args <- c("-hide_banner", "-nostdin", "-v", "error",
                "-i", xu_bat_path(cfg$input), "-map", "0:v:0", "-an",
                "-vf", sprintf("scale=%d:%d:flags=lanczos,fps=%d", columns, rows, fps),
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")
  # 逐个编码器尝试（显卡失败自动回退 CPU）。
  failures <- character(0)
  # 候选列表按偏好顺序生成。
  for (encoder in xu_encoder_candidates(cfg$gpu, isTRUE(cfg$hevc))) {
    # 每个编码器开始前都检查一次取消。
    check_cancel()
    # 先在界面上提示正在检测编码器。
    report(0L, max(1L, expected), sprintf("正在检测编码器 %s（显卡不可用时自动回退 CPU）", encoder))
    # 实测编码器可用性，不可用就记一笔继续下一个。
    if (!xu_probe_encoder(ffmpeg, encoder, width, height)) {
      # 记录失败原因。
      failures <- c(failures, paste0(encoder, " 不可用"))
      # 试下一个。
      next
    }
    # 换成真实编码器，并重新生成质量参数。
    args <- sub("__ENCODER__", encoder, enc_args, fixed = TRUE)
    # 质量参数按当前编码器重新算（CPU 用 CRF，显卡用码率）。
    qargs <- xu_quality_args(encoder, cfg$quality)
    # 把质量参数插到 -c:v 编码器名之后（保持参数顺序合法）。
    pos <- match(encoder, args)
    # 插入：args[1..pos] + 质量参数 + args[(pos+1)..]。
    args <- c(args[seq_len(pos)], qargs, args[-seq_len(pos)])
    # 解码 .bat：跑 ffmpeg 解码，结束后把退出码写进状态文件。
    bat_dec <- xu_write_bat(tempfile(pattern = "xu-dec-", fileext = ".bat"),
                            c("@echo off",
                              paste0('"', xu_bat_path(ffmpeg), '" ',
                                     paste(dec_args, collapse = " "),
                                     ' 2>"', xu_bat_path(log_dec), '"'),
                              paste0("echo %ERRORLEVEL% > ", xu_bat_path(st_dec))))
    # 编码 .bat：跑 ffmpeg 从 stdin 读帧编码，结束后同样写退出码。
    bat_enc <- xu_write_bat(tempfile(pattern = "xu-enc-", fileext = ".bat"),
                            c("@echo off",
                              paste0('"', xu_bat_path(ffmpeg), '" ',
                                     paste(args, collapse = " "),
                                     ' 2>"', xu_bat_path(log_enc), '"'),
                              paste0("echo %ERRORLEVEL% > ", xu_bat_path(st_enc))))
    # 两个管道连接先置空，便于 finally 里安全关闭。
    con_in <- NULL
    # 编码管道。
    con_out <- NULL
    # 已写帧数（64 位整数用 R 的 numeric 保存，R 的 integer 只有 32 位，
    # 4 小时×60fps 会溢出，所以计数用 double）。
    frames <- 0
    # 上一次刷新界面的时间，控制回调频率（每帧都刷会拖慢渲染）。
    last_report <- 0
    # 出错时如果有这段文字，说明是“截断”类错误，不再尝试其它编码器。
    broken <- FALSE
    # 用 tryCatch 保证任何失败都能清掉子进程和临时文件。
    res <- tryCatch({
      # 打开解码管道（"rb" 二进制读）；命令带引号，路径有空格也不会断。
      con_in <- pipe(paste0('"', xu_bat_path(bat_dec), '"'), open = "rb")
      # 打开编码管道（"wb" 二进制写），R 写入的字节经 cmd 原样进 ffmpeg stdin。
      con_out <- pipe(paste0('"', xu_bat_path(bat_enc), '"'), open = "wb")
      # 提示开始导出。
      report(0L, max(1L, expected), sprintf("使用 %s 导出（输出 %d×%d）", encoder, width, height))
      # 主循环：一帧一帧读、渲染、写。
      repeat {
        # 每帧检查一次取消。
        check_cancel()
        # 读取一整帧（Windows 管道会短读，必须循环读满，否则会误判解码结束）。
        buf <- xu_read_exact(con_in, grid_bytes)
        # 字节数不足说明解码结束（或解码器被杀），跳出循环。
        if (length(buf) < grid_bytes) break
        # 字节 → 网格数组。
        grid <- xu_raw_to_grid(buf, rows, columns)
        # 网格异常（理论上不会发生）就直接中断。
        if (is.null(grid)) break
        # 渲染成彩色字符画（输出尺寸的整数图像）。
        art <- xu_render_grid(grid, columns, rows, xu_cell_w, xu_cell_h, isTRUE(cfg$fill))
        # 写进编码器 stdin：阻塞写入形成“背压”，管道满时自动等编码器消费。
        writeBin(xu_image_to_raw(art), con_out)
        # 帧计数 +1。
        frames <- frames + 1
        # 控制界面刷新频率：约每 0.3 秒一次。
        now <- as.numeric(Sys.time())
        # 到时间就上报进度。
        if (now - last_report > 0.3) {
          # 记下时间。
          last_report <- now
          # done/total 用于进度条，msg 显示在状态栏。
          report(frames, max(1L, if (expected > 0) expected else frames),
                 sprintf("正在渲染第 %s / %s 帧", format(frames, big.mark = ""),
                         if (expected > 0) format(expected, big.mark = "") else "?"))
        }
      }
      # 关闭解码管道：pclose 会等解码 .bat 退出，从而保证状态文件已经写好。
      close(con_in)
      # 置空，避免 finally 重复关闭。
      con_in <- NULL
      # 读解码器退出码（.bat 里 echo 的那一行）。
      dec_status <- xu_read_status(st_dec)
      # 解码器非 0 → 解码失败，带日志尾部给用户看。
      if (!identical(dec_status, 0L)) stop("视频解码失败（退出码 ", dec_status, "）：", xu_log_tail(log_dec))
      # 一帧都没有，肯定不对。
      if (frames <= 0) stop("解码器没有输出任何视频帧")
      # 帧数校验：这是长视频截断的核心防线，缺帧就是“导出中断”，绝不报完成。
      if (expected > 0 && frames < expected * 0.98) {
        # 先把 broken 置真，外层不会再去试其它编码器（换编码器也补不回帧）。
        broken <- TRUE
        # 抛错，措辞与 SPEC 一致。
        stop(sprintf("导出中断：只得到 %s 帧，期望约 %s 帧（视频未导出完整）",
                     format(frames, big.mark = ""), format(expected, big.mark = "")))
      }
      # 关闭编码管道：ffmpeg 收不到更多数据后会冲洗编码器并写文件尾。
      close(con_out)
      # 置空避免重复关闭。
      con_out <- NULL
      # 读编码器退出码。
      enc_status <- xu_read_status(st_enc)
      # 非 0 说明编码失败。
      if (!identical(enc_status, 0L)) stop("视频编码失败（退出码 ", enc_status, "）：", xu_log_tail(log_enc))
      # 产物必须存在且不是空壳。
      if (!file.exists(temp_out) || file.info(temp_out)$size < 1024) {
        # 标记录“不完整”，不再尝试其它编码器。
        broken <- TRUE
        # 抛错。
        stop("编码器没有生成有效的输出文件")
      }
      # 二次校验：读产物时长，与“帧数/帧率”比对（容差 1.5% 且不少于 0.5 秒）。
      produced <- xu_probe(temp_out)
      # 期望时长。
      want <- frames / fps
      # 时长异常同样判失败（封装层出错时会出现这种残缺文件）。
      if (produced$duration > 0 && abs(produced$duration - want) > max(0.5, want * 0.015)) {
        # 标记不完整。
        broken <- TRUE
        # 抛错，带具体数字方便排查。
        stop(sprintf("导出结果时长异常：%.2f 秒，应为 %.2f 秒", produced$duration, want))
      }
      # 原子改名到最终目标（同名自动加 _1，绝不覆盖）。
      target <- xu_unique_path(out_abs)
      # file.rename 在同一目录下是原子的；万一失败就退回“复制 + 删除”。
      if (!file.rename(temp_out, target)) {
        # 复制过去。
        ok <- file.copy(temp_out, target, overwrite = FALSE)
        # 复制成功再删临时文件。
        if (isTRUE(ok)) unlink(temp_out)
        # 复制也失败就是真失败。
        if (!isTRUE(ok)) stop("无法写出目标文件：", target)
      }
      # 上报完成（用实际帧数当分母，进度条满格）。
      report(frames, frames, sprintf("导出完成：%s（%s 帧）", basename(target), format(frames, big.mark = "")))
      # 返回结果给界面。
      list(path = target, encoder = encoder, frames = frames)
    }, error = function(e) {
      # 出错时先杀掉可能还在跑的 ffmpeg，避免它继续写临时文件。
      xu_kill_tool("ffmpeg")
      # 关闭可能还开着的管道（try 包一层，关闭失败不影响上报错误）。
      try(if (!is.null(con_in)) close(con_in), silent = TRUE)
      # 编码管道同理。
      try(if (!is.null(con_out)) close(con_out), silent = TRUE)
      # 取消信号原样抛给上层（界面显示“已取消”）。
      if (inherits(e, "xu_cancel")) stop(e)
      # 删除临时产物，绝不留半成品。
      unlink(temp_out)
      # 记录失败原因，继续尝试下一个编码器或最终汇总上报。
      failures <<- c(failures, paste0(encoder, " 失败：", conditionMessage(e)))
      # 标记“截断/时长异常”时不再换编码器。
      if (grepl("导出中断|时长异常", conditionMessage(e))) broken <<- TRUE
      # 返回 NULL 表示本轮失败。
      NULL
    }, finally = {
      # 收尾：关掉还开着的管道。
      try(if (!is.null(con_in)) close(con_in), silent = TRUE)
      # 编码管道。
      try(if (!is.null(con_out)) close(con_out), silent = TRUE)
      # 删除 .bat 中间文件。
      unlink(c(bat_dec, bat_enc))
    })
    # 这一轮成功就直接返回结果。
    if (!is.null(res)) {
      # 清掉日志和状态文件。
      unlink(c(log_dec, log_enc, st_dec, st_enc))
      # 返回成功结果。
      return(res)
    }
    # 截断/时长异常类错误不再换编码器，直接把原因交给用户。
    if (isTRUE(broken)) {
      # 清日志。
      unlink(c(log_dec, log_enc, st_dec, st_enc))
      # 抛出汇总信息（带上最后一次的真实原因）。
      stop(failures[length(failures)])
    }
  }
  # 全部编码器都失败：清日志后汇总上报。
  unlink(c(log_dec, log_enc, st_dec, st_enc))
  # 没有失败的详细信息时给一句通用提示。
  if (length(failures) == 0) failures <- "所有编码器均不可用"
  # 抛出错误。
  stop("所有编码器均失败：\n", paste(failures, collapse = "\n"))
}

# 读 .bat 回显的退出码文件；读不到按 -1 处理。
xu_read_status <- function(path) {
  # 文件不存在说明 .bat 没跑到最后（被强杀），按失败处理。
  if (!file.exists(path)) return(-1L)
  # 读第一行并转整数。
  v <- suppressWarnings(as.integer(trimws(readLines(path, n = 1L, warn = FALSE))))
  # 解析失败也按 -1。
  if (length(v) != 1L || is.na(v)) -1L else v
}

# 读取日志末尾一段（默认 400 字节），作为错误详情展示。
xu_log_tail <- function(path, limit = 400L) {
  # 文件不存在就没有详情。
  if (!file.exists(path)) return("无详细信息")
  # 以二进制读全部内容（日志通常只有几 KB）。
  data <- readBin(path, "raw", n = file.info(path)$size)
  # 太长就只留最后 limit 字节。
  if (length(data) > limit) data <- data[(length(data) - limit + 1L):length(data)]
  # 转成字符串（非 UTF-8 的字节用 "" 忽略，避免报错）。
  txt <- rawToChar(data[data != as.raw(0)])
  # 换行整理一下，返回。
  if (!nzchar(txt)) "无详细信息" else txt
}

# ---- 14. 实时播放引擎 --------------------------------------------------------
# 设计说明：为什么播放走“ffmpeg 写临时 raw 文件 + R 轮询”而不是管道？
#   1. R 的管道只能阻塞读，界面会跟着卡住；写文件则可以随时只看“最新完整帧”，
#      渲染跟不上时自然丢帧，播放更顺；
#   2. 声音交给 ffplay，它自己按设备时钟播放，和画面无需硬同步（字符画只是近似同步）；
#   3. 停止时直接 taskkill + 删临时文件，不会出现“管道关不掉”的僵死进程。
xu_player_new <- function() {
  # 用 environment 当可变对象（R 的普通 list 是值语义，回调里改不到外面）。
  e <- new.env(parent = emptyenv())
  # 当前打开的文件路径。
  e$path <- ""
  # 字符列数。
  e$columns <- 300L
  # 播放帧率。
  e$fps <- 24L
  # 音量 0~100。
  e$volume <- 50L
  # 媒体信息（xu_probe 的结果）。
  e$info <- list(width = 0L, height = 0L, duration = 0, has_audio = FALSE, error = "")
  # 解码产物（原始帧文件）。
  e$raw <- ""
  # 起始偏移秒数（暂停续播用）。
  e$offset <- 0
  # 已经从 raw 文件读走的帧数。
  e$read <- 0
  # 解码日志路径。
  e$log <- ""
  # 播放状态：idle / playing。
  e$state <- "idle"
  # 返回这个环境。
  e
}

# 计算当前字符行数（播放和导出共用同一套公式，保证画面比例一致）。
xu_player_rows <- function(p) {
  # 源尺寸非法时返回 0。
  if (p$info$width <= 0L || p$info$height <= 0L) return(0L)
  # 按列数换算行数。
  xu_row_count(p$info$width, p$info$height, p$columns)
}

# 打开文件并读信息（不自动播放）。
xu_player_open <- function(p, path, columns = 300L, fps = 24L, volume = 50L) {
  # 先停掉上一轮。
  xu_player_stop(p)
  # 记录路径。
  p$path <- path
  # 列数限制范围。
  p$columns <- as.integer(max(xu_min_columns, min(xu_max_columns, as.integer(columns))))
  # 帧率限制 1~60。
  p$fps <- as.integer(max(1L, min(60L, as.integer(fps))))
  # 音量限制 0~100。
  p$volume <- as.integer(max(0L, min(100L, as.integer(volume))))
  # 探测媒体信息。
  p$info <- xu_probe(path)
  # 返回信息给界面显示。
  p$info
}

# 开始播放：offset 秒处开始（暂停续播也走这里）。
xu_player_start <- function(p, offset = 0) {
  # 没有视频信息就不播。
  if (!nzchar(p$path) || p$info$width <= 0L) return(FALSE)
  # 先停掉旧的解码/音频进程。
  xu_player_stop(p)
  # 定位 ffmpeg。
  ffmpeg <- xu_find_ffmpeg()
  # 没有 ffmpeg 无法播放。
  if (!nzchar(ffmpeg)) return(FALSE)
  # 行数。
  rows <- xu_player_rows(p)
  # 行数非法不播。
  if (rows <= 0L) return(FALSE)
  # 记录起点。
  p$offset <- max(0, as.numeric(offset))
  # 已读帧数清零。
  p$read <- 0
  # 解码产物文件：临时目录里的 raw 文件（停止时删除）。
  p$raw <- tempfile(pattern = "xu-play-", fileext = ".raw")
  # 解码日志。
  p$log <- tempfile(pattern = "xu-play-", fileext = ".log")
  # 解码参数：-re 表示按原始速度读，避免瞬间把整个视频写进磁盘。
  args <- c("-hide_banner", "-nostdin", "-v", "error",
            "-ss", sprintf("%.3f", p$offset), "-re", "-i", p$path,
            "-map", "0:v:0", "-an",
            "-vf", sprintf("scale=%d:%d:flags=bilinear,fps=%d", p$columns, rows, p$fps),
            "-f", "rawvideo", "-pix_fmt", "rgb24", p$raw)
  # 后台启动（wait=FALSE），stderr 写日志，便于出错排查。
  try(suppressWarnings(system2(ffmpeg, args, stdout = FALSE, stderr = p$log, wait = FALSE)),
      silent = TRUE)
  # 有音轨就同时放声音。
  if (isTRUE(p$info$has_audio)) {
    # 找 ffplay。
    ffplay <- xu_find_ffplay(ffmpeg)
    # 找到了就启动（只出声、不放窗口、放完自动退出）。
    if (nzchar(ffplay)) {
      # -volume 0~100 是 ffplay 的音量参数。
      suppressWarnings(system2(ffplay, c("-nodisp", "-autoexit", "-loglevel", "error",
                                         "-ss", sprintf("%.3f", p$offset),
                                         "-volume", as.character(p$volume), p$path),
                               stdout = FALSE, stderr = FALSE, wait = FALSE))
    }
  }
  # 状态改为播放中。
  p$state <- "playing"
  # 返回成功。
  TRUE
}

# 轮询：返回“最新一帧”的网格数组；还没有新帧时返回 NULL。
# 渲染跟不上时这里会一次跳过好几帧，这正是我们想要的“丢帧保流畅”。
xu_player_next <- function(p) {
  # 不在播放状态直接返回空。
  if (!identical(p$state, "playing") || !nzchar(p$raw)) return(NULL)
  # 文件还没创建（解码刚启动）就等下次。
  if (!file.exists(p$raw)) return(NULL)
  # 行数。
  rows <- xu_player_rows(p)
  # 行数非法返回空。
  if (rows <= 0L) return(NULL)
  # 一帧字节数。
  fb <- rows * p$columns * 3
  # 当前文件大小（ffmpeg 边解码边写，大小是不断增长的）。
  sz <- file.info(p$raw)$size
  # 取不到大小（文件刚被删除等）就当还没准备好。
  if (length(sz) != 1L || is.na(sz) || sz <= 0) return(NULL)
  # 完整帧数（不完整的尾巴不算）。
  complete <- floor(sz / fb)
  # 没有新帧直接返回空。
  if (complete <= p$read) return(NULL)
  # 只取最新的一帧（中间来不及渲染的就跳过）。
  index <- complete - 1
  # 打开文件连接（"rb" 二进制读）。
  con <- file(p$raw, open = "rb")
  # 跳到那一帧的起点。
  seek(con, where = index * fb, origin = "start")
  # 读一帧。
  buf <- readBin(con, "raw", n = fb)
  # 关闭连接。
  close(con)
  # 记录读到的位置，下次从这里往后找。
  p$read <- complete
  # 转成网格数组返回。
  xu_raw_to_grid(buf, rows, p$columns)
}

# 当前播放位置（秒）：起点 + 已读帧数 / 帧率。
xu_player_position <- function(p) {
  # 起点 + 已播放时长。
  p$offset + p$read / max(1L, p$fps)
}

# 停止播放：杀进程、删临时文件、状态归零。
xu_player_stop <- function(p) {
  # 停解码器。
  xu_kill_tool("ffmpeg")
  # 停音频。
  xu_kill_tool("ffplay")
  # 删除 raw 文件（可能被系统短暂占用，失败也无所谓）。
  if (nzchar(p$raw)) unlink(p$raw)
  # 删除日志。
  if (nzchar(p$log)) unlink(p$log)
  # 清空路径。
  p$raw <- ""
  # 清空日志路径。
  p$log <- ""
  # 状态归零。
  p$state <- "idle"
  # 无返回值。
  invisible(NULL)
}
