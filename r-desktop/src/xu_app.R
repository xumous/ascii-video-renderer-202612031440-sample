# =============================================================================
# 徐某 ASCII 视频渲染器 · 图形界面（R + tcltk 桌面版）
# 文件：src/xu_app.R          作者：徐某
#
# 界面结构（与原版 task6_3 的布局一一对应）：
#   顶部菜单：文件（打开/保存当前字符画/导出字符视频/导出 TXT/退出）
#             播放（播放暂停/停止）
#             视图（控制面板显隐）
#             帮助（关于）
#   左侧画布：tkcanvas + PhotoImage，黑底，字符画等比最大填充，空状态给提示
#   右侧面板：打开视频、播放/暂停、停止、保存 PNG、导出视频、导出 TXT、分隔线、
#             列数滑块（10~800，默认 300）、帧率（1~60，默认 24）、音量（0~100，默认 50）、
#             背景颜色填充复选框、版本说明、操作提示
#   底部状态栏：左=操作提示，右="列×行 · 字符 4×8 px · 输出 W×H · 徐某"
#
# 技术要点（都是这次真实踩过/验证过的）：
#   1. 帧数据不经过 Tk 的逐像素接口（那要写 80 万个颜色字符串，慢到没法用），
#      而是把渲染结果写成 PPM 文件，再让 Tk 的 PhotoImage 用 `read` 一次读进来；
#   2. R 是单线程，播放用 “after 轮询” 驱动：每次取最新一帧渲染，跟不上就自动丢帧；
#   3. 缩放用 PhotoImage 的 copy -zoom/-subsample（只能是整数比），为了尽量贴合窗口，
#      在一组小的分子/分母里挑最接近的比例（例如 3/4 = zoom 3 + subsample 2… 取 3/4 的倒数关系）。
# =============================================================================

# ---- 1. 小工具 ---------------------------------------------------------------
# 把一段 Tcl 命令的返回值转成整数（winfo 之类的查询用）。
xu_tcl_int <- function(...) {
  # tcl(...) 返回 tclObj，tclvalue 取出字符串，as.integer 转整数。
  suppressWarnings(as.integer(tclvalue(tcl(...))))
}

# 安排一个延时回调（毫秒）。用 Tk 的 after，比 R 的 Sys.sleep 好：不会冻结界面。
xu_tcl_after <- function(ms, fun) {
  # after 的脚本参数直接给 R 函数即可（tcltk 会把 R 函数注册成一个 Tcl 命令）。
  tcl("after", as.character(as.integer(ms)), fun)
  # 无返回值。
  invisible(NULL)
}

# 取 Tcl 变量的数值（滑块/复选框都用变量绑定）。
xu_tcl_num <- function(v) {
  # tclvalue 会做类型转换，这里统一转成数值。
  suppressWarnings(as.numeric(tclvalue(v)))
}

# 把秒数格式化成 HH:MM:SS，状态栏用。
xu_fmt_time <- function(sec) {
  # 非法值直接给 0，避免 sprintf 报错。
  if (!is.finite(sec) || sec < 0) sec <- 0
  # 取整到秒。
  sec <- floor(sec)
  # 组装文本。
  sprintf("%02d:%02d:%02d", sec %/% 3600, (sec %% 3600) %/% 60, sec %% 60)
}

# ---- 2. 主入口 ---------------------------------------------------------------
# initial_file：可选，启动时直接打开的文件（命令行传参场景）。
xu_app_run <- function(initial_file = NULL) {
  # 没有 Tcl/Tk 能力时（极少见）给一句明确提示，不抛异常。
  if (!isTRUE(capabilities("tcltk"))) {
    cat("当前 R 没有 tcltk 支持，无法打开图形界面。\n")
    # 返回失败。
    return(invisible(FALSE))
  }
  # 载入 tcltk（R 自带推荐包，无需额外安装）。
  suppressWarnings(library(tcltk))

  # ---- 2.1 运行状态（用 environment 是因为回调里要改它，list 是值语义改不到） ----
  st <- new.env(parent = emptyenv())
  # 当前打开的文件路径（空串表示还没打开）。
  st$path <- ""
  # 媒体信息（宽高/时长/音轨）。
  st$info <- list(width = 0L, height = 0L, duration = 0, has_audio = FALSE, error = "")
  # 是否视频（TRUE 播放，FALSE 静态图片）。
  st$is_video <- FALSE
  # 字符列数：与原版默认值一致。
  st$columns <- 300L
  # 播放/导出的采样帧率。
  st$fps <- 24L
  # 音量 0~100。
  st$volume <- 50L
  # 背景填充开关。
  st$fill <- TRUE
  # 是否正在播放。
  st$playing <- FALSE
  # 暂停位置（秒），用于续播。
  st$offset <- 0
  # 当前字符行数。
  st$rows <- 0L
  # 当前输出像素宽高（状态栏显示）。
  st$out_w <- 0L
  # 输出像素高。
  st$out_h <- 0L
  # 当前这一帧的网格（图片模式改列数要重新解码）。
  st$grid <- NULL
  # 播放器对象。
  st$player <- xu_player_new()
  # 预览用的 PPM 临时文件（放系统临时目录，退出时删除）。
  st$ppm <- file.path(tempdir(), paste0("xu-preview-", Sys.getpid(), ".ppm"))
  # 显示用 PhotoImage 的名字。
  st$disp <- ""
  # 缩放用 PhotoImage 的名字（只有需要缩放时才创建）。
  st$scale_photo <- ""
  # 画布图像条目 id。
  st$item <- ""
  # 画布控件。
  st$canvas <- NULL
  # 右侧控制面板控件（视图菜单显隐用）。
  st$panel <- NULL
  # 面板当前是否可见。
  st$panel_visible <- TRUE
  # 状态栏左（提示）。
  st$status_left <- NULL
  # 状态栏右（尺寸信息）。
  st$status_right <- NULL
  # 导出取消标志（导出对话框的“取消”按钮置位）。
  st$cancel <- FALSE
  # 待生效的列数（拖动滑块时防抖）。
  st$pending_cols <- NULL
  # 待生效的帧率。
  st$pending_fps <- NULL
  # 空状态文字条目 id。
  st$empty <- ""

  # ---- 2.2 主窗口 ------------------------------------------------------------
  tt <- tktoplevel()
  # 记到状态里，回调中要用。
  st$win <- tt
  # 标题（署名徐某）。
  tkwm.title(tt, paste0("徐某 ASCII 视频渲染器 · ", xu_style_name()))
  # 初始尺寸：1280×800 足够看 300 列的字符画。
  tkwm.geometry(tt, "1280x800")
  # 最小尺寸，防止窗口被拖到看不清内容。
  tkwm.minsize(tt, 640, 400)

  # ---- 2.3 状态栏 ------------------------------------------------------------
  # 状态栏容器贴在窗口底部。
  frm_status <- tkframe(tt)
  # side=bottom 保证它不会被上面的内容挤掉。
  tkpack(frm_status, side = "bottom", fill = "x")
  # 左侧提示标签。
  st$status_left <- tklabel(frm_status, anchor = "w",
                            text = "就绪：把视频或图片拖到窗口，或点右侧「打开视频/图片」")
  # 靠左。
  tkpack(st$status_left, side = "left", padx = 8, pady = 3)
  # 右侧尺寸标签。
  st$status_right <- tklabel(frm_status, anchor = "e", text = "未打开文件 · 字符 4×8 px · 徐某")
  # 靠右。
  tkpack(st$status_right, side = "right", padx = 8, pady = 3)

  # 内部函数：更新左侧提示。
  xu_app_hint <- function(text) {
    # 控件还在才更新（窗口销毁过程中会失效）。
    try(tkconfigure(st$status_left, text = text), silent = TRUE)
    # 立刻刷新空闲任务，提示才不会滞后。
    try(tcl("update", "idletasks"), silent = TRUE)
  }

  # 内部函数：更新右侧尺寸信息。
  xu_app_info <- function() {
    # 没打开文件时显示占位文本。
    if (st$rows <= 0L) {
      txt <- "未打开文件 · 字符 4×8 px · 徐某"
    } else {
      # 规格书要求的状态栏格式：列×行 · 字符 4×8 px · 输出 W×H · 徐某。
      txt <- sprintf("%d 列 × %d 行 · 字符 4×8 px · 输出 %d×%d · 徐某",
                     st$columns, st$rows, st$out_w, st$out_h)
    }
    # 写入控件。
    try(tkconfigure(st$status_right, text = txt), silent = TRUE)
  }

  # ---- 2.4 主体：左画布 + 右面板 --------------------------------------------
  frm_body <- tkframe(tt)
  # 填满状态栏以上的空间。
  tkpack(frm_body, side = "top", fill = "both", expand = TRUE)
  # 右侧面板先 pack（side=right），保证宽度不被画布挤没。
  st$panel <- tkframe(frm_body, width = 258L)
  # 贴右、纵向填满。
  tkpack(st$panel, side = "right", fill = "y", padx = 4, pady = 4)
  # 左侧画布容器。
  frm_canvas <- tkframe(frm_body)
  # 占满左侧剩余空间。
  tkpack(frm_canvas, side = "left", fill = "both", expand = TRUE)
  # 画布：黑底（原版也是黑底）、无焦点边框。
  cv <- tkcanvas(frm_canvas, background = "#000000", highlightthickness = 0L,
                 width = 920L, height = 660L)
  # 填满容器。
  tkpack(cv, fill = "both", expand = TRUE)
  # 记下画布。
  st$canvas <- cv
  # 空状态提示文字（打开文件后隐藏）。
  st$empty <- as.character(tcl(cv, "create", "text", 460L, 330L, "-text",
                               "把视频 / 图片拖到这里\n（或点右侧「打开视频 / 图片」按钮）",
                               "-fill", "#7f7f7f", "-justify", "center"))
  # 让画布可以获得焦点（空格键绑定它）。
  try(tkfocus(cv), silent = TRUE)

  # ---- 2.5 右侧面板控件 ------------------------------------------------------
  # 统一按钮构造：整行填满。
  xu_add_button <- function(label, cmd) {
    # 新建按钮。
    b <- tkbutton(st$panel, text = label, command = cmd)
    # fill=x 让它跟面板同宽。
    tkpack(b, fill = "x", padx = 6, pady = 2)
    # 返回以便后续改文字/状态。
    b
  }

  # 打开文件。
  btn_open <- xu_add_button("打开视频 / 图片…（Ctrl+O）", function() xu_app_open_dialog())
  # 播放/暂停。
  btn_play <- xu_add_button("播放 / 暂停（空格）", function() xu_app_toggle_play())
  # 停止。
  btn_stop <- xu_add_button("停止（回到开头）", function() xu_app_stop(rewind = TRUE))
  # 保存 PNG。
  btn_save <- xu_add_button("保存当前字符画 PNG…（Ctrl+S）", function() xu_app_save_png())
  # 导出视频。
  btn_expvid <- xu_add_button("导出字符视频…（Ctrl+E）", function() xu_app_export_dialog())
  # 导出 TXT。
  btn_exptxt <- xu_add_button("导出 TXT 字符画…（Ctrl+T）", function() xu_app_export_text())
  # 分隔线（1 像素高的 frame 更省事，不依赖 ttk 主题）。
  sep1 <- tkframe(st$panel, height = 1L, background = "#a0a0a0")
  # 整行。
  tkpack(sep1, fill = "x", padx = 8, pady = 6)

  # 列数：变量 + 标签 + 滑块。
  var_cols <- tclVar(as.character(st$columns))
  # 列数标签。
  lbl_cols <- tklabel(st$panel, text = sprintf("字符列数：%d", st$columns), anchor = "w")
  # 占一行。
  tkpack(lbl_cols, fill = "x", padx = 8)
  # 列数滑块 10~800。
  scl_cols <- tkscale(st$panel, from = xu_min_columns, to = xu_max_columns, orient = "horizontal",
                      variable = var_cols, showvalue = FALSE, resolution = 1,
                      command = function(...) {
                        # 拖动时先更新标签，给即时反馈。
                        v <- as.integer(xu_tcl_num(var_cols))
                        # 写回标签。
                        try(tkconfigure(lbl_cols, text = sprintf("字符列数：%d", v)), silent = TRUE)
                        # 记下待生效值。
                        st$pending_cols <- v
                        # 300 毫秒防抖：停下来才真正重渲染/重启解码。
                        xu_tcl_after(300L, function() xu_app_apply_columns())
                      })
  # 滑块占满一行。
  tkpack(scl_cols, fill = "x", padx = 8)

  # 帧率：1~60。
  var_fps <- tclVar(as.character(st$fps))
  # 帧率标签。
  lbl_fps <- tklabel(st$panel, text = sprintf("播放 / 导出帧率：%d fps", st$fps), anchor = "w")
  # 占一行。
  tkpack(lbl_fps, fill = "x", padx = 8, pady = c(6, 0))
  # 帧率滑块。
  scl_fps <- tkscale(st$panel, from = 1L, to = 60L, orient = "horizontal",
                     variable = var_fps, showvalue = FALSE, resolution = 1,
                     command = function(...) {
                       # 新帧率。
                       v <- as.integer(xu_tcl_num(var_fps))
                       # 更新标签。
                       try(tkconfigure(lbl_fps, text = sprintf("播放 / 导出帧率：%d fps", v)), silent = TRUE)
                       # 记下待生效值。
                       st$pending_fps <- v
                       # 防抖应用。
                       xu_tcl_after(300L, function() xu_app_apply_fps())
                     })
  # 占满一行。
  tkpack(scl_fps, fill = "x", padx = 8)

  # 音量：0~100。
  var_vol <- tclVar(as.character(st$volume))
  # 音量标签。
  lbl_vol <- tklabel(st$panel, text = sprintf("音量：%d", st$volume), anchor = "w")
  # 占一行。
  tkpack(lbl_vol, fill = "x", padx = 8, pady = c(6, 0))
  # 音量滑块。
  scl_vol <- tkscale(st$panel, from = 0L, to = 100L, orient = "horizontal",
                     variable = var_vol, showvalue = FALSE, resolution = 1,
                     command = function(...) {
                       # 新音量。
                       v <- as.integer(xu_tcl_num(var_vol))
                       # 更新标签。
                       try(tkconfigure(lbl_vol, text = sprintf("音量：%d", v)), silent = TRUE)
                       # 记录（ffplay 的音量只能启动时给，播放中要重启音频）。
                       st$volume <- as.integer(max(0L, min(100L, v)))
                       # 正在播放就按新音量续播。
                       if (isTRUE(st$playing)) xu_app_start(from = xu_player_position(st$player))
                     })
  # 占满一行。
  tkpack(scl_vol, fill = "x", padx = 8)

  # 背景填充复选框。
  var_fill <- tclVar("1")
  # 复选框（关掉时纯黑底，只显示彩色笔画）。
  chk_fill <- tkcheckbutton(st$panel, text = "背景颜色填充（关=纯黑底）",
                            variable = var_fill,
                            command = function() {
                              # 读取勾选状态。
                              st$fill <- identical(as.integer(xu_tcl_num(var_fill)), 1L)
                              # 静态画面立即重渲染；播放中的下一帧自然生效。
                              if (!isTRUE(st$playing)) xu_app_redraw_still()
                            })
  # 靠左。
  tkpack(chk_fill, fill = "x", padx = 8, pady = 6)

  # 第二个分隔线。
  sep2 <- tkframe(st$panel, height = 1L, background = "#a0a0a0")
  # 整行。
  tkpack(sep2, fill = "x", padx = 8, pady = 6)

  # 版本说明。
  lbl_ver <- tklabel(st$panel, text = paste0("版本：", xu_style_name()), justify = "left",
                     anchor = "w", wraplength = 236L)
  # 靠左。
  tkpack(lbl_ver, fill = "x", padx = 8)
  # 操作提示文字。
  lbl_tip <- tklabel(st$panel, justify = "left", anchor = "w", wraplength = 236L,
                     foreground = "#555555",
                     text = paste0("提示：\n",
                                   "· 列数越大越清晰，渲染越慢；\n",
                                   "· 帧率只影响播放/导出采样；\n",
                                   "· 导出不覆盖同名文件（自动加 _1）；\n",
                                   "· 长视频导出做帧数+时长双校验。"))
  # 靠左。
  tkpack(lbl_tip, fill = "x", padx = 8, pady = 6)
  # 关于按钮。
  btn_about <- xu_add_button("关于（版本说明）", function() xu_app_about())

  # ---- 2.6 打开文件 ----------------------------------------------------------
  # 弹文件选择框。
  xu_app_open_dialog <- function() {
    # 过滤器矩阵：第一列是说明，第二列是通配符。
    f <- tk_choose.files(default = "",
                         filters = matrix(c(
                           "所有支持的媒体",
                           "*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v *.bmp *.png *.jpg *.jpeg *.gif *.webp",
                           "视频文件", "*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v",
                           "图片文件", "*.bmp *.png *.jpg *.jpeg *.gif *.webp",
                           "所有文件", "*.*"), ncol = 2L, byrow = TRUE))
    # 用户按取消会返回空向量。
    if (length(f) == 0L || !nzchar(f[1L])) return(invisible(FALSE))
    # 打开选中的第一个文件。
    xu_app_open(f[1L])
  }

  # 打开指定文件（视频或图片）。
  xu_app_open <- function(path) {
    # 切换文件前先把播放停掉，避免旧解码进程继续写文件。
    xu_app_stop(rewind = FALSE)
    # 记录路径。
    st$path <- path
    # 提示正在读取。
    xu_app_hint(paste0("正在读取：", basename(path)))
    # 探测媒体信息。
    st$info <- xu_probe(path)
    # 读不出来就弹框提示，界面保持原样。
    if (st$info$width <= 0L || st$info$height <= 0L) {
      tkmessageBox(title = "无法打开", message = paste0("读不出媒体信息：\n", st$info$error),
                   icon = "error", type = "ok")
      # 状态栏提示。
      xu_app_hint("打开失败：读不出媒体信息")
      # 结束。
      return(invisible(FALSE))
    }
    # 有时长就是视频（静态图片 duration 通常是 0）。
    st$is_video <- (st$info$duration > 0.2)
    # 按当前列数算字符行数。
    st$rows <- xu_row_count(st$info$width, st$info$height, st$columns)
    # 输出像素宽。
    st$out_w <- st$columns * xu_cell_w
    # 输出像素高。
    st$out_h <- st$rows * xu_cell_h
    # 让播放器记住这个文件（不自动播放，播放由 start 控制）。
    xu_player_open(st$player, path, st$columns, st$fps, st$volume)
    # 解码第一帧做预览（图片就是整张）。
    st$grid <- xu_load_media_grid(path, st$columns, st$rows)
    # 解码失败提示（多半是没有 ffmpeg 或文件损坏）。
    if (is.null(st$grid)) {
      tkmessageBox(title = "解码失败",
                   message = paste0("无法解码该文件的第一帧。\n请确认 ffmpeg 可用",
                                    "（导出对话框里有状态与「定位」按钮）。"),
                   icon = "error", type = "ok")
      # 状态栏。
      xu_app_hint("解码失败：无法读取第一帧")
      # 结束。
      return(invisible(FALSE))
    }
    # 渲染并显示第一帧。
    xu_app_show_grid(st$grid)
    # 更新状态栏尺寸信息。
    xu_app_info()
    # 状态栏提示文件概要。
    xu_app_hint(sprintf("%s：%d×%d，%.1f 秒%s", basename(path), st$info$width, st$info$height,
                        st$info$duration, if (isTRUE(st$info$has_audio)) "，含音轨" else ""))
    # 视频自动从头播放（原版打开即播）。
    if (isTRUE(st$is_video)) xu_app_start(from = 0)
    # 成功。
    invisible(TRUE)
  }

  # ---- 2.7 渲染结果显示 ------------------------------------------------------
  # 网格 → 字符画 → PPM → PhotoImage → 画布。
  xu_app_show_grid <- function(grid) {
    # 网格校验。
    if (is.null(grid) ||
      is.null(dim(grid)) ||
      dim(grid)[1L] <= 0L) return(invisible(FALSE))
    # 渲染（列数用当前设置，行数用网格实际行数）。
    art <- xu_render_grid(grid, st$columns, st$rows, xu_cell_w, xu_cell_h, st$fill)
    # 渲染失败就跳过这一帧（不弹框，避免播放时刷屏）。
    if (dim(art)[3L] <= 0L) return(invisible(FALSE))
    # 写 PPM 临时文件（2.4MB 左右，写磁盘缓存非常快）。
    if (!xu_ppm_write(art, st$ppm)) return(invisible(FALSE))
    # 第一次显示时创建 PhotoImage。
    if (!nzchar(st$disp)) st$disp <- as.character(tcl("image", "create", "photo"))
    # 让 PhotoImage 从 PPM 读取像素（Tk 8.6 原生支持 PPM，C 层解码，速度远快于 put）。
    ok <- tryCatch({
      # read 子命令整体替换图像内容。
      tcl(st$disp, "read", st$ppm, "-format", "ppm")
      # 成功。
      TRUE
    }, error = function(e) FALSE)
    # 个别 Tk 构建不支持 read 时，退回 configure -file。
    if (!isTRUE(ok)) try(tcl(st$disp, "configure", "-file", st$ppm), silent = TRUE)
    # 记住实际输出尺寸（状态栏用）。
    st$out_w <- dim(art)[2L]
    # 输出高度。
    st$out_h <- dim(art)[3L]
    # 刷新状态栏。
    xu_app_info()
    # 等比缩放 + 居中放到画布。
    xu_app_place_image()
    # 有画面了就隐藏空状态文字。
    try(tcl(cv, "itemconfigure", st$empty, "-state", "hidden"), silent = TRUE)
    # 成功。
    invisible(TRUE)
  }

  # 计算“等比最大填充”的显示比例并居中显示。
  xu_app_place_image <- function() {
    # 没有图像就返回。
    if (!nzchar(st$disp)) return(invisible(FALSE))
    # 画布当前尺寸。
    cw <- xu_tcl_int("winfo", "width", cv)
    # 画布高度。
    ch <- xu_tcl_int("winfo", "height", cv)
    # 图像真实宽高：用 Tk 的 image width/height 命令（photo 的 cget -width 只是配置值）。
    iw <- xu_tcl_int("image", "width", st$disp)
    # 图像高度。
    ih <- xu_tcl_int("image", "height", st$disp)
    # 尺寸还没准备好就下次再说。
    if (cw <= 1L || ch <= 1L || iw <= 0L || ih <= 0L) return(invisible(FALSE))
    # 需要的缩放比：宽高方向取较小者，保证整幅图都在画布内（等比）。
    fit <- min(cw / iw, ch / ih)
    # 最优分子/分母（Tk 的 zoom/subsample 只能取整数，用 p/q 逼近任意比例）。
    best_p <- 1L
    # 最优分母。
    best_q <- 1L
    # 最优误差。
    best_err <- Inf
    # 在 1~8 的组合里找最接近且不超过 fit 的比例。
    for (p in 1:8) for (q in 1:8) {
      # 候选比例。
      r <- p / q
      # 超过 fit 会溢出画布，直接跳过。
      if (r > fit + 1e-6) next
      # 误差。
      err <- abs(r - fit)
      # 更优就记下。
      if (err < best_err) {
        # 分子。
        best_p <- p
        # 分母。
        best_q <- q
        # 误差。
        best_err <- err
      }
    }
    # 显示宽（缩放后，向下取整保证不超出）。
    dw <- as.integer(iw * best_p / best_q)
    # 显示高。
    dh <- as.integer(ih * best_p / best_q)
    # 居中坐标：画布左上为原点、anchor=nw。
    x <- as.integer((cw - dw) / 2)
    # 居中纵坐标。
    y <- as.integer((ch - dh) / 2)
    # 需要缩放时，先 copy 到一个专用 photo，再显示它。
    if (best_p != 1L || best_q != 1L) {
      # 懒创建缩放用的 photo（整程序只创建一次）。
      if (!nzchar(st$scale_photo)) st$scale_photo <- as.character(tcl("image", "create", "photo"))
      # copy：先放大 p 倍再缩小 q 倍，等价于 p/q 的比例（Tk 只支持整数因子）。
      try(tcl(st$scale_photo, "copy", st$disp, "-zoom", best_p, best_p,
              "-subsample", best_q, best_q), silent = TRUE)
      # 图像条目还没建就建一个，指向缩放后的 photo。
      if (!nzchar(st$item)) {
        # anchor=nw：坐标就是左上角。
        st$item <- as.character(tcl(cv, "create", "image", x, y, "-anchor", "nw",
                                    "-image", st$scale_photo))
      } else {
        # 已有条目：只换图。
        try(tcl(cv, "itemconfigure", st$item, "-image", st$scale_photo), silent = TRUE)
      }
    } else {
      # 1:1 显示，直接用原图，省一次像素拷贝。
      if (!nzchar(st$item)) {
        # 建条目。
        st$item <- as.character(tcl(cv, "create", "image", x, y, "-anchor", "nw",
                                    "-image", st$disp))
      } else {
        # 换图。
        try(tcl(cv, "itemconfigure", st$item, "-image", st$disp), silent = TRUE)
      }
    }
    # 移到居中位置。
    try(tcl(cv, "coords", st$item, x, y), silent = TRUE)
    # 抬到最上层（空状态文字在它下面）。
    try(tcl(cv, "raise", st$item), silent = TRUE)
    # 成功。
    invisible(TRUE)
  }

  # ---- 2.8 播放控制 ----------------------------------------------------------
  # 从 from 秒开始播放。
  xu_app_start <- function(from = 0) {
    # 非视频不播（图片只是重画）。
    if (!isTRUE(st$is_video)) {
      xu_app_redraw_still()
      # 提示。
      xu_app_hint("当前是静态图片，不能播放（可拖列数滑块看不同细节）")
      # 结束。
      return(invisible(FALSE))
    }
    # 用当前列数/帧率/音量重开播放器（内部会清掉旧解码进程）。
    xu_player_open(st$player, st$path, st$columns, st$fps, st$volume)
    # 真正启动解码 + 音频。
    if (!xu_player_start(st$player, from)) {
      # 启动失败通常是找不到 ffmpeg。
      xu_app_hint("播放失败：未找到 ffmpeg 或视频无法解码")
      # 结束。
      return(invisible(FALSE))
    }
    # 标记播放中。
    st$playing <- TRUE
    # 提示当前参数。
    xu_app_hint(sprintf("正在播放：%s（%d 列 / %d fps / 音量 %d）", basename(st$path),
                        st$columns, st$fps, st$volume))
    # 启动轮询循环。
    xu_app_tick()
    # 成功。
    invisible(TRUE)
  }

  # 播放轮询：每次取“最新一帧”渲染，渲染跟不上就自动丢帧。
  xu_app_tick <- function() {
    # 已停止就不再调度。
    if (!isTRUE(st$playing)) return(invisible(FALSE))
    # 取最新一帧（没有新帧返回 NULL）。
    g <- xu_player_next(st$player)
    # 有新帧就渲染显示。
    if (!is.null(g)) xu_app_show_grid(g)
    # 当前播放位置。
    pos <- xu_player_position(st$player)
    # 到达结尾就自动停止并回到开头（时长未知时不做这个判断）。
    if (st$info$duration > 0 && pos >= st$info$duration - 0.08) {
      # 停止。
      xu_app_stop(rewind = TRUE)
      # 提示。
      xu_app_hint("播放结束（已回到开头）")
      # 结束循环。
      return(invisible(TRUE))
    }
    # 更新进度提示。
    xu_app_hint(sprintf("播放中：%s / %s（%s）", xu_fmt_time(pos), xu_fmt_time(st$info$duration),
                        basename(st$path)))
    # 20ms 后再来一轮（渲染一帧约几十毫秒，这里给界面留出刷新时间）。
    xu_tcl_after(20L, xu_app_tick)
    # 成功。
    invisible(TRUE)
  }

  # 播放/暂停切换。
  xu_app_toggle_play <- function() {
    # 正在播放 → 暂停。
    if (isTRUE(st$playing)) {
      # 记住位置。
      st$offset <- xu_player_position(st$player)
      # 停掉解码与音频。
      xu_player_stop(st$player)
      # 标记暂停。
      st$playing <- FALSE
      # 提示。
      xu_app_hint(sprintf("已暂停在 %s（空格继续）", xu_fmt_time(st$offset)))
      # 结束。
      return(invisible(FALSE))
    }
    # 没打开文件就提示。
    if (!nzchar(st$path)) {
      xu_app_hint("请先打开视频或图片")
      # 结束。
      return(invisible(FALSE))
    }
    # 从记忆位置继续。
    xu_app_start(from = st$offset)
  }

  # 停止播放。
  xu_app_stop <- function(rewind = TRUE) {
    # 杀掉解码/音频进程并删临时 raw 文件。
    xu_player_stop(st$player)
    # 标记不在播放。
    st$playing <- FALSE
    # 需要回到开头就清位置。
    if (isTRUE(rewind)) st$offset <- 0
    # 无返回值。
    invisible(TRUE)
  }

  # 静态画面重画（图片模式、或视频暂停时改参数）。
  xu_app_redraw_still <- function() {
    # 没文件就不画。
    if (!nzchar(st$path)) return(invisible(FALSE))
    # 按当前列数重算行数。
    st$rows <- xu_row_count(st$info$width, st$info$height, st$columns)
    # 重新解码一帧（图片即整张图，视频是第一帧）。
    st$grid <- xu_load_media_grid(st$path, st$columns, st$rows)
    # 解码失败保持上一帧。
    if (is.null(st$grid)) return(invisible(FALSE))
    # 渲染显示。
    xu_app_show_grid(st$grid)
    # 成功。
    invisible(TRUE)
  }

  # ---- 2.9 滑块防抖后的应用 --------------------------------------------------
  # 应用新的列数。
  xu_app_apply_columns <- function() {
    # 没有待生效值就不做事。
    if (is.null(st$pending_cols)) return(invisible(FALSE))
    # 新列数。
    v <- as.integer(st$pending_cols)
    # 清标记（避免重复应用）。
    st$pending_cols <- NULL
    # 没变化就不重做。
    if (identical(v, st$columns)) return(invisible(FALSE))
    # 记住播放位置（重启解码后从同一处继续）。
    pos <- if (isTRUE(st$playing)) xu_player_position(st$player) else st$offset
    # 更新列数。
    st$columns <- v
    # 更新行数。
    st$rows <- xu_row_count(st$info$width, st$info$height, st$columns)
    # 有文件才需要重画。
    if (nzchar(st$path) && st$rows > 0L) {
      # 播放中：重启解码让新列数立即生效。
      if (isTRUE(st$playing)) xu_app_start(from = pos) else xu_app_redraw_still()
    }
    # 提示。
    xu_app_hint(sprintf("列数已切换为 %d（输出 %d×%d）", st$columns, st$out_w, st$out_h))
    # 成功。
    invisible(TRUE)
  }

  # 应用新的帧率。
  xu_app_apply_fps <- function() {
    # 没有待生效值就返回。
    if (is.null(st$pending_fps)) return(invisible(FALSE))
    # 新帧率。
    v <- as.integer(st$pending_fps)
    # 清标记。
    st$pending_fps <- NULL
    # 没变化就不处理。
    if (identical(v, st$fps)) return(invisible(FALSE))
    # 记住位置。
    pos <- if (isTRUE(st$playing)) xu_player_position(st$player) else st$offset
    # 更新帧率。
    st$fps <- v
    # 播放中重启解码才能换帧率。
    if (isTRUE(st$playing)) xu_app_start(from = pos)
    # 提示。
    xu_app_hint(sprintf("帧率已切换为 %d fps", st$fps))
    # 成功。
    invisible(TRUE)
  }

  # ---- 2.10 保存与导出（当前画面） ------------------------------------------
  # 保存当前字符画为 PNG。
  xu_app_save_png <- function() {
    # 没有画面就没法保存。
    if (is.null(st$grid) || st$rows <= 0L) {
      xu_app_hint("没有可保存的画面，请先打开视频或图片")
      # 弹框。
      tkmessageBox(title = "提示", message = "没有可保存的画面。", icon = "info", type = "ok")
      # 结束。
      return(invisible(FALSE))
    }
    # 让用户选路径，默认文件名带 _ascii 后缀（与原版一致）。
    f <- tclvalue(tkgetSaveFile(
      initialfile = paste0(tools::file_path_sans_ext(basename(st$path)), "_ascii.png"),
      defaultextension = ".png",
      filetypes = "{{PNG 图片} {.png}} {{JPEG 图片} {.jpg .jpeg}} {{所有文件} {*.*}}"))
    # 用户取消。
    if (!nzchar(f)) return(invisible(FALSE))
    # 没写扩展名时补 .png。
    ext <- tolower(tools::file_ext(f))
    if (!nzchar(ext)) { f <- paste0(f, ".png"); ext <- "png" }
    # 用当前网格重新渲染一张（保证保存的就是屏幕上看到的）。
    art <- xu_render_grid(st$grid, st$columns, st$rows, xu_cell_w, xu_cell_h, st$fill)
    # JPEG：R 自带设备只能写 PNG，先写临时 PNG 再调用随包 ffmpeg 转码。
    if (ext %in% c("jpg", "jpeg")) {
      tmp <- tempfile(fileext = ".png")
      okp <- xu_save_png(art, tmp, xu_find_ffmpeg())
      ff <- xu_find_ffmpeg()
      ok <- FALSE
      if (isTRUE(okp) && nzchar(ff)) {
        # -q:v 2 为高质量 JPEG；-y 覆盖用户已确认的目标文件。
        system2(ff, c("-hide_banner", "-v", "error", "-y", "-i", shQuote(tmp),
                      "-q:v", "2", shQuote(f)), stdout = FALSE, stderr = FALSE)
        ok <- file.exists(f) && file.size(f) > 100
      }
      unlink(tmp)
    } else {
      # 写 PNG：优先 PPM→ffmpeg，没有 ffmpeg 时退回 R 的 png() 设备。
      ok <- xu_save_png(art, f, xu_find_ffmpeg())
    }
    # 成功后提示路径。
    if (isTRUE(ok)) {
      xu_app_hint(paste0("已保存 ", toupper(ext), "：", f))
    } else {
      # 失败提示。
      xu_app_hint("保存失败（检查路径、权限与 ffmpeg）")
      # 弹框。
      tkmessageBox(title = "保存失败", message = "保存图片失败，请检查路径与权限。",
                   icon = "error", type = "ok")
    }
    # 返回结果。
    invisible(ok)
  }

  # 导出当前画面为 TXT 字符画。
  xu_app_export_text <- function() {
    # 没有画面不能导。
    if (is.null(st$grid) || st$rows <= 0L) {
      xu_app_hint("没有可导出的画面")
      # 弹框。
      tkmessageBox(title = "提示", message = "没有可导出的画面。", icon = "info", type = "ok")
      # 结束。
      return(invisible(FALSE))
    }
    # 选路径。
    f <- tclvalue(tkgetSaveFile(
      initialfile = paste0(tools::file_path_sans_ext(basename(st$path)), "_ascii.txt"),
      defaultextension = ".txt",
      filetypes = "{{文本文件} {.txt}} {{所有文件} {*.*}}"))
    # 取消。
    if (!nzchar(f)) return(invisible(FALSE))
    # 网格 → 文本。
    txt <- xu_text_art_grid(st$grid, st$columns, st$rows)
    # 空文本说明失败。
    if (!nzchar(txt)) {
      xu_app_hint("TXT 内容为空，导出取消")
      # 结束。
      return(invisible(FALSE))
    }
    # 二进制写，避免 Windows 文本模式把 \n 变成 \r\n（字符画里不能有 \r）。
    con <- file(f, open = "wb")
    # 写入字节。
    writeBin(charToRaw(txt), con)
    # 关闭。
    close(con)
    # 提示。
    xu_app_hint(paste0("已导出 TXT：", f))
    # 成功。
    invisible(TRUE)
  }

  # ---- 2.11 导出视频对话框 --------------------------------------------------
  xu_app_export_dialog <- function() {
    # 必须先打开视频（图片没有帧序列）。
    if (!nzchar(st$path) || !isTRUE(st$is_video)) {
      tkmessageBox(title = "提示", message = "请先打开一个视频文件，再导出字符视频。",
                   icon = "info", type = "ok")
      # 结束。
      return(invisible(FALSE))
    }
    # 保存源信息（对话框里显示）。
    info <- st$info
    # 记录导出前是否在播放（导出结束后恢复）。
    was_playing <- isTRUE(st$playing)
    # 先暂停，避免两个解码进程抢 CPU。
    if (was_playing) xu_app_toggle_play()
    # 新建对话框。
    dlg <- tktoplevel()
    # 标题。
    tkwm.title(dlg, "导出字符视频 · 徐某")
    # 尺寸。
    tkwm.geometry(dlg, "620x560")
    # 模态：抓住事件，防止误操作主窗口。
    try(tkgrab.set(dlg), silent = TRUE)

    # 输出路径变量：默认与源视频同目录、同主名 + _ascii.mp4。
    var_out <- tclVar(file.path(dirname(st$path),
                                paste0(tools::file_path_sans_ext(basename(st$path)), "_ascii.mp4")))
    # 编码格式。
    var_codec <- tclVar("H.264")
    # 封装格式。
    var_container <- tclVar("MP4")
    # 帧率（跟随主界面）。
    var_fps <- tclVar(as.character(st$fps))
    # 列数（跟随主界面）。
    var_cols <- tclVar(as.character(st$columns))
    # 质量三档。
    var_quality <- tclVar("中（质量/体积平衡）")
    # GPU 加速选择。
    var_gpu <- tclVar("自动（先用显卡，失败回退 CPU）")
    # 保留音频。
    var_audio <- tclVar("1")
    # 背景填充（跟随主界面）。
    var_fill2 <- tclVar(if (isTRUE(st$fill)) "1" else "0")

    # 统一的“说明 + 控件”行构造器。
    # 注意：控件必须用“行容器”当父窗口创建，否则 pack 会把它排到对话框自己的
    # 布局队列里，界面会变成一列斜着走的控件（这是本版本真实踩过的坑）。
    mkrow <- function(label, factory) {
      # 行容器。
      row <- tkframe(dlg)
      # 整行填满。
      tkpack(row, fill = "x", padx = 10, pady = 3)
      # 左侧说明（固定宽度对齐）。
      tkpack(tklabel(row, text = label, width = 14L, anchor = "w"), side = "left")
      # 用行容器当父窗口创建控件。
      widget <- factory(row)
      # 右侧控件占满剩余宽度。
      tkpack(widget, side = "left", fill = "x", expand = TRUE)
      # 返回控件（后续可能要读/改）。
      widget
    }

    # 输出路径行（输入框 + 浏览按钮）。
    row_out <- tkframe(dlg)
    # 整行。
    tkpack(row_out, fill = "x", padx = 10, pady = 3)
    # 说明。
    tkpack(tklabel(row_out, text = "输出文件", width = 14L, anchor = "w"), side = "left")
    # 输入框。
    ent_out <- tkentry(row_out, textvariable = var_out)
    # 占满。
    tkpack(ent_out, side = "left", fill = "x", expand = TRUE)
    # 浏览按钮。
    btn_browse <- tkbutton(row_out, text = "浏览…", command = function() {
      # 选保存路径。
      f <- tclvalue(tkgetSaveFile(initialfile = tclvalue(var_out), defaultextension = ".mp4",
                                  filetypes = "{{MP4 视频} {.mp4}} {{Matroska 视频} {.mkv}} {{所有文件} {*.*}}"))
      # 选了才写回输入框。
      if (nzchar(f)) tclvalue(var_out) <- f
    })
    # 靠右留边距。
    tkpack(btn_browse, side = "left", padx = 4)

    # 编码格式（H.264 / HEVC）。
    cb_codec <- mkrow("编码格式", function(parent) {
      # 只读下拉框。
      ttkcombobox(parent, textvariable = var_codec, values = c("H.264", "HEVC"),
                  state = "readonly", width = 16L)
    })
    # 封装格式（MP4 / MKV）。
    cb_container <- mkrow("封装格式", function(parent) {
      # 只读下拉框。
      ttkcombobox(parent, textvariable = var_container, values = c("MP4", "MKV"),
                  state = "readonly", width = 16L)
    })
    # 帧率 1~60。
    sp_fps <- mkrow("帧率 fps", function(parent) {
      # 数字微调框。
      ttkspinbox(parent, from = 1L, to = 60L, textvariable = var_fps, width = 8L)
    })
    # 列数 10~800。
    sp_cols <- mkrow("字符列数", function(parent) {
      # 数字微调框。
      ttkspinbox(parent, from = xu_min_columns, to = xu_max_columns,
                 textvariable = var_cols, width = 8L)
    })
    # 质量三档。
    cb_quality <- mkrow("质量", function(parent) {
      # 只读下拉框。
      ttkcombobox(parent, textvariable = var_quality, width = 26L, state = "readonly",
                  values = c("高（文件最大）", "中（质量/体积平衡）", "低（体积最小）"))
    })
    # GPU 加速。
    cb_gpu <- mkrow("GPU 编码", function(parent) {
      # 只读下拉框（显卡编码器不可用时程序会自动回退 CPU）。
      ttkcombobox(parent, textvariable = var_gpu, width = 26L, state = "readonly",
                  values = c("自动（先用显卡，失败回退 CPU）", "只用 CPU（最稳）",
                             "NVENC（NVIDIA）", "QSV（Intel）", "AMF（AMD）"))
    })
    # 复选框行：保留音频 + 背景填充。
    row_chk <- tkframe(dlg)
    # 整行。
    tkpack(row_chk, fill = "x", padx = 10, pady = 3)
    # 保留音频（apad 补静音后由视频长度收尾）。
    chk_audio <- tkcheckbutton(row_chk, text = "保留音频（apad 补静音）", variable = var_audio)
    # 靠左。
    tkpack(chk_audio, side = "left")
    # 背景填充。
    chk_fill2 <- tkcheckbutton(row_chk, text = "背景填充", variable = var_fill2)
    # 靠左。
    tkpack(chk_fill2, side = "left", padx = 10)

    # 源信息与预计输出尺寸。
    preview_rows <- xu_row_count(info$width, info$height, as.integer(xu_tcl_num(var_cols)))
    # 信息标签（自动折行）。
    lbl_src <- tklabel(dlg, justify = "left", anchor = "w", wraplength = 580L,
                       text = sprintf("源：%s  %d×%d  %.2f 秒  %s\n预计输出：%d×%d（列数×4，行数×8）",
                                      basename(st$path), info$width, info$height, info$duration,
                                      if (isTRUE(info$has_audio)) "含音轨" else "无音轨",
                                      as.integer(xu_tcl_num(var_cols)) * xu_cell_w,
                                      preview_rows * xu_cell_h))
    # 占一行。
    tkpack(lbl_src, fill = "x", padx = 10, pady = 6)

    # ffmpeg 状态。
    ff_path <- xu_find_ffmpeg()
    # 状态标签。
    lbl_ff <- tklabel(dlg, justify = "left", anchor = "w", wraplength = 580L,
                      text = paste0("ffmpeg：", if (nzchar(ff_path)) ff_path else "未找到（用右侧按钮手动定位）"))
    # 占一行。
    tkpack(lbl_ff, fill = "x", padx = 10)
    # “定位 ffmpeg”按钮。
    btn_locate <- tkbutton(dlg, text = "定位 ffmpeg…", command = function() {
      # 选 exe。
      f <- tclvalue(tkgetOpenFile(title = "选择 ffmpeg.exe",
                                  filetypes = "{{可执行文件} {.exe}} {{所有文件} {*.*}}"))
      # 取消就返回。
      if (!nzchar(f)) return(invisible(NULL))
      # 校验：跑一次 -version。
      r <- xu_run(f, c("-version"), timeout = 15)
      # 不是 ffmpeg 就提示。
      if (!identical(r$status, 0L)) {
        tkmessageBox(title = "无效", message = "这个文件不是可用的 ffmpeg。", icon = "error", type = "ok")
        # 结束。
        return(invisible(NULL))
      }
      # 记住到环境变量（本次运行内所有查找都会优先用它）。
      Sys.setenv(XU_FFMPEG = dirname(f))
      # 更新显示。
      try(tkconfigure(lbl_ff, text = paste0("ffmpeg：", f)), silent = TRUE)
      # 状态栏提示。
      xu_app_hint(paste0("已定位 ffmpeg：", f))
    })
    # 靠左。
    tkpack(btn_locate, anchor = "w", padx = 10, pady = 2)

    # 分隔线。
    sep_d <- tkframe(dlg, height = 1L, background = "#a0a0a0")
    # 整行。
    tkpack(sep_d, fill = "x", padx = 10, pady = 6)
    # 进度条。
    pb <- ttkprogressbar(dlg, length = 560L, mode = "determinate", maximum = 100L)
    # 整行。
    tkpack(pb, fill = "x", padx = 10, pady = 4)
    # 进度文字。
    lbl_prog <- tklabel(dlg, text = "就绪：点「开始导出」", anchor = "w", justify = "left",
                        wraplength = 580L)
    # 整行。
    tkpack(lbl_prog, fill = "x", padx = 10)
    # 按钮行。
    row_btn <- tkframe(dlg)
    # 整行。
    tkpack(row_btn, fill = "x", padx = 10, pady = 8)
    # 开始按钮。
    btn_start <- tkbutton(row_btn, text = "开始导出")
    # 靠左。
    tkpack(btn_start, side = "left")
    # 取消/关闭按钮。
    btn_cancel <- tkbutton(row_btn, text = "取消 / 关闭")
    # 靠右。
    tkpack(btn_cancel, side = "right")

    # 对话框内部状态。
    dlg_state <- new.env(parent = emptyenv())
    # 是否正在导出。
    dlg_state$busy <- FALSE

    # 关窗口：释放模态后销毁。
    close_dlg <- function() {
      # 释放 grab。
      try(tkgrab.release(dlg), silent = TRUE)
      # 销毁。
      tkdestroy(dlg)
    }

    # 绑定 WM_DELETE_WINDOW。
    tcl("wm", "protocol", dlg, "WM_DELETE_WINDOW", function() close_dlg())

    # 把界面上的文字翻译成导出配置。
    build_cfg <- function() {
      # GPU 文字映射。
      gpu_txt <- tclvalue(var_gpu)
      # 默认自动。
      gpu <- "auto"
      # NVIDIA。
      if (grepl("NVENC", gpu_txt, fixed = TRUE)) gpu <- "nvenc"
      # Intel。
      if (grepl("QSV", gpu_txt, fixed = TRUE)) gpu <- "qsv"
      # AMD。
      if (grepl("AMF", gpu_txt, fixed = TRUE)) gpu <- "amf"
      # 强制 CPU。
      if (grepl("CPU", gpu_txt, fixed = TRUE)) gpu <- "cpu"
      # 质量文字 → 0/1/2。
      q_txt <- tclvalue(var_quality)
      # 默认中。
      quality <- 1L
      # 高。
      if (grepl("^高", q_txt)) quality <- 0L
      # 低。
      if (grepl("^低", q_txt)) quality <- 2L
      # 组装配置。
      list(input = st$path, output = tclvalue(var_out),
           columns = as.integer(xu_tcl_num(var_cols)), fps = as.integer(xu_tcl_num(var_fps)),
           gpu = gpu, hevc = identical(tclvalue(var_codec), "HEVC"), quality = quality,
           fill = identical(as.integer(xu_tcl_num(var_fill2)), 1L),
           mkv = identical(tclvalue(var_container), "MKV"),
           audio = identical(as.integer(xu_tcl_num(var_audio)), 1L))
    }

    # 进度回调：刷新进度条 + 文字，并处理界面事件（否则“取消”点不动）。
    on_progress <- function(done, total, msg) {
      # 百分比。
      pct <- if (total > 0) min(100, floor(done * 100 / total)) else 0L
      # 写进度条。
      try(tcl(as.character(pb), "configure", "-value", as.character(pct)), silent = TRUE)
      # 写文字。
      try(tkconfigure(lbl_prog, text = sprintf("[%d%%] %s", pct, msg)), silent = TRUE)
      # 处理事件（关键：不写进度条不会重绘、按钮也点不动）。
      try(tcl("update"), silent = TRUE)
    }

    # 取消回调。
    on_cancel <- function() isTRUE(st$cancel)

    # 开始导出。
    start_export <- function() {
      # 正在导出就忽略重复点击。
      if (isTRUE(dlg_state$busy)) return(invisible(NULL))
      # 读配置。
      cfg <- build_cfg()
      # 输出路径不能为空。
      if (!nzchar(cfg$output)) {
        tkmessageBox(title = "提示", message = "请填写输出文件路径。", icon = "info", type = "ok")
        # 结束。
        return(invisible(NULL))
      }
      # 标记忙碌、复位取消标志。
      dlg_state$busy <- TRUE
      # 复位取消。
      st$cancel <- FALSE
      # 禁用开始按钮。
      try(tkconfigure(btn_start, state = "disabled"), silent = TRUE)
      # 提示准备中。
      try(tkconfigure(lbl_prog, text = "正在准备导出…"), silent = TRUE)
      # 先刷一次界面。
      try(tcl("update"), silent = TRUE)
      # 执行导出，错误与取消都在这里兜住。
      res <- tryCatch(
        # 真正的导出（流式管道 + 长视频校验）。
        xu_export_video(cfg, on_progress, on_cancel),
        # 用户取消。
        xu_cancel = function(e) {
          # 文字提示。
          try(tkconfigure(lbl_prog, text = "已取消导出（临时文件已删除）"), silent = TRUE)
          # 状态栏。
          xu_app_hint("已取消导出（没有留下半成品）")
          # 返回 NULL。
          NULL
        },
        # 其它错误。
        error = function(e) {
          # 显示原因。
          try(tkconfigure(lbl_prog, text = paste0("导出失败：", conditionMessage(e))), silent = TRUE)
          # 弹框。
          tkmessageBox(title = "导出失败", message = conditionMessage(e), icon = "error", type = "ok")
          # 状态栏。
          xu_app_hint("导出失败（详见提示框）")
          # 返回 NULL。
          NULL
        }
      )
      # 恢复按钮。
      try(tkconfigure(btn_start, state = "normal"), silent = TRUE)
      # 结束忙碌状态。
      dlg_state$busy <- FALSE
      # 成功收尾。
      if (!is.null(res)) {
        # 进度条拉满。
        try(tcl(as.character(pb), "configure", "-value", "100"), silent = TRUE)
        # 文字提示（帧数 + 编码器）。
        try(tkconfigure(lbl_prog, text = sprintf("导出完成：%s（%s 帧，编码器 %s）",
                                                 basename(res$path),
                                                 format(res$frames, scientific = FALSE),
                                                 res$encoder)), silent = TRUE)
        # 状态栏提示最终路径。
        xu_app_hint(paste0("导出完成：", res$path))
        # 弹框告知最终路径（同名时会自动加 _1）。
        tkmessageBox(title = "导出完成",
                     message = paste0("已导出：\n", res$path, "\n\n帧数：", res$frames,
                                      "\n编码器：", res$encoder),
                     icon = "info", type = "ok")
      }
      # 无返回值。
      invisible(NULL)
    }

    # 绑定开始按钮。
    tkconfigure(btn_start, command = start_export)
    # 绑定取消按钮。
    tkconfigure(btn_cancel, command = function() {
      # 导出中：置取消标志，让导出循环杀进程并删临时文件。
      if (isTRUE(dlg_state$busy)) {
        # 置标志。
        st$cancel <- TRUE
        # 提示。
        try(tkconfigure(lbl_prog, text = "正在取消…（结束 ffmpeg 并删除临时文件）"), silent = TRUE)
        # 结束。
        return(invisible(NULL))
      }
      # 关闭对话框。
      close_dlg()
      # 之前在播放就接着播。
      if (was_playing) xu_app_toggle_play()
    })
    # 模态等待窗口关闭。
    tkwait.window(dlg)
    # 无返回值。
    invisible(NULL)
  }

  # ---- 2.12 关于对话框 ------------------------------------------------------
  xu_app_about <- function() {
    # 新窗口。
    dlg <- tktoplevel()
    # 标题。
    tkwm.title(dlg, "关于 · 徐某 ASCII 视频渲染器")
    # 尺寸。
    tkwm.geometry(dlg, "600x440")
    # 标题行（加粗一点）。
    tkpack(tklabel(dlg, text = paste0("徐某 ASCII 视频渲染器  ", xu_style_name())),
           anchor = "w", padx = 12, pady = 8)
    # 只读文本框，可滚动看长文本。
    txt <- tktext(dlg, width = 64L, height = 17L, wrap = "word")
    # 填满。
    tkpack(txt, fill = "both", expand = TRUE, padx = 12)
    # 写入说明（state 必须是 normal 才能写）。
    tkinsert(txt, "end", xu_style_detail())
    # 设为只读。
    tkconfigure(txt, state = "disabled")
    # 关闭按钮。
    tkpack(tkbutton(dlg, text = "关闭", command = function() tkdestroy(dlg)),
           anchor = "e", padx = 12, pady = 8)
    # 无返回值。
    invisible(NULL)
  }

  # ---- 2.13 菜单 -------------------------------------------------------------
  # 菜单条。
  menubar <- tkmenu(tt, tearoff = FALSE)
  # 绑定到窗口。
  tkconfigure(tt, menu = menubar)
  # 四个菜单。
  m_file <- tkmenu(menubar, tearoff = FALSE)
  # 播放菜单。
  m_play <- tkmenu(menubar, tearoff = FALSE)
  # 视图菜单。
  m_view <- tkmenu(menubar, tearoff = FALSE)
  # 帮助菜单。
  m_help <- tkmenu(menubar, tearoff = FALSE)
  # 挂到菜单条。
  tkadd(menubar, "cascade", label = "文件", menu = m_file)
  # 播放。
  tkadd(menubar, "cascade", label = "播放", menu = m_play)
  # 视图。
  tkadd(menubar, "cascade", label = "视图", menu = m_view)
  # 帮助。
  tkadd(menubar, "cascade", label = "帮助", menu = m_help)
  # 文件 → 打开。
  tkadd(m_file, "command", label = "打开视频 / 图片…", accelerator = "Ctrl+O",
        command = function() xu_app_open_dialog())
  # 文件 → 保存当前字符画。
  tkadd(m_file, "command", label = "保存当前字符画 PNG…", accelerator = "Ctrl+S",
        command = function() xu_app_save_png())
  # 文件 → 导出字符视频。
  tkadd(m_file, "command", label = "导出字符视频…", accelerator = "Ctrl+E",
        command = function() xu_app_export_dialog())
  # 文件 → 导出 TXT。
  tkadd(m_file, "command", label = "导出 TXT 字符画…", accelerator = "Ctrl+T",
        command = function() xu_app_export_text())
  # 文件 → 分隔线。
  tkadd(m_file, "separator")
  # 文件 → 退出。
  tkadd(m_file, "command", label = "退出", accelerator = "Ctrl+Q",
        command = function() {
          # 先停播放再关窗。
          xu_app_stop()
          # 删临时 PPM。
          unlink(st$ppm)
          # 销毁主窗口，结束事件循环。
          tkdestroy(tt)
        })
  # 播放 → 播放/暂停。
  tkadd(m_play, "command", label = "播放 / 暂停", accelerator = "空格",
        command = function() xu_app_toggle_play())
  # 播放 → 停止。
  tkadd(m_play, "command", label = "停止（回到开头）",
        command = function() xu_app_stop(rewind = TRUE))
  # 视图 → 控制面板显隐。
  tkadd(m_view, "command", label = "显示 / 隐藏控制面板", command = function() {
    # 已显示：从布局里移除（控件本身还在，可以再显示回来）。
    if (isTRUE(st$panel_visible)) {
      # 移除布局。
      tkpack.forget(st$panel)
      # 记状态。
      st$panel_visible <- FALSE
    } else {
      # 重新贴右显示。
      tkpack(st$panel, side = "right", fill = "y", padx = 4, pady = 4)
      # 记状态。
      st$panel_visible <- TRUE
    }
  })
  # 帮助 → 关于。
  tkadd(m_help, "command", label = "关于（版本说明）", command = function() xu_app_about())

  # ---- 2.14 快捷键 -----------------------------------------------------------
  # Ctrl+O 打开。
  tcl("bind", tt, "<Control-o>", function() xu_app_open_dialog())
  # Ctrl+S 保存 PNG。
  tcl("bind", tt, "<Control-s>", function() xu_app_save_png())
  # Ctrl+E 导出视频。
  tcl("bind", tt, "<Control-e>", function() xu_app_export_dialog())
  # Ctrl+T 导出 TXT。
  tcl("bind", tt, "<Control-t>", function() xu_app_export_text())
  # Ctrl+Q 退出。
  tcl("bind", tt, "<Control-q>", function() {
    # 停播放。
    xu_app_stop()
    # 销毁窗口。
    tkdestroy(tt)
  })
  # 空格播放/暂停；焦点在输入框里时不要抢按键。
  tcl("bind", tt, "<space>", function() {
    # 取当前焦点控件的类名，输入类控件直接放行。
    cls <- tryCatch(tclvalue(tcl("winfo", "class", tcl("focus"))), error = function(e) "")
    # 输入框/文本框里不触发播放。
    if (cls %in% c("Entry", "TEntry", "TSpinbox", "Text", "TCombobox")) return(invisible(NULL))
    # 其它情况触发播放/暂停。
    xu_app_toggle_play()
  })

  # ---- 2.15 画布尺寸变化：重新等比布局 --------------------------------------
  tcl("bind", cv, "<Configure>", function() {
    # 画布当前宽高。
    cw <- xu_tcl_int("winfo", "width", cv)
    # 画布高度。
    ch <- xu_tcl_int("winfo", "height", cv)
    # 空状态文字始终待在画布中心。
    try(tcl(cv, "coords", st$empty, as.integer(cw / 2), as.integer(ch / 2)), silent = TRUE)
    # 有图像就重新算缩放。
    if (nzchar(st$disp)) xu_app_place_image()
  })

  # ---- 2.16 拖放 / 路径输入 --------------------------------------------------
  # Tcl/Tk 原生不支持拖放，需要 tkdnd 扩展（R 自带 Tk 一般没有）。
  # 有就绑定拖放；没有就提供一个“粘贴路径回车打开”的入口，功能不缺失。
  dnd_ok <- tryCatch({
    # package require 成功会返回版本号。
    v <- tclvalue(tcl("package", "require", "tkdnd"))
    # 非空即成功。
    nzchar(v)
  }, error = function(e) FALSE)
  # 绑定 tkdnd。
  if (isTRUE(dnd_ok)) {
    # 注册为拖放目标（DND_Files 表示接收文件列表）。
    try(tcl("tkdnd::drop_target", "register", tt, "DND_Files"), silent = TRUE)
    # 事件脚本：把 %D（文件列表）存到 Tcl 变量里。这一步纯 Tcl 完成，
    # 因为 Tk 的事件替换串 %D 没法直接传给 R 回调。
    try(tcl("bind", tt, "<<Drop:DND_Files>>", "set ::xu_drop %D"), silent = TRUE)
    # R 侧用轻量轮询取走变量内容并打开文件（每 300ms 一次，开销可以忽略）。
    xu_drop_poll <- function() {
      # 取变量（可能为空串）。
      raw <- tryCatch(tclvalue(tcl("set", "::xu_drop")), error = function(e) "")
      # 有内容就处理。
      if (nzchar(raw)) {
        # 处理完立刻清空，避免重复打开。
        try(tcl("set", "::xu_drop", ""), silent = TRUE)
        # 去掉花括号后按空格切成文件列表。
        files <- strsplit(gsub("[{}]", "", raw), " ", fixed = TRUE)[[1]]
        # 打开第一个存在的文件。
        for (p in files) {
          # 存在才打开。
          if (nzchar(p) && file.exists(p)) {
            # 打开。
            xu_app_open(p)
            # 只处理第一个。
            break
          }
        }
      }
      # 300ms 后再查一次。
      xu_tcl_after(300L, xu_drop_poll)
    }

    # 首次初始化变量并启动轮询。
    try(tcl("set", "::xu_drop", ""), silent = TRUE)
    # 启动。
    xu_tcl_after(500L, xu_drop_poll)
  } else {
    # 面板底部：路径输入框（粘贴路径 + 回车）。
    row_drop <- tkframe(st$panel)
    # 整行。
    tkpack(row_drop, fill = "x", padx = 6, pady = 2)
    # 说明文字。
    tkpack(tklabel(row_drop, text = "拖入/粘贴路径回车打开：", anchor = "w"),
           fill = "x")
    # 路径变量。
    var_drop <- tclVar("")
    # 输入框。
    ent_drop <- tkentry(row_drop, textvariable = var_drop)
    # 填满。
    tkpack(ent_drop, fill = "x")
    # 回车打开。
    tcl("bind", ent_drop, "<Return>", function() {
      # 取路径。
      p <- tclvalue(var_drop)
      # 存在才打开。
      if (nzchar(p) && file.exists(p)) xu_app_open(p) else xu_app_hint("路径不存在")
    })
  }

  # ---- 2.17 关闭窗口收尾 ----------------------------------------------------
  tcl("wm", "protocol", tt, "WM_DELETE_WINDOW", function() {
    # 停播放、删临时文件。
    xu_app_stop()
    # 删预览 PPM。
    unlink(st$ppm)
    # 销毁窗口（结束 tkwait）。
    tkdestroy(tt)
  })

  # ---- 2.18 启动 ------------------------------------------------------------
  # 命令行给了文件就直接打开。
  if (!is.null(initial_file) &&
    nzchar(initial_file) &&
    file.exists(initial_file)) {
    # 先提示。
    xu_app_hint(paste0("正在打开：", basename(initial_file)))
    # 打开。
    xu_app_open(initial_file)
  } else {
    # 空状态：刷新一下状态栏。
    xu_app_info()
  }
  # 让界面把初始状态画出来。
  try(tcl("update", "idletasks"), silent = TRUE)
  # 进入 Tk 事件循环，直到窗口销毁。
  tkwait.window(tt)
  # 退出前再清理一次。
  unlink(st$ppm)
  # 返回。
  invisible(TRUE)
}
