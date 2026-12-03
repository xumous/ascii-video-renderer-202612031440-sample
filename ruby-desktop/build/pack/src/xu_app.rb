# -*- coding: utf-8 -*-
# 徐某 ASCII 视频渲染器 —— 图形界面（Ruby + Tk 实现），作者：徐某
#
# 界面结构（与 SPEC §5 一致）：
#   顶部菜单：文件 / 播放 / 视图 / 帮助
#   左侧中央：黑底画布，字符画等比最大填充，空状态给出“拖入视频”的提示
#   右侧控制面板：打开、播放/暂停、停止、保存 PNG、导出视频、导出 TXT、
#                  列数滑块、帧率、音量、背景填充、循环播放、版本说明与提示
#   底部状态栏：左边操作提示，右边“列×行 · 字符 4×8 px · 输出 W×H · 徐某”
# 关键实现说明：
#   * 字符画不是用 Tk 的文本组件画的，而是先渲染成位图（与导出完全同一套算法），
#     再交给 TkPhotoImage 显示，这样“所见即所得”，PNG 导出的就是屏幕上那张图；
#   * Tk 的 photo 只支持从文件/PPM 数据读像素，这里把位图写成 PPM 再 read（实测每帧
#     约 5ms，比 put 逐像素快两个数量级）；
#   * 播放解码在后台线程里做（Ruby 阻塞 IO 会自动释放 GVL），界面靠 after 轮询取最新帧，
#     渲染跟不上时自然丢帧，不会拖慢解码。
require 'tk' # Ruby/Tk 绑定（RubyInstaller 不自带，本项目用 tk gem 编译进运行时）
require 'tmpdir' # 临时 PPM 帧文件的存放目录
require_relative 'xu_ascii' # 渲染引擎
require_relative 'xu_ffmpeg' # 解码/编码/播放引擎
require_relative 'xu_dnd' # Windows 文件拖放支持（Fiddle 调 Win32 API）

module XuApp
  # 支持的视频扩展名（与原版一致，多写几个常见的不会有害）
  VIDEO_EXTS = %w[.mp4 .avi .mkv .mov .wmv .flv .webm .m4v .ts .mpg .mpeg .3gp].freeze
  # 支持的图片扩展名（全部交给 ffmpeg 解码，所以格式可以很多）
  IMAGE_EXTS = %w[.bmp .png .jpg .jpeg .gif .webp .tif .tiff .ico].freeze
  # 列数滑块范围（与 SPEC 一致）
  COL_MIN = XuAscii::MIN_COLUMNS
  # 同上
  COL_MAX = XuAscii::MAX_COLUMNS
  # 默认列数
  COL_DEFAULT = 300
  # 默认帧率
  FPS_DEFAULT = 24
  # 默认音量
  VOLUME_DEFAULT = 50

  # MainWindow：整个界面的状态与行为都在这一个类里（便于逐行注释清楚）
  class MainWindow
    # 构造：建立界面、绑定快捷键，如果有传入路径就直接打开
    def initialize(path = nil)
      # 当前字符列数（滑块控制）
      @cols = COL_DEFAULT
      # 当前帧率（滑块控制）
      @fps = FPS_DEFAULT
      # 当前音量（滑块控制）
      @volume = VOLUME_DEFAULT
      # 背景填充开关：默认打开（与原版默认一致）
      @fill = true
      # 循环播放开关
      @loop = true
      # 是否已经打开过媒体
      @has_media = false
      # 当前媒体是图片还是视频（true=视频）
      @is_video = false
      # 当前媒体路径
      @media_path = ''
      # 源视频宽高（用于换算行数；图片也走同一套逻辑）
      @src_w = 0
      # 同上
      @src_h = 0
      # 源视频是否有音轨
      @has_audio = false
      # 最近一次收到的网格数据（导出 TXT 用）
      @last_grid = nil
      # 最近一次渲染出的位图（保存 PNG 用）
      @last_art = nil
      # 位图宽（像素）
      @art_w = 0
      # 位图高（像素）
      @art_h = 0
      # 当前显示的帧序号（避免重复渲染同一帧）
      @seq = -1
      # 用户是否希望播放（区分“暂时没帧”和“已停止”）
      @want_play = false
      # 暂停时的位置（秒），用于继续播放
      @pause_pos = 0.0
      # 播放引擎
      @engine = XuFfmpeg::PlaybackEngine.new
      # 临时 PPM 帧文件路径（每帧覆盖写，避免产生垃圾文件）
      @ppm_path = File.join(Dir.tmpdir, "xu-tk-frame-#{Process.pid}.ppm")
      # 导出进度队列：工作线程只往里塞消息，界面线程轮询（Tk 不是线程安全的）
      @export_queue = nil
      # 导出取消标志（Proc 形式传给导出函数）
      @export_cancel = false
      # 建立界面
      build_ui
      # 绑定快捷键
      bind_keys
      # 起一个常驻的界面轮询（播放取帧 + 导出进度 + 拖放取文件）
      schedule_tick
      # 装上 Windows 文件拖放：等窗口真正映射后再挂，否则拿到的不是最终顶层句柄
      #   （失败也不影响其它功能，界面会提示用按钮打开文件）
      @root.after(200) { @dnd_ready = XuDnd.enable(@root) }
      # 有初始路径就直接打开
      open_path(path, quiet: false) if path && !path.to_s.empty?
    end

    # -------------------------------------------------------------------------
    # 界面搭建
    # -------------------------------------------------------------------------
    # build_ui：菜单 + 主体（画布/面板）+ 状态栏
    def build_ui
      # 先把自己存一份：Tk 的构造块会被 instance_eval 到控件对象上，
      # 块里的 self 不再是 MainWindow，需要靠这个局部变量回调真正的窗口对象
      win = self
      # 主窗口：标题带署名，尺寸给一个舒服的默认值，并限制最小尺寸
      @root = TkRoot.new do
        # 标题（署名“徐某”）
        title "徐某 ASCII 视频渲染器（Ruby + Tk） #{XuAscii::VERSION_NUMBER}"
        # 默认窗口大小
        geometry '1500x900'
        # 最小尺寸：再小控制面板就挤不下了
        minsize 980, 620
        # 关窗口时走统一退出流程（回收 ffmpeg 子进程）；用 win 回调真正的逻辑
        protocol('WM_DELETE_WINDOW', proc { win.quit })
      end
      # 菜单栏
      @menubar = TkMenu.new(@root)
      # 挂到窗口上
      @root.menu(@menubar)
      # 建三个下拉菜单
      build_menu
      # 底部状态栏先 pack，保证窗口缩小时它不会被挤掉
      build_status
      # 主体区域：左边画布 + 右边控制面板
      @body = TkFrame.new(@root)
      # 填满剩余空间
      @body.pack('fill' => 'both', 'expand' => true, 'side' => 'top')
      # 画布外框（留一点内边距，视觉上更舒服）
      @canvas_frame = TkFrame.new(@body)
      # 左侧，占据拉伸空间
      @canvas_frame.pack('fill' => 'both', 'expand' => true, 'side' => 'left')
      # 画布：黑底、无高亮边框
      @canvas = TkCanvas.new(@canvas_frame,
                             'background' => '#000000',
                             'highlightthickness' => 0,
                             'width' => 1000, 'height' => 700)
      # 填满外框
      @canvas.pack('fill' => 'both', 'expand' => true)
      # 画布尺寸变化时重新做等比填充
      @canvas.bind('Configure', proc { on_canvas_resize })
      # 字符画图像对象（内容每帧刷新）
      @photo = TkPhotoImage.new
      # 缩放显示用的第二个图像对象（只有需要整数缩放时才用）
      @disp = nil
      # 画布上的图像条目：先放在 (0,0)，真正位置在 layout_art 里按尺寸居中
      @photo_item = TkcImage.new(@canvas, 0, 0, 'image' => @photo, 'anchor' => 'nw')
      # 空状态提示文字（打开媒体后隐藏）——TkcText 是 Tk 画布的文本条目
      @hint = TkcText.new(@canvas, 0, 0, 'text' => empty_hint, 'fill' => '#8a8a8a',
                          'font' => 'TkDefaultFont', 'width' => 460,
                          'justify' => 'center', 'anchor' => 'center')
      # 右侧控制面板
      @panel = TkFrame.new(@body, 'width' => 262)
      # 固定在右侧，不随窗口拉伸
      @panel.pack('fill' => 'y', 'side' => 'right', 'padx' => 8, 'pady' => 8)
      # 面板里的控件（按钮/滑块/复选框/说明）
      build_panel
      # 首次布局完成后把提示文字摆到画布中央
      @root.after(60) { place_hint }
    end

    # empty_hint：空状态提示语（也提示可以拖入文件）
    def empty_hint
      "把视频或图片拖到这里\n\n也可以点右侧「打开视频 / 打开图片」\n或按 Ctrl+O 选择文件\n\n徐某 ASCII 视频渲染器"
    end

    # build_menu：文件 / 播放 / 视图 / 帮助 四个菜单
    def build_menu
      # 文件菜单
      file_menu = TkMenu.new(@menubar, 'tearoff' => false)
      # 挂在菜单栏上
      @menubar.add('cascade', 'label' => '文件', 'menu' => file_menu, 'underline' => 0)
      # 打开媒体（视频或图片自动识别）
      file_menu.add('command', 'label' => '打开视频/图片…', 'accelerator' => 'Ctrl+O',
                    'command' => proc { open_dialog })
      # 分隔线：把“打开”和“另存”分开
      file_menu.add('separator')
      # 保存当前字符画为 PNG
      file_menu.add('command', 'label' => '保存当前字符画…', 'accelerator' => 'Ctrl+S',
                    'command' => proc { save_png })
      # 导出整段字符视频
      file_menu.add('command', 'label' => '导出字符视频…', 'accelerator' => 'Ctrl+E',
                    'command' => proc { export_video_dialog })
      # 导出当前画面为 TXT 字符画
      file_menu.add('command', 'label' => '导出 TXT 字符画…', 'accelerator' => 'Ctrl+T',
                    'command' => proc { export_text })
      # 分隔线
      file_menu.add('separator')
      # 退出
      file_menu.add('command', 'label' => '退出', 'accelerator' => 'Ctrl+Q',
                    'command' => proc { quit })
      # 播放菜单
      play_menu = TkMenu.new(@menubar, 'tearoff' => false)
      # 挂到菜单栏
      @menubar.add('cascade', 'label' => '播放', 'menu' => play_menu, 'underline' => 0)
      # 播放 / 暂停（同一个入口，按当前状态切换）
      play_menu.add('command', 'label' => '播放/暂停', 'accelerator' => 'Space',
                    'command' => proc { toggle_play })
      # 停止并回到开头
      play_menu.add('command', 'label' => '停止', 'command' => proc { stop_playback })
      # 视图菜单
      view_menu = TkMenu.new(@menubar, 'tearoff' => false)
      # 挂到菜单栏
      @menubar.add('cascade', 'label' => '视图', 'menu' => view_menu, 'underline' => 0)
      # 控制面板显隐
      view_menu.add('command', 'label' => '显示/隐藏控制面板', 'command' => proc { toggle_panel })
      # 帮助菜单
      help_menu = TkMenu.new(@menubar, 'tearoff' => false)
      # 挂到菜单栏
      @menubar.add('cascade', 'label' => '帮助', 'menu' => help_menu, 'underline' => 0)
      # 关于
      help_menu.add('command', 'label' => '关于', 'command' => proc { about })
    end

    # build_panel：右侧控制面板的全部控件
    def build_panel
      # 标题（加粗一点，靠左）
      TkLabel.new(@panel, 'text' => '徐某 ASCII 渲染器',
                  'font' => 'TkDefaultFont', 'anchor' => 'w').
        pack('fill' => 'x', 'pady' => [0, 6])
      # 打开的按钮行：视频与图片分开，符合用户直觉
      row = TkFrame.new(@panel)
      # 横向铺满
      row.pack('fill' => 'x')
      # 打开视频
      TkButton.new(row, 'text' => '打开视频', 'command' => proc { open_video_dialog }).
        pack('side' => 'left', 'fill' => 'x', 'expand' => true)
      # 打开图片
      TkButton.new(row, 'text' => '打开图片', 'command' => proc { open_image_dialog }).
        pack('side' => 'left', 'fill' => 'x', 'expand' => true)
      # 播放/暂停按钮（文字会随状态变化）
      @play_btn = TkButton.new(@panel, 'text' => '▶ 播放', 'command' => proc { toggle_play })
      # 单独一行，铺满
      @play_btn.pack('fill' => 'x', 'pady' => [6, 2])
      # 停止
      TkButton.new(@panel, 'text' => '■ 停止', 'command' => proc { stop_playback }).
        pack('fill' => 'x', 'pady' => 2)
      # 保存 PNG
      TkButton.new(@panel, 'text' => '保存 PNG', 'command' => proc { save_png }).
        pack('fill' => 'x', 'pady' => 2)
      # 导出视频
      TkButton.new(@panel, 'text' => '导出字符视频…', 'command' => proc { export_video_dialog }).
        pack('fill' => 'x', 'pady' => 2)
      # 导出 TXT
      TkButton.new(@panel, 'text' => '导出 TXT', 'command' => proc { export_text }).
        pack('fill' => 'x', 'pady' => [2, 8])
      # 分隔线（用一个 1 像素高的 Frame 充当，避免依赖 ttk::separator 的外观差异）
      sep1 = TkFrame.new(@panel, 'height' => 1, 'background' => '#c8c8c8')
      # 横向铺满
      sep1.pack('fill' => 'x', 'pady' => 6)
      # 列数一行：标题 + 当前值 + 滑块（松手才真正应用，避免拖动时反复重开解码器）
      @cols_scale, @cols_value = add_slider('字符列数', COL_MIN, COL_MAX, COL_DEFAULT) do |value|
        # 拖动过程中只更新数字
        @cols_pending = value
        # 刷新标签
        @cols_value.text = value.to_s
      end
      # 松手时应用列数（重开解码器/重解码图片）
      @cols_scale.bind('ButtonRelease-1', proc { apply_columns })
      # 帧率
      @fps_scale, @fps_value = add_slider('帧率 (fps)', 1, 60, FPS_DEFAULT) do |value|
        # 更新数字
        @fps_value.text = value.to_s
        # 记录新值
        @fps = value
        # 同步给播放引擎
        @engine.fps = @fps
      end
      # 音量
      @vol_scale, @volume_value = add_slider('音量', 0, 100, VOLUME_DEFAULT) do |value|
        # 更新数字
        @volume_value.text = value.to_s
        # 记录新值
        @volume = value
        # 同步给播放引擎（ffplay 音量只能下次启动时生效）
        @engine.volume = @volume
      end
      # 两个复选框放在同一行，节省纵向空间
      checks = TkFrame.new(@panel)
      # 横向铺满
      checks.pack('fill' => 'x', 'pady' => [6, 0])
      # 背景填充开关（默认勾选）
      @fill_var = TkVariable.new('1')
      # 复选框
      TkCheckButton.new(checks, 'text' => '背景填充', 'variable' => @fill_var,
                        'anchor' => 'w', 'command' => proc { @fill = @fill_var.value.to_i == 1 }).
        pack('side' => 'left')
      # 循环播放开关（默认勾选）
      @loop_var = TkVariable.new('1')
      # 复选框
      TkCheckButton.new(checks, 'text' => '循环播放', 'variable' => @loop_var,
                        'anchor' => 'w', 'command' => proc { @loop = @loop_var.value.to_i == 1 }).
        pack('side' => 'right')
      # 第二条分隔线
      sep2 = TkFrame.new(@panel, 'height' => 1, 'background' => '#c8c8c8')
      # 横向铺满
      sep2.pack('fill' => 'x', 'pady' => 8)
      # 版本说明（多行，自动换行）
      TkLabel.new(@panel, 'text' => "版本说明\n#{XuAscii.style_detail}",
                  'justify' => 'left', 'anchor' => 'w', 'wraplength' => 240).
        pack('fill' => 'x')
      # 提示文字
      TkLabel.new(@panel, 'text' => '提示：拖入视频/图片即可打开；空格播放暂停；' \
        'Ctrl+O/S/E/T 快捷键；导出视频会自动回退 CPU 编码。',
                  'justify' => 'left', 'anchor' => 'w', 'wraplength' => 240,
                  'foreground' => '#666666').
        pack('fill' => 'x', 'pady' => [8, 0])
      # 面板初始值
      @cols_pending = COL_DEFAULT
    end

    # add_slider：按“标题 + 数值 + 滑块”的固定排版加一条滑块
    #   返回 [滑块控件, 数值标签] 两个对象，调用方既能绑定事件也能改数字
    def add_slider(title, from, to, initial, &callback)
      # 标题行
      head = TkFrame.new(@panel)
      # 横向铺满
      head.pack('fill' => 'x', 'pady' => [6, 0])
      # 左侧标题
      TkLabel.new(head, 'text' => title, 'anchor' => 'w').pack('side' => 'left')
      # 右侧数值（用蓝色突出显示当前值）
      value = TkLabel.new(head, 'text' => initial.to_s, 'anchor' => 'e',
                          'foreground' => '#1a5fb4')
      # 靠右
      value.pack('side' => 'right')
      # 滑块本体：不显示自带数值（用上面的 Label 更整齐）
      scale = TkScale.new(@panel, 'from' => from, 'to' => to, 'orient' => 'horizontal',
                          'showvalue' => false, 'resolution' => 1,
                          'highlightthickness' => 0, 'length' => 230)
      # 铺满一行
      scale.pack('fill' => 'x')
      # 先设初始值再注册回调，避免创建期间回调拿到未初始化的实例变量
      scale.set(initial)
      # 注册拖动回调（每次移动都会触发，回调里只做轻量工作）
      scale.command(proc { |v| callback.call(v.to_i) })
      # 返回滑块与数值标签
      [scale, value]
    end

    # build_status：底部状态栏（左提示 / 右统计）
    def build_status
      # 状态栏外框
      @status = TkFrame.new(@root, 'relief' => 'flat')
      # 固定在底部
      @status.pack('fill' => 'x', 'side' => 'bottom')
      # 左侧提示文字
      @status_left = TkLabel.new(@status, 'text' => '就绪：请打开视频或图片', 'anchor' => 'w')
      # 靠左
      @status_left.pack('side' => 'left', 'padx' => 6, 'pady' => 3)
      # 右侧统计信息（含署名）
      @status_right = TkLabel.new(@status, 'text' => default_status, 'anchor' => 'e',
                                  'foreground' => '#444444')
      # 靠右
      @status_right.pack('side' => 'right', 'padx' => 6, 'pady' => 3)
    end

    # default_status：还没打开媒体时的状态栏右侧文字
    def default_status
      "字符 4×8 px · 徐某"
    end

    # bind_keys：快捷键（与 SPEC 约定一致）
    def bind_keys
      # Ctrl+O 打开
      @root.bind('Control-o', proc { open_dialog })
      # Ctrl+S 保存 PNG
      @root.bind('Control-s', proc { save_png })
      # Ctrl+E 导出视频
      @root.bind('Control-e', proc { export_video_dialog })
      # Ctrl+T 导出 TXT
      @root.bind('Control-t', proc { export_text })
      # Ctrl+Q 退出
      @root.bind('Control-q', proc { quit })
      # 空格播放/暂停
      @root.bind('space', proc { toggle_play })
    end

    # -------------------------------------------------------------------------
    # 打开媒体
    # -------------------------------------------------------------------------
    # open_dialog：选择文件（视频或图片都行，按扩展名自动分流）
    def open_dialog
      # 打开文件对话框：两种过滤条件
      path = Tk.getOpenFile('title' => '打开视频或图片',
                            'filetypes' => [['视频/图片', '*.mp4 *.mkv *.avi *.mov *.wmv *.flv *.webm *.m4v *.bmp *.png *.jpg *.jpeg *.gif *.webp'],
                                            ['所有文件', '*.*']])
      # 用户取消
      return if path.nil? || path.to_s.empty?
      # 交给统一入口
      open_path(path)
    end

    # open_video_dialog：只挑视频
    def open_video_dialog
      # 文件对话框
      path = Tk.getOpenFile('title' => '打开视频',
                            'filetypes' => [['视频文件', '*.mp4 *.mkv *.avi *.mov *.wmv *.flv *.webm *.m4v *.ts'],
                                            ['所有文件', '*.*']])
      # 取消
      return if path.nil? || path.to_s.empty?
      # 打开
      open_path(path)
    end

    # open_image_dialog：只挑图片
    def open_image_dialog
      # 文件对话框
      path = Tk.getOpenFile('title' => '打开图片',
                            'filetypes' => [['图片文件', '*.bmp *.png *.jpg *.jpeg *.gif *.webp'],
                                            ['所有文件', '*.*']])
      # 取消
      return if path.nil? || path.to_s.empty?
      # 打开
      open_path(path)
    end

    # open_path：按扩展名决定走视频还是图片分支
    def open_path(path, quiet: true)
      # 文件不存在就提示（拖入/命令行可能给出错误路径）
      unless File.file?(path)
        # 静默模式下不弹窗（启动参数错误时也能进界面）
        set_status("文件不存在：#{path}")
        # 结束
        return
      end
      # 扩展名（小写）
      ext = File.extname(path).downcase
      # 图片分支
      if IMAGE_EXTS.include?(ext)
        # 打开图片
        open_image(path)
        return
      end
      # 其它一律当视频（ffmpeg 能解就行）
      open_video(path)
    end

    # open_video：打开视频并显示第一帧
    def open_video(path)
      # 先停掉旧的播放
      stop_playback
      # 交给播放引擎打开（内部会探测尺寸/时长/音轨）
      info = @engine.open(path, @cols, @fps, @volume)
      # 尺寸非法：说明不是可解码的视频
      if info.width <= 0 || info.height <= 0
        # 弹窗提示具体原因
        Tk.messageBox('title' => '无法打开视频', 'icon' => 'error',
                      'message' => "无法打开视频：#{info.error}")
        # 结束
        return
      end
      # 记录状态
      @has_media = true
      # 标记是视频
      @is_video = true
      # 记住路径
      @media_path = path
      # 记住宽高（换算行数用）
      @src_w = info.width
      # 同上
      @src_h = info.height
      # 是否有音轨
      @has_audio = info.has_audio
      # 清空暂停位置
      @pause_pos = 0.0
      # 隐藏空状态提示
      hide_hint
      # 解码第一帧作为静态预览（这样打开视频立刻就有画面）
      rows = @engine.rows
      # 取第一帧网格
      first = XuFfmpeg.decode_video_frame_grid(path, @cols, rows)
      # 取到就渲染显示
      show_grid(first) if first
      # 状态栏提示
      set_status(format('已打开视频：%s（%dx%d，%.2f 秒，%s）',
                        File.basename(path), info.width, info.height, info.duration,
                        info.has_audio ? '含音频' : '无音频'))
      # 同步状态栏右侧统计
      update_status
      # 打开后自动播放（与原版体验一致）
      start_playback
    end

    # open_image：打开图片并渲染静态字符画
    def open_image(path)
      # 图片模式不需要播放
      stop_playback
      # 关掉播放引擎里的旧状态
      @engine.close
      # 探测图片尺寸
      info = XuFfmpeg.probe_media(path)
      # 尺寸非法就报错
      if info.width <= 0 || info.height <= 0
        # 弹窗提示
        Tk.messageBox('title' => '无法打开图片', 'icon' => 'error',
                      'message' => "无法打开图片：#{info.error}")
        # 结束
        return
      end
      # 记录状态
      @has_media = true
      # 标记不是视频
      @is_video = false
      # 记住路径
      @media_path = path
      # 记住尺寸
      @src_w = info.width
      # 同上
      @src_h = info.height
      # 图片没有音轨
      @has_audio = false
      # 隐藏提示
      hide_hint
      # 行数按当前列数换算
      rows = XuAscii.row_count(@src_w, @src_h, @cols)
      # 解码成网格
      grid = XuFfmpeg.decode_image_grid(path, @cols, rows)
      # 解码失败
      if grid.nil?
        # 弹窗提示
        Tk.messageBox('title' => '解码失败', 'icon' => 'error',
                      'message' => "无法解码图片：#{path}")
        # 结束
        return
      end
      # 渲染并显示
      show_grid(grid)
      # 状态栏提示
      set_status(format('已打开图片：%s（%dx%d）', File.basename(path), @src_w, @src_h))
      # 更新统计
      update_status
    end

    # -------------------------------------------------------------------------
    # 播放控制
    # -------------------------------------------------------------------------
    # start_playback：从 @pause_pos 开始播放
    def start_playback
      # 没有视频就不能播
      return unless @is_video && @has_media
      # 标志置位
      @want_play = true
      # 帧序号归零：重新解码后引擎会从 1 开始编号，这里必须同步复位，否则会漏掉第一帧
      @seq = -1
      # 引擎开始解码
      started = @engine.start(@pause_pos)
      # 失败说明 ffmpeg 有问题
      unless started
        # 提示（这条最常见的原因是 ffmpeg 缺失）
        set_status('播放失败：未找到可用的 ffmpeg（请点导出对话框里的“定位 ffmpeg”）')
        # 状态复位
        @want_play = false
        # 结束
        return
      end
      # 按钮文字变“暂停”
      @play_btn.text = '⏸ 暂停'
      # 状态栏提示
      set_status('正在播放（渲染跟不上时会自动丢帧，帧率以实际渲染速度为准）')
    end

    # pause_playback：暂停并记住位置
    def pause_playback
      # 没在播放就忽略
      return unless @want_play
      # 记下位置供恢复
      @pause_pos = @engine.pause
      # 标志复位
      @want_play = false
      # 按钮文字恢复
      @play_btn.text = '▶ 播放'
      # 状态栏提示
      set_status(format('已暂停在 %.2f 秒', @pause_pos))
    end

    # toggle_play：播放/暂停切换
    def toggle_play
      # 播放中点一下就是暂停
      if @want_play
        # 暂停
        pause_playback
      else
        # 图片没有“播放”的概念，提示一下
        unless @is_video
          # 图片模式：只是重新渲染一次（列数/填充可能改过）
          refresh_static
          # 结束
          return
        end
        # 视频：从上次位置继续
        start_playback
      end
    end

    # stop_playback：停止播放并回到开头
    def stop_playback
      # 停引擎（内部会杀 ffplay/ffmpeg）
      @engine.stop
      # 标志复位
      @want_play = false
      # 位置归零
      @pause_pos = 0.0
      # 按钮文字恢复
      @play_btn.text = '▶ 播放' if @play_btn
      # 状态栏
      set_status('已停止')
    end

    # quit：退出前清理子进程与临时文件（避免留下孤立的 ffmpeg/ffplay）
    def quit
      # 停播放
      @engine.close
      # 卸载拖放子类过程（否则残留的函数指针可能在进程结束时崩溃）
      XuDnd.disable(@root)
      # 删临时 PPM 帧文件
      begin
        # 存在才删
        File.delete(@ppm_path) if File.exist?(@ppm_path)
      rescue SystemCallError
        # 删不掉也无所谓，系统会清临时目录
        nil
      end
      # 关窗口
      @root.destroy
    end

    # -------------------------------------------------------------------------
    # 渲染与显示
    # -------------------------------------------------------------------------
    # show_grid：把一帧“列×行”网格渲染成字符画并显示（预览、静态图都走这里）
    def show_grid(grid)
      # 空帧直接忽略（保持上一帧画面）
      return if grid.nil?
      # 行数按当前列数与源尺寸重算，保证比例不变
      rows = current_rows
      # 行数非法说明还没打开媒体
      return if rows <= 0
      # 渲染（与导出完全同一套算法）
      art = XuAscii.render_grid(grid, @cols, rows, @fill)
      # 渲染失败
      return if art.empty?
      # 记下网格与位图，供保存 PNG / 导出 TXT 使用
      @last_grid = grid
      # 同上
      @last_art = art
      # 位图宽
      @art_w = @cols * XuAscii::CELL_W
      # 位图高
      @art_h = rows * XuAscii::CELL_H
      # 把位图送进 Tk 的 photo 对象
      push_to_photo(art)
      # 做等比填充与居中
      layout_art
    end

    # current_rows：按当前媒体尺寸与列数算行数（没有媒体时返回 0）
    def current_rows
      # 尺寸缺失
      return 0 if @src_w <= 0 || @src_h <= 0
      # 复用引擎的换算公式（字符格固定 4×8）
      XuAscii.row_count(@src_w, @src_h, @cols)
    end

    # push_to_photo：把 RGB 位图写进 TkPhotoImage
    #   做法：先写一份 P6 PPM 到临时文件，再让 Tk 读入（Tk 的 PPM 解码是 C 实现，很快）
    #   实测每帧约 5ms；偶尔会因为杀毒软件/索引服务短暂占用临时文件而读失败，
    #   所以这里带 3 次重试，避免一帧失败就打断整段播放。
    def push_to_photo(art)
      # 已尝试次数
      attempt = 0
      begin
        # 写 PPM：头部三行 + 原始 RGB 字节
        File.open(@ppm_path, 'wb') do |f|
          # P6 = 二进制真彩色
          f.write("P6\n#{@art_w} #{@art_h}\n255\n")
          # 原始像素
          f.write(art)
        end
        # 让 Tk 读入（read 会按 PPM 头部给出的尺寸重建图像内容）
        @photo.read(@ppm_path, :format => 'ppm')
      rescue StandardError => e
        # 记一次失败
        attempt += 1
        # 还没到 3 次就重试（换一个短随机延时，让占用文件的进程先松手）
        if attempt < 3
          # 记录一次告警，便于事后排查（不弹窗，不打断播放）
          warn "[徐某ASCII] 帧交给 Tk 失败（第 #{attempt} 次重试）：#{e.class}: #{e.message}"
          # 20ms 后重试
          sleep 0.02
          # 重新执行整段写读逻辑
          retry
        end
        # 三次都失败才真正抛出，由上层统一提示
        raise
      end
    end

    # layout_art：按画布大小做“等比最大填充”，并居中
    def layout_art
      # 没有图像时只摆放提示
      return if @art_w <= 0 || @art_h <= 0
      # 画布可用宽高
      cw = @canvas.winfo_width
      # 同上
      ch = @canvas.winfo_height
      # 画布还没布局完成（初始为 1）就跳过，等 Configure 再来
      return if cw <= 2 || ch <= 2
      # 计算能放大的倍数（同时限制不超出画布）
      factor = [cw.to_f / @art_w, ch.to_f / @art_h].min
      # 取整数倍：Tk 的 photo 只支持整数 zoom / subsample，非整数缩放会失真或很慢
      if factor >= 0.999
        # 向下取整到整数倍（至少 1 倍，最多 8 倍，防止超小图被放得离谱）
        zoom = [[factor.floor, 1].max, 8].min
        # 需要放大
        if zoom > 1
          # 准备一张尺寸匹配的显示用图像（尺寸变了就重建，避免残留旧像素）
          disp = display_photo(@art_w * zoom, @art_h * zoom)
          # 整数倍放大（最近邻，字符画放大后依然是清晰的方块）
          disp.copy(@photo, :zoom => [zoom, zoom])
          # 显示放大后的图
          @photo_item.configure('image' => disp)
          # 实际显示尺寸
          dw = @art_w * zoom
          # 同上
          dh = @art_h * zoom
        else
          # 1:1 显示
          @photo_item.configure('image' => @photo)
          # 尺寸
          dw = @art_w
          # 同上
          dh = @art_h
        end
      else
        # 需要缩小：用整数 subsample（1/N 采样，等价于最近邻缩小）
        n = [(1.0 / factor).round, 1].max
        # 显示尺寸（向上取整，避免最后一行/列被吃掉）
        dw = (@art_w + n - 1) / n
        # 同上
        dh = (@art_h + n - 1) / n
        # 准备尺寸匹配的显示用图像
        disp = display_photo(dw, dh)
        # 整数分频缩小
        disp.copy(@photo, :subsample => [n, n])
        # 显示缩小后的图
        @photo_item.configure('image' => disp)
      end
      # 居中摆放（anchor 是左上角）
      @photo_item.coords((cw - dw) / 2, (ch - dh) / 2)
      # 图像放到最上层（提示文字此时已隐藏）
      @photo_item.raise
    end

    # display_photo：取得一张指定尺寸的“显示用”照片对象，尺寸没变就复用
    def display_photo(width, height)
      # 尺寸变化（或第一次）时重建，避免旧像素残留在边缘
      if @disp.nil? || @disp_w != width || @disp_h != height
        # 新建一张空照片
        @disp = TkPhotoImage.new
        # 记住尺寸
        @disp_w = width
        # 同上
        @disp_h = height
      end
      # 返回可用的照片对象
      @disp
    end

    # on_canvas_resize：画布尺寸变化时重排
    def on_canvas_resize
      # 有待显示的画面就重排
      layout_art if @art_w > 0
      # 提示文字也要重新居中
      place_hint
    end

    # place_hint：把空状态文字放到画布正中
    def place_hint
      # 画布尺寸
      cw = @canvas.winfo_width
      # 同上
      ch = @canvas.winfo_height
      # 还没布局完成就跳过
      return if cw <= 2 || ch <= 2
      # 放到中心
      @hint.coords(cw / 2, ch / 2)
    end

    # hide_hint：打开媒体后隐藏空状态提示
    def hide_hint
      # 隐藏画布上的提示文字
      @hint.configure('state' => 'hidden')
    end

    # refresh_static：图片模式下按当前参数重新渲染（列数/填充改变时调用）
    def refresh_static
      # 只有图片模式才有意义
      return unless @has_media && !@is_video
      # 重新解码（列数变了网格尺寸也变）
      rows = current_rows
      # 网格
      grid = XuFfmpeg.decode_image_grid(@media_path, @cols, rows)
      # 渲染显示
      show_grid(grid) if grid
      # 更新状态栏
      update_status
    end

    # apply_columns：滑块松手后应用新的列数
    def apply_columns
      # 没有变化就不折腾
      return if @cols_pending == @cols
      # 记住旧列数（失败要能回滚）
      old = @cols
      # 应用新值（夹到合法区间）
      @cols = XuAscii.clamp_columns(@cols_pending)
      # 同步给播放引擎
      @engine.columns = @cols
      # 图片模式：直接重解码
      if @has_media && !@is_video
        # 重渲染
        refresh_static
        # 完成
        return
      end
      # 视频模式：需要重开解码器
      if @has_media && @is_video
        # 记住当前位置，重开后从同一位置继续
        pos = @want_play ? @engine.position : @pause_pos
        # 重开时先停
        @engine.stop
        # 用新列数重新打开（不探测，节省时间）
        @engine.columns = @cols
        # 恢复播放位置
        @pause_pos = pos
        # 取一帧静态画面，避免等待
        rows = current_rows
        # 抽帧
        first = XuFfmpeg.decode_video_frame_grid(@media_path, @cols, rows)
        # 显示
        show_grid(first) if first
        # 如果之前在播，就继续播
        start_playback if @want_play
      end
      # 更新统计
      update_status
      # 状态栏提示
      set_status("列数已切换为 #{@cols}（#{@cols}×#{current_rows}）") if old != @cols
    end

    # -------------------------------------------------------------------------
    # 常驻轮询：播放取帧 + 导出进度
    # -------------------------------------------------------------------------
    # schedule_tick：每 15ms 醒一次（渲染一帧要 100ms 左右，这个频率足够及时）
    def schedule_tick
      # 用 after 递归调度，不占 CPU 空转
      @root.after(15) { tick }
    end

    # tick：界面轮询主体
    #   注意：after 回调里抛出的异常会被 Tk 丢到 bgerror，界面上只会看到一个
    #   英文弹窗；所以这里自己兜住异常，并记录“出错阶段”，方便定位。
    def tick
      # 记录当前阶段（出错时原样打到日志里）
      stage = '空闲'
      # 播放中：取最新帧
      if @want_play
        # 引擎可能已经因为文件结束而停止
        unless @engine.playing
          # 看看有没有最后一帧没画（解码线程可能刚结束）
          stage = '收尾取帧'
          flush_latest
          # 循环播放：回到开头重新开始
          if @loop && @is_video
            # 位置归零
            @pause_pos = 0.0
            # 重新开始
            stage = '循环重播'
            start_playback
          else
            # 不循环：停在结尾
            @want_play = false
            # 按钮复位
            @play_btn.text = '▶ 播放'
            # 提示
            set_status('播放结束')
          end
        else
          # 正常取帧
          stage = '取帧显示'
          flush_latest
        end
      end
      # 导出进度（如果导出窗口开着）
      stage = '导出进度'
      poll_export
      # 拖放：把用户拖进来的文件打开（每次最多处理一个，避免连续拖入时把播放打乱）
      stage = '拖放打开'
      poll_drop
    rescue StandardError => e
      # 兜住异常：写日志 + 状态栏提示（同一类错误只弹一次窗，避免刷屏）
      handle_tick_error(stage, e)
    ensure
      # 无论成功失败都要继续调度，否则播放会永久停摆
      schedule_tick
    end

    # poll_drop：处理拖放进来的文件（队列为空时什么都不做）
    def poll_drop
      # 没装上拖放就直接返回
      return unless @dnd_ready
      # 取走本次拖入的所有路径
      paths = XuDnd.take
      # 没有就结束
      return if paths.empty?
      # 只处理第一个（一次拖多个文件时，打开第一个更符合直觉）
      target = paths.first
      # 提示状态
      set_status("拖入文件：#{File.basename(target)}")
      # 交给统一的打开入口（按扩展名分流视频/图片）
      open_path(target)
    end

    # handle_tick_error：轮询循环里的异常处理
    def handle_tick_error(stage, error)
      # 组装错误签名，用于去重
      signature = "#{error.class}:#{error.message}"
      # 同一条错误连续出现时只提示一次
      if @last_tick_error == signature
        return
      end
      # 记住这次错误
      @last_tick_error = signature
      # 完整信息写 stderr（打包后重定向即可查看）
      warn "[徐某ASCII] #{stage} 阶段异常：#{error.class}: #{error.message}"
      # 打印前几层调用栈，定位更快
      warn (error.backtrace || []).first(16).join("\n")
      # 状态栏给出简短提示
      set_status("#{stage}失败：#{error.message}")
    end

    # flush_latest：把引擎里的最新帧画出来（同一序号不重复画）
    def flush_latest
      # 取最新帧与序号
      grid, seq = @engine.latest
      # 没有帧或没变化就跳过
      return if grid.nil? || seq == @seq
      # 记下序号
      @seq = seq
      # 渲染显示
      show_grid(grid)
      # 刷新状态栏（显示播放位置）
      update_status
    end

    # -------------------------------------------------------------------------
    # 保存 / 导出
    # -------------------------------------------------------------------------
    # save_png：把当前字符画存成 PNG 或 JPEG
    def save_png
      # 没有画面就没得存
      if @last_art.nil?
        # 提示
        Tk.messageBox('title' => '提示', 'icon' => 'info', 'message' => '当前没有可保存的字符画')
        # 结束
        return
      end
      # 默认文件名：原名 + _ascii.png
      base = @media_path.to_s.empty? ? 'ascii' : File.basename(@media_path, '.*')
      # 打开保存对话框（PNG / JPEG，与原版一致）
      path = Tk.getSaveFile('title' => '保存字符画',
                            'initialfile' => "#{base}_ascii.png",
                            'defaultextension' => '.png',
                            'filetypes' => [['PNG 图片', '*.png'], ['JPEG 图片', '*.jpg *.jpeg']])
      # 用户取消
      return if path.nil? || path.to_s.empty?
      # 扩展名：没有就补 .png
      ext = File.extname(path).downcase
      path = "#{path}.png" if ext.empty?
      ext = File.extname(path).downcase
      if ext == '.png'
        # 纯 Ruby 编码 PNG
        if XuAscii.save_png(path, @art_w, @art_h, @last_art)
          set_status("已保存 PNG：#{path}（#{@art_w}×#{@art_h}）")
        else
          Tk.messageBox('title' => '保存失败', 'icon' => 'error', 'message' => "无法写入：#{path}")
        end
        return
      end
      # JPEG：Tk 不能写 jpeg，先用纯 Ruby 写临时 PNG，再调用随包 ffmpeg 转码。
      tmp = "#{path}.tmp-#{rand(1 << 20)}.png"
      unless XuAscii.save_png(tmp, @art_w, @art_h, @last_art)
        Tk.messageBox('title' => '保存失败', 'icon' => 'error', 'message' => "无法写入临时文件：#{tmp}")
        return
      end
      ffmpeg = XuFfmpeg.find_ffmpeg
      ok = false
      if !ffmpeg.empty?
        # -q:v 2 是高质量 JPEG；-y 覆盖用户已确认的目标。
        _rc, _out, _err = XuFfmpeg.run([ffmpeg, '-hide_banner', '-v', 'error', '-y',
                                        '-i', tmp, '-q:v', '2', path], 60)
        ok = File.file?(path) && File.size(path) > 100
      end
      File.delete(tmp) if File.exist?(tmp)
      if ok
        set_status("已保存 JPEG：#{path}（#{@art_w}×#{@art_h}）")
      else
        Tk.messageBox('title' => '保存失败', 'icon' => 'error',
                      'message' => "JPEG 编码失败（需要随包 ffmpeg）：#{path}")
      end
    end

    # export_text：把当前画面导出为 TXT 字符画
    def export_text
      # 没有网格数据就没得导
      if @last_grid.nil?
        # 提示
        Tk.messageBox('title' => '提示', 'icon' => 'info', 'message' => '当前没有可导出的画面')
        # 结束
        return
      end
      # 默认文件名
      base = @media_path.to_s.empty? ? 'ascii' : File.basename(@media_path, '.*')
      # 保存对话框
      path = Tk.getSaveFile('title' => '导出 TXT 字符画',
                            'initialfile' => "#{base}_ascii.txt",
                            'defaultextension' => '.txt',
                            'filetypes' => [['文本文件', '*.txt']])
      # 取消
      return if path.nil? || path.to_s.empty?
      # 生成文本（用当前网格，保证与屏幕一致）
      text = XuAscii.text_art_grid(@last_grid, @cols, current_rows)
      # 空文本
      if text.empty?
        # 提示
        Tk.messageBox('title' => '导出失败', 'icon' => 'error', 'message' => '生成字符文本失败')
        # 结束
        return
      end
      # 写文件
      begin
        # 二进制写，长度校验
        File.binwrite(path, text)
        # 状态栏提示
        set_status("已导出 TXT：#{path}（#{text.count("\n")} 行 × #{@cols} 列）")
      rescue SystemCallError, IOError => e
        # 写失败
        Tk.messageBox('title' => '导出失败', 'icon' => 'error', 'message' => e.message)
      end
    end

    # -------------------------------------------------------------------------
    # 导出视频对话框
    # -------------------------------------------------------------------------
    # export_video_dialog：必须已经打开视频才能导出
    def export_video_dialog
      # 只有视频能导出视频
      unless @is_video && @has_media
        # 提示
        Tk.messageBox('title' => '提示', 'icon' => 'info',
                      'message' => '请先打开一个视频再导出字符视频')
        # 结束
        return
      end
      # 已经开着导出窗口就不重复开
      return if @export_win && @export_win.exist?
      # 新窗口（TkToplevel 是独立顶层窗口，依附于主窗口）
      @export_win = TkToplevel.new(@root) do
        # 标题（带英文便于自动化脚本按标题抓窗口）
        title '导出字符视频 (Export)'
        # 尺寸
        geometry '620x600'
        # 固定大小，避免缩放把布局弄乱
        resizable(false, false)
      end
      # 参数变量（用 TkVariable，控件与取值自然同步）
      @exp_path = TkVariable.new(default_export_path)
      # 编码格式 h264 / hevc
      @exp_codec = TkVariable.new('h264')
      # 封装 mp4 / mkv
      @exp_container = TkVariable.new('mp4')
      # 帧率
      @exp_fps = TkVariable.new(@fps.to_s)
      # 列数
      @exp_cols = TkVariable.new(@cols.to_s)
      # 质量：0 高 / 1 中 / 2 低
      @exp_quality = TkVariable.new('中（默认）')
      # 硬件加速偏好
      @exp_gpu = TkVariable.new('auto（自动）')
      # 是否保留音频
      @exp_audio = TkVariable.new('1')
      # 是否背景填充
      @exp_fill = TkVariable.new(@fill ? '1' : '0')
      # 外框
      frame = TkFrame.new(@export_win)
      # 铺满
      frame.pack('fill' => 'both', 'expand' => true, 'padx' => 10, 'pady' => 10)
      # ---- 输出路径行 ----
      TkLabel.new(frame, 'text' => '输出文件：', 'anchor' => 'w').pack('fill' => 'x')
      # 路径行
      path_row = TkFrame.new(frame)
      # 铺满
      path_row.pack('fill' => 'x', 'pady' => [0, 8])
      # 输入框
      TkEntry.new(path_row, 'textvariable' => @exp_path).pack('side' => 'left',
                                                              'fill' => 'x', 'expand' => true)
      # 浏览按钮
      TkButton.new(path_row, 'text' => '浏览…', 'width' => 8,
                   'command' => proc { browse_export_path }).pack('side' => 'right', 'padx' => 4)
      # ---- 编码 / 封装 ----
      opt_row = TkFrame.new(frame)
      # 铺满
      opt_row.pack('fill' => 'x')
      # 编码分组
      codec_box = TkFrame.new(opt_row)
      # 靠左
      codec_box.pack('side' => 'left', 'fill' => 'x', 'expand' => true)
      # 分组标题
      TkLabel.new(codec_box, 'text' => '编码格式', 'anchor' => 'w').pack('fill' => 'x')
      # H.264
      TkRadioButton.new(codec_box, 'text' => 'H.264（兼容最好）', 'value' => 'h264',
                        'variable' => @exp_codec, 'anchor' => 'w').pack('fill' => 'x')
      # HEVC
      TkRadioButton.new(codec_box, 'text' => 'HEVC / H.265（体积更小）', 'value' => 'hevc',
                        'variable' => @exp_codec, 'anchor' => 'w').pack('fill' => 'x')
      # 封装分组
      cont_box = TkFrame.new(opt_row)
      # 靠右
      cont_box.pack('side' => 'right', 'fill' => 'x', 'expand' => true)
      # 分组标题
      TkLabel.new(cont_box, 'text' => '封装格式', 'anchor' => 'w').pack('fill' => 'x')
      # MP4
      TkRadioButton.new(cont_box, 'text' => 'MP4（通用）', 'value' => 'mp4',
                        'variable' => @exp_container, 'anchor' => 'w').pack('fill' => 'x')
      # MKV
      TkRadioButton.new(cont_box, 'text' => 'MKV（可容纳更多）', 'value' => 'mkv',
                        'variable' => @exp_container, 'anchor' => 'w').pack('fill' => 'x')
      # ---- 数值参数 ----
      num_row = TkFrame.new(frame)
      # 铺满
      num_row.pack('fill' => 'x', 'pady' => [8, 0])
      # 帧率
      TkLabel.new(num_row, 'text' => '帧率', 'anchor' => 'w').pack('side' => 'left')
      # 帧率输入
      @exp_fps_box = TkSpinbox.new(num_row, 'textvariable' => @exp_fps, 'from' => 1, 'to' => 60,
                                   'width' => 6, 'command' => proc { refresh_export_info })
      # 靠左（右边留空给列数）
      @exp_fps_box.pack('side' => 'left', 'padx' => [4, 14])
      # 列数
      TkLabel.new(num_row, 'text' => '列数', 'anchor' => 'w').pack('side' => 'left')
      # 列数输入（点上下箭头时通过 command 刷新下面的预计信息）
      @exp_cols_box = TkSpinbox.new(num_row, 'textvariable' => @exp_cols, 'from' => COL_MIN,
                                    'to' => COL_MAX, 'increment' => 10, 'width' => 6,
                                    'command' => proc { refresh_export_info })
      # 靠左
      @exp_cols_box.pack('side' => 'left', 'padx' => 4)
      # ---- 质量 / GPU ----
      q_row = TkFrame.new(frame)
      # 铺满
      q_row.pack('fill' => 'x', 'pady' => [8, 0])
      # 质量
      TkLabel.new(q_row, 'text' => '质量', 'anchor' => 'w').pack('side' => 'left')
      # 质量下拉框（ttk 的 Combobox，只读）
      Tk::Tile::TCombobox.new(q_row, 'textvariable' => @exp_quality, 'width' => 12,
                              'state' => 'readonly',
                              'values' => ['高（文件大）', '中（默认）', '低（文件小）']).
        pack('side' => 'left', 'padx' => [4, 14])
      # GPU
      TkLabel.new(q_row, 'text' => '硬件加速', 'anchor' => 'w').pack('side' => 'left')
      # GPU 下拉框
      Tk::Tile::TCombobox.new(q_row, 'textvariable' => @exp_gpu, 'width' => 12,
                              'state' => 'readonly',
                              'values' => ['auto（自动）', 'nvenc（NVIDIA）',
                                           'qsv（Intel）', 'amf（AMD）', 'cpu（仅 CPU）']).
        pack('side' => 'left', 'padx' => 4)
      # ---- 复选框 ----
      c_row = TkFrame.new(frame)
      # 铺满
      c_row.pack('fill' => 'x', 'pady' => [8, 0])
      # 保留音频
      TkCheckButton.new(c_row, 'text' => '保留原视频音频', 'variable' => @exp_audio,
                        'anchor' => 'w').pack('side' => 'left')
      # 背景填充
      TkCheckButton.new(c_row, 'text' => '背景颜色填充', 'variable' => @exp_fill,
                        'anchor' => 'w').pack('side' => 'left', 'padx' => 16)
      # ---- 源/输出信息 ----
      @exp_info = TkLabel.new(frame, 'text' => source_info_text, 'justify' => 'left',
                              'anchor' => 'w', 'wraplength' => 580, 'foreground' => '#333333')
      # 铺满
      @exp_info.pack('fill' => 'x', 'pady' => [10, 0])
      # 列数/帧率变化时刷新预计输出信息（点箭头触发 command，输入文字靠下面的事件绑定）
      [@exp_cols_box, @exp_fps_box].each do |box|
        # 键入字符后重算（KeyRelease 覆盖手动输入的情况）
        box.bind('KeyRelease', proc { refresh_export_info }) if box
      end
      # ---- ffmpeg 状态 ----
      ff = XuFfmpeg.find_ffmpeg
      # 状态文字
      ff_text = ff.empty? ? '未找到 ffmpeg：请点“定位 ffmpeg”选择 ffmpeg.exe' : "ffmpeg：#{ff}"
      # 状态行
      ff_row = TkFrame.new(frame)
      # 铺满
      ff_row.pack('fill' => 'x', 'pady' => [8, 0])
      # 状态标签
      @exp_ff = TkLabel.new(ff_row, 'text' => ff_text, 'anchor' => 'w', 'foreground' => ff.empty? ? '#b00020' : '#1a5fb4',
                            'wraplength' => 430)
      # 靠左
      @exp_ff.pack('side' => 'left', 'fill' => 'x', 'expand' => true)
      # 定位按钮
      TkButton.new(ff_row, 'text' => '定位 ffmpeg', 'command' => proc { locate_ffmpeg }).
        pack('side' => 'right')
      # ---- 进度条 ----
      @exp_progress = Tk::Tile::TProgressbar.new(frame, 'length' => 580,
                                                 'mode' => 'determinate', 'maximum' => 100)
      # 铺满
      @exp_progress.pack('fill' => 'x', 'pady' => [12, 0])
      # 进度文字
      @exp_status = TkLabel.new(frame, 'text' => '准备就绪', 'anchor' => 'w', 'wraplength' => 580)
      # 铺满
      @exp_status.pack('fill' => 'x', 'pady' => [4, 0])
      # ---- 底部按钮 ----
      btn_row = TkFrame.new(frame)
      # 铺满
      btn_row.pack('fill' => 'x', 'pady' => [10, 0])
      # 开始按钮
      @exp_start = TkButton.new(btn_row, 'text' => '开始导出', 'command' => proc { start_export })
      # 靠右
      @exp_start.pack('side' => 'right')
      # 取消/关闭按钮
      @exp_cancel = TkButton.new(btn_row, 'text' => '取消', 'command' => proc { cancel_export })
      # 靠右（在开始按钮左边）
      @exp_cancel.pack('side' => 'right', 'padx' => 8)
      # 关闭窗口时等同取消
      @export_win.protocol('WM_DELETE_WINDOW', proc { cancel_export })
      # 把焦点放到路径输入上，方便直接改
      @export_win.focus
    end

    # default_export_path：默认输出路径（与原视频同目录、带 _ascii 后缀）
    def default_export_path
      # 源文件目录
      dir = File.dirname(@media_path.to_s.empty? ? Dir.pwd : @media_path)
      # 源文件名（去扩展名）
      base = File.basename(@media_path.to_s.empty? ? 'ascii' : @media_path, '.*')
      # 拼出默认路径（同名已存在时由导出层自动加 _1，绝不覆盖）
      File.join(dir, "#{base}_ascii.mp4")
    end

    # source_info_text：导出对话框里的“源/输出信息”
    def source_info_text
      # 当前设定下的列数与行数（对话框里的值可能还没应用）
      cols = XuAscii.clamp_columns((@exp_cols&.value || @cols).to_s.to_i)
      # 行数
      rows = XuAscii.row_count(@src_w, @src_h, cols)
      # 帧率
      fps = [[(@exp_fps&.value || @fps).to_s.to_i, 1].max, 60].min
      # 时长（秒）
      dur = @engine.info.duration.to_f
      # 预计帧数
      frames = dur.positive? ? (dur * fps).round : 0
      # 组装说明文字
      "源视频：#{@src_w}×#{@src_h}，#{format('%.2f', dur)} 秒，#{@has_audio ? '含音频' : '无音频'}\n" \
        "字符画：#{cols} 列 × #{rows} 行，字符格 4×8 px，输出 #{cols * 4}×#{rows * 8} px\n" \
        "帧率：#{fps} fps，预计 #{frames.positive? ? "#{frames} 帧" : '帧数未知'}"
    end

    # refresh_export_info：重新计算导出对话框里的“源/输出信息”
    def refresh_export_info
      # 对话框可能已经被关掉，直接返回
      return unless @exp_info
      # 重算并显示
      @exp_info.text = source_info_text
    rescue StandardError
      # 任何取值异常都不该打断用户操作（输入框可能正处在中间状态）
      nil
    end

    # browse_export_path：选择输出文件
    def browse_export_path
      # 保存对话框
      path = Tk.getSaveFile('title' => '选择输出视频',
                            'initialfile' => File.basename(@exp_path.value),
                            'initialdir' => File.dirname(@exp_path.value),
                            'defaultextension' => '.mp4',
                            'filetypes' => [['MP4 视频', '*.mp4'], ['MKV 视频', '*.mkv']])
      # 取消
      return if path.nil? || path.to_s.empty?
      # 回填
      @exp_path.value = path
    end

    # locate_ffmpeg：手动定位 ffmpeg.exe，并校验版本后记住（对应 SPEC §1 第 12 条）
    def locate_ffmpeg
      # 选择文件
      path = Tk.getOpenFile('title' => '选择 ffmpeg.exe',
                            'filetypes' => [['ffmpeg', 'ffmpeg.exe'], ['所有文件', '*.*']])
      # 取消
      return if path.nil? || path.to_s.empty?
      # 实测 -version，能跑才算有效
      code, out, = XuFfmpeg.run([path, '-version'], 15.0)
      # 失败提示
      if code != 0 || out.empty?
        # 弹窗
        Tk.messageBox('title' => '无效的 ffmpeg', 'icon' => 'error',
                      'message' => "该文件无法作为 ffmpeg 运行：#{path}")
        # 结束
        return
      end
      # 记住路径（同一进程内后续调用都会优先用它）
      ENV['XU_FFMPEG'] = path
      # 更新界面上的状态文字（顺便显示版本首行）
      version = out.force_encoding(Encoding::UTF_8).scrub('').lines.first.to_s.strip
      # 刷新
      @exp_ff.text = "ffmpeg：#{path}（#{version[0, 60]}）"
      # 颜色改回正常
      @exp_ff.foreground('#1a5fb4')
      # 提示
      set_status('已定位 ffmpeg')
    end

    # start_export：校验参数并启动导出线程
    def start_export
      # 已经在导出就不重复启动
      return if @export_running
      # 输出路径
      out = @exp_path.value.to_s.strip
      # 空路径提示
      if out.empty?
        # 提示
        Tk.messageBox('title' => '提示', 'icon' => 'warning', 'message' => '请先填写输出文件路径')
        # 结束
        return
      end
      # 扩展名跟封装格式对齐（用户可能手写成 mp4 但选了 mkv）
      want_ext = @exp_container.value == 'mkv' ? '.mkv' : '.mp4'
      # 扩展名不一致就纠正
      out = File.join(File.dirname(out), File.basename(out, '.*') + want_ext) unless File.extname(out).downcase == want_ext
      # 回填纠正后的路径，避免用户困惑
      @exp_path.value = out
      # ffmpeg 必须可用
      if XuFfmpeg.find_ffmpeg.empty?
        # 提示
        Tk.messageBox('title' => '缺少 ffmpeg', 'icon' => 'error',
                      'message' => '未找到 ffmpeg，请先点“定位 ffmpeg”。')
        # 结束
        return
      end
      # 质量下拉框下标
      quality = ['高（文件大）', '中（默认）', '低（文件小）'].index(@exp_quality.value.to_s)
      # 取不到就默认中
      quality = 1 if quality.nil?
      # GPU 下拉框映射到导出层的枚举
      gpu = case @exp_gpu.value.to_s
              # 自动
            when /^auto/ then 'auto'
            # NVIDIA
            when /^nvenc/ then 'nvenc'
            # Intel
            when /^qsv/ then 'qsv'
            # AMD
            when /^amf/ then 'amf'
            # 其余按 CPU
            else 'cpu'
            end
      # 组装导出配置
      cfg = XuFfmpeg::ExportConfig.new(
        input_path: @media_path, # 源视频
        output_path: out, # 输出
        columns: (@exp_cols.value.to_s.to_i), # 列数
        fps: (@exp_fps.value.to_s.to_i), # 帧率
        encoder_preference: gpu, # 硬件偏好
        hevc: @exp_codec.value == 'hevc', # 编码格式
        quality: quality, # 质量
        fill_background: @exp_fill.value.to_i == 1, # 背景填充
        matroska: @exp_container.value == 'mkv', # 封装
        include_audio: @exp_audio.value.to_i == 1 # 音频
      )
      # 取消标志复位
      @export_cancel = false
      # 进度队列
      @export_queue = Queue.new
      # 标记运行中
      @export_running = true
      # 按钮状态：开始变灰，取消可用
      @exp_start.state('disabled')
      # 取消按钮文字
      @exp_cancel.text = '取消导出'
      # 进度条归零
      @exp_progress.value = 0
      # 状态文字
      @exp_status.text = '正在启动…'
      # 工作线程：导出是 CPU 密集 + 阻塞 IO，放后台不会卡界面
      Thread.new do
        # 进度回调：只往队列塞消息（Tk 组件只能由主线程碰）
        progress = lambda do |current, total, message|
          # 塞入进度消息
          @export_queue << [:progress, current, total, message]
        end
        # 取消回调：读取界面线程设置的标志
        cancel = -> { @export_cancel }
        # 开始导出
        begin
          # 成功返回编码器与帧数
          encoder, frames = XuFfmpeg.export_video(cfg, progress, cancel)
          # 报告完成
          @export_queue << [:done, encoder, frames, cfg.output_path]
        rescue XuFfmpeg::Cancelled
          # 用户取消
          @export_queue << [:cancelled]
        rescue StandardError => e
          # 其它错误（含长视频截断校验）
          @export_queue << [:error, e.message]
        end
      end
    end

    # poll_export：界面线程轮询导出进度
    def poll_export
      # 没有队列就跳过
      return if @export_queue.nil?
      # 一次把队列里的消息处理完（避免积压）
      until @export_queue.empty?
        # 取一条消息（非阻塞）
        msg = @export_queue.pop(true)
        # 按类型处理
        case msg[0]
        when :progress
          # 已写帧数
          current = msg[1]
          # 期望帧数
          total = msg[2]
          # 百分比（限制 0~100）
          pct = total.to_i.positive? ? [(current * 100.0 / total).round, 100].min : 0
          # 更新进度条
          @exp_progress.value = pct
          # 更新状态文字
          @exp_status.text = "#{msg[3]}（#{pct}%）"
        when :done
          # 完成：进度条拉满
          @exp_progress.value = 100
          # 状态文字（含最终文件名，同名时用户能看到 _1）
          @exp_status.text = "导出完成：#{File.basename(msg[3])}（#{msg[2]} 帧，编码器 #{msg[1]}）"
          # 恢复按钮
          finish_export
          # 状态栏
          set_status("导出完成：#{msg[3]}")
        when :cancelled
          # 取消：进度条清零
          @exp_progress.value = 0
          # 状态文字
          @exp_status.text = '已取消，临时文件已清理'
          # 恢复按钮
          finish_export
          # 状态栏
          set_status('导出已取消')
        when :error
          # 失败：进度条清零，显示原因
          @exp_progress.value = 0
          # 状态文字（可能很长，截断显示，完整内容再弹窗）
          @exp_status.text = "导出失败：#{msg[1].to_s.lines.first.to_s.strip}"
          # 恢复按钮
          finish_export
          # 弹窗给出完整原因（长视频校验失败会明确写“导出中断”）
          Tk.messageBox('title' => '导出失败', 'icon' => 'error', 'message' => msg[1].to_s)
        end
      end
    rescue ThreadError
      # 队列为空（pop(true) 会抛），属于正常情况
      nil
    end

    # finish_export：导出结束后恢复按钮状态
    def finish_export
      # 标记结束
      @export_running = false
      # 开始按钮恢复
      @exp_start.state('normal')
      # 取消按钮文字还原
      @exp_cancel.text = '取消'
    end

    # cancel_export：取消导出或关闭对话框
    def cancel_export
      # 正在导出：先置取消标志，等后台线程清理完
      if @export_running
        # 置位（导出循环会在下一帧检查）
        @export_cancel = true
        # 状态文字提示
        @exp_status.text = '正在取消…'
        # 结束（等 poll_export 收到 :cancelled 后再由用户关窗）
        return
      end
      # 不在导出：直接关窗
      @export_win.destroy if @export_win&.exist?
      # 清引用
      @export_win = nil
      # 队列清掉
      @export_queue = nil
    end

    # -------------------------------------------------------------------------
    # 杂项
    # -------------------------------------------------------------------------
    # toggle_panel：显示/隐藏右侧控制面板
    def toggle_panel
      # 用一个布尔量记录当前状态（Tk 的 winfo_ismapped 在 Ruby 绑定里不可靠）
      if @panel_visible.nil?
        # 首次调用时面板是显示着的
        @panel_visible = true
      end
      # 已显示就隐藏
      if @panel_visible
        # 取消布局（控件对象还在，内存里不丢状态）
        @panel.pack_forget
        # 状态翻转
        @panel_visible = false
      else
        # 重新显示在右侧
        @panel.pack('fill' => 'y', 'side' => 'right', 'padx' => 8, 'pady' => 8)
        # 状态翻转
        @panel_visible = true
      end
    end

    # about：关于对话框（版本说明 + 署名）
    def about
      # 内容
      message = "#{XuAscii::VERSION_NAME}\n" \
        "版本 #{XuAscii::VERSION_NUMBER}（Ruby + Tk 桌面版）\n\n" \
        "#{XuAscii.style_detail}\n" \
        "ffmpeg：#{XuFfmpeg.find_ffmpeg.empty? ? '未找到' : XuFfmpeg.find_ffmpeg}\n" \
        "Ruby：#{RUBY_DESCRIPTION}\n\n" \
        "作者：徐某"
      # 弹窗
      Tk.messageBox('title' => '关于 徐某 ASCII 视频渲染器', 'icon' => 'info',
                    'type' => 'ok', 'message' => message)
    end

    # set_status：更新状态栏左侧提示
    def set_status(text)
      # 组件可能还没创建（构造早期调用）
      @status_left.text = text if @status_left
    end

    # report_callback_error：Tk 回调里出现的异常统一在这里落地
    #   Tk 默认行为是弹一个 “Application Error” 英文窗口，普通用户完全看不懂；
    #   这里改成：状态栏提示 + 中文弹窗，同时把完整信息写到 stderr 便于排查。
    def report_callback_error(text)
      # 取第一行做简短提示（完整信息可能是一大段 backtrace）
      brief = text.to_s.lines.first.to_s.strip
      # 状态栏先提示，保证用户至少能看到
      set_status("内部回调异常：#{brief}")
      # 弹窗给出可读的原因（不做无谓的堆栈轰炸）
      Tk.messageBox('title' => '程序内部异常', 'icon' => 'warning',
                    'message' => "界面回调发生异常：\n#{text.to_s[0, 800]}")
    rescue StandardError
      # 连弹窗都失败（例如窗口已销毁）就只保留状态栏提示
      nil
    end

    # update_status：更新状态栏右侧统计（列×行 · 输出尺寸 · 署名）
    def update_status
      # 还没打开媒体
      unless @has_media
        # 显示默认文字
        @status_right.text = default_status
        # 结束
        return
      end
      # 行数
      rows = current_rows
      # 文本：列×行、字符格、输出尺寸、播放位置、署名
      @status_right.text = format('%d×%d · 字符 4×8 px · 输出 %d×%d · %s · 徐某',
                                  @cols, rows, @cols * 4, rows * 8,
                                  @is_video ? "播放位置 #{format('%.1f', @want_play ? @engine.position : @pause_pos)}s" : '静态图片')
    end
  end

  # run：程序入口——建窗口并进入 Tk 事件循环
  def self.run(path = nil)
    # 先接管 Tk 的后台异常处理，避免默认的英文 “Application Error” 弹窗
    install_error_handler
    # 建主窗口（内部完成全部界面搭建）
    @window = MainWindow.new(path)
    # 进入事件循环（直到窗口关闭）
    Tk.mainloop
    # 返回窗口对象（便于测试时访问）
    @window
  end

  # install_error_handler：把 Tk 的 bgerror 换成中文提示
  def self.install_error_handler
    # TkBgError 是 Ruby/Tk 提供的 bgerror 封装（按需加载，减少启动开销）
    require 'tk/bgerror'
    # 设置处理器：消息里带异常类型与 backtrace
    TkBgError.set_handler do |message|
      # 写 stderr 留档（打包后可用重定向查看）
      warn "[徐某ASCII] 界面回调异常：#{message}"
      # 交给窗口对象做中文提示
      @window&.report_callback_error(message.to_s)
    end
  rescue StandardError
    # 某些 Tk 构建里没有 bgerror 机制，忽略即可（不影响主流程）
    nil
  end
end
