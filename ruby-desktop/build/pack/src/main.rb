# -*- coding: utf-8 -*-
# 徐某 ASCII 视频渲染器（Ruby + Tk 版）入口，作者：徐某
#
# 两种运行方式（与原版 Qt / Python 版完全一致）：
#   1) 双击或直接运行：打开图形界面；
#   2) 命令行参数：无界面渲染 / 导出 / 探测 / 自检，便于自动化验证与批量处理。
# 命令行参数一览（SPEC §7）：
#   --selftest
#   --render       <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
#   --export-text  <图片> <输出txt> [列数]
#   --probe        <视频>
#   --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc]
#                  [质量0-2] [填充0/1] [mp4|mkv]
require_relative 'xu_ascii' # 渲染引擎（纯 Ruby）
require_relative 'xu_ffmpeg' # ffmpeg / ffprobe / ffplay 封装
require 'tmpdir' # 自检用的临时目录
require 'fileutils' # 自检结束时清理临时目录

# 统一入口模块：把所有命令行子命令写成方法，读者一眼能看出支持哪些能力
module XuMouMain
  # EXIT_* 退出码约定：与 Python 版保持一致，方便脚本判断失败原因
  EXIT_OK = 0 # 成功
  EXIT_USAGE = 2 # 参数不对 / 输入文件读不了
  EXIT_RENDER = 3 # 渲染或写文件失败
  EXIT_EXPORT = 4 # 视频导出失败
  EXIT_PROBE = 5 # 媒体探测失败

  # print_err：错误信息统一写 stderr，方便脚本捕获（不污染 stdout 的正常输出）
  def self.print_err(message)
    # warn 会自动补换行并写到 stderr
    warn message
  end

  # ---------------------------------------------------------------------------
  # 图形界面所需的 Tcl/Tk 运行库定位
  # ---------------------------------------------------------------------------
  # setup_tk_env：在 require 'tk' 之前把 Tcl/Tk 脚本库路径告诉解释器
  #   为什么需要：随包分发的 Tcl/Tk 是“便携”安装，没有写进注册表，tcltklib 找不到
  #   编译期默认路径（那是构建机上的 /ucrt64/...），必须用环境变量指定。
  def self.setup_tk_env
    # 运行时目录：ruby-desktop/runtime/ruby（打包后是 <解压目录>/runtime/ruby）
    ruby_root = File.join(XuAscii.app_root, 'runtime', 'ruby')
    # Tcl 脚本库（init.tcl 所在目录）
    tcl_lib = File.join(ruby_root, 'lib', 'tcltk', 'tcl8.6')
    # Tk 脚本库（tk.tcl 所在目录）
    tk_lib = File.join(ruby_root, 'lib', 'tcltk', 'tk8.6')
    # 只有目录真实存在才设置，避免覆盖用户自己安装的 Tcl/Tk
    ENV['TCL_LIBRARY'] = tcl_lib if File.directory?(tcl_lib)
    # 同上
    ENV['TK_LIBRARY'] = tk_lib if File.directory?(tk_lib)
    # 把 runtime/ruby/bin 放到 PATH 最前面：tcl86t.dll / tk86t.dll 在那里，
    #   Windows 加载 DLL 时按 PATH 顺序查找，这样就不需要额外的 manifest
    ruby_bin = File.join(ruby_root, 'bin')
    # 目录存在才改 PATH
    if File.directory?(ruby_bin)
      # 去掉重复项后前置，避免 PATH 越来越长
      parts = ENV['PATH'].to_s.split(File::PATH_SEPARATOR).reject { |p| p.casecmp?(ruby_bin) }
      # 拼回 PATH
      ENV['PATH'] = ([ruby_bin] + parts).join(File::PATH_SEPARATOR)
    end
  end

  # ---------------------------------------------------------------------------
  # 子命令：--render 图片 → 彩色字符画 PNG
  # ---------------------------------------------------------------------------
  # cmd_render：参数 [输入图片, 输出png, 列数, 格宽, 格高, 填充0/1]
  def self.cmd_render(argv)
    # 至少要有输入和输出两个参数
    if argv.length < 2
      print_err('用法：--render 输入图片 输出png [列数] [格宽] [格高] [填充0/1]')
      return EXIT_USAGE
    end
    # 输入图片路径
    src = argv[0]
    # 输出 PNG 路径
    dst = argv[1]
    # 列数，默认 300（与原版滑块默认值一致）
    cols = argv[2] ? argv[2].to_i : 300
    # 字符格宽，默认 4（SPEC 规定固定 4×8，这里保留参数只为命令行兼容）
    cell_w = argv[3] ? argv[3].to_i : XuAscii::CELL_W
    # 字符格高，默认 8
    cell_h = argv[4] ? argv[4].to_i : XuAscii::CELL_H
    # 背景填充开关：显式传 "0" 才关闭
    fill = argv[5].nil? ? true : argv[5] != '0'
    # 输入文件不存在就没必要继续
    unless File.file?(src)
      print_err("无法读取图片：#{src}")
      return EXIT_USAGE
    end
    # 先探测图片尺寸（ffprobe 对图片同样有效）
    info = XuFfmpeg.probe_media(src)
    # 尺寸非法说明不是可识别的图片
    if info.width <= 0 || info.height <= 0
      print_err("无法识别图片尺寸：#{info.error}")
      return EXIT_USAGE
    end
    # 列数夹到合法区间
    cols = XuAscii.clamp_columns(cols)
    # 按原图比例换算行数（用调用方给的格宽格高，便于验证不同参数）
    rows = XuAscii.row_count(info.width, info.height, cols, cell_w, cell_h)
    # 交给 ffmpeg 解码并缩放到网格尺寸（这样 Ruby 侧不需要任何图像库）
    grid = XuFfmpeg.decode_image_grid(src, cols, rows)
    # 解码失败
    if grid.nil?
      print_err("解码图片失败：#{src}")
      return EXIT_RENDER
    end
    # 渲染成字符画（rgb 字节串）
    art = XuAscii.render_grid(grid, cols, rows, fill)
    # 空结果说明上游参数有问题
    if art.empty?
      print_err("渲染失败：#{dst}")
      return EXIT_RENDER
    end
    # 写 PNG（纯 Ruby 编码，不依赖 rmagick）
    unless XuAscii.save_png(dst, cols * XuAscii::CELL_W, rows * XuAscii::CELL_H, art)
      print_err("保存 PNG 失败：#{dst}")
      return EXIT_RENDER
    end
    # 成功时打印尺寸，便于脚本核对
    puts "rendered #{dst} #{cols * XuAscii::CELL_W}x#{rows * XuAscii::CELL_H}"
    # 返回成功
    EXIT_OK
  end

  # ---------------------------------------------------------------------------
  # 子命令：--export-text 图片 → TXT 字符画
  # ---------------------------------------------------------------------------
  # cmd_export_text：参数 [输入图片, 输出txt, 列数]
  def self.cmd_export_text(argv)
    # 参数个数校验
    if argv.length < 2
      print_err('用法：--export-text 输入图片 输出txt [列数]')
      return EXIT_USAGE
    end
    # 输入图片
    src = argv[0]
    # 输出文本
    dst = argv[1]
    # 列数默认 300
    cols = argv[2] ? argv[2].to_i : 300
    # 文件必须存在
    unless File.file?(src)
      print_err("无法读取图片：#{src}")
      return EXIT_USAGE
    end
    # 探测尺寸
    info = XuFfmpeg.probe_media(src)
    # 尺寸非法直接失败
    if info.width <= 0 || info.height <= 0
      print_err("无法识别图片尺寸：#{info.error}")
      return EXIT_USAGE
    end
    # 列数夹取
    cols = XuAscii.clamp_columns(cols)
    # 行数换算
    rows = XuAscii.row_count(info.width, info.height, cols)
    # 解码成网格
    grid = XuFfmpeg.decode_image_grid(src, cols, rows)
    # 解码失败
    if grid.nil?
      print_err("解码图片失败：#{src}")
      return EXIT_RENDER
    end
    # 生成文本字符画
    text = XuAscii.text_art_grid(grid, cols, rows)
    # 空文本视为失败
    if text.empty?
      print_err('生成字符文本失败')
      return EXIT_RENDER
    end
    # 写入文件（二进制写 + 长度校验，避免编码/磁盘问题造成静默截断）
    begin
      # 转成 UTF-8 字节（字符都是 ASCII，长度与字符数一致）
      data = text.encode(Encoding::UTF_8)
      # 二进制写入
      File.binwrite(dst, data)
      # 写完再确认长度
      raise IOError, '写入不完整' if File.size(dst) != data.bytesize
    rescue SystemCallError, IOError => e
      # 磁盘满 / 无权限 / 长度不符
      print_err("导出 TXT 失败：#{e.message}")
      return EXIT_RENDER
    end
    # 打印字符数，便于核对
    puts "exported #{dst} (#{text.length} chars)"
    # 成功
    EXIT_OK
  end

  # ---------------------------------------------------------------------------
  # 子命令：--probe 打印媒体信息
  # ---------------------------------------------------------------------------
  # cmd_probe：参数 [视频]
  def self.cmd_probe(argv)
    # 至少要一个文件参数
    if argv.empty?
      print_err('用法：--probe 输入视频')
      return EXIT_USAGE
    end
    # 探测
    info = XuFfmpeg.probe_media(argv[0])
    # 拿不到尺寸就是失败
    if info.width <= 0
      print_err("读取视频信息失败：#{info.error}")
      return EXIT_PROBE
    end
    # 输出与原版一致的三个关键字段
    puts format('video %dx%d duration=%.3f audio=%d',
                info.width, info.height, info.duration, info.has_audio ? 1 : 0)
    # 成功
    EXIT_OK
  end

  # ---------------------------------------------------------------------------
  # 子命令：--export-video 导出整段字符视频
  # ---------------------------------------------------------------------------
  # cmd_export_video：参数 [输入, 输出, 列数, fps, 编码器, h264|hevc, 质量, 填充, mp4|mkv]
  def self.cmd_export_video(argv)
    # 输入输出是必填的
    if argv.length < 2
      print_err('用法：--export-video 输入 输出 [列数] [fps] [auto|cpu|nvenc|qsv|amf] ' \
                  '[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]')
      return EXIT_USAGE
    end
    # 组装导出参数（缺省值与原版一致：300 列 / 24fps / auto / H.264 / 中质量 / 填充 / mp4）
    cfg = XuFfmpeg::ExportConfig.new(
      input_path: argv[0], # 输入视频
      output_path: argv[1], # 输出路径
      columns: argv[2] ? argv[2].to_i : 300, # 列数
      fps: argv[3] ? argv[3].to_i : 24, # 帧率
      encoder_preference: argv[4] || 'auto', # 编码器偏好
      hevc: argv[5].to_s.downcase == 'hevc', # 编码格式
      quality: argv[6] ? argv[6].to_i : 1, # 质量档位
      fill_background: argv[7].nil? ? true : argv[7] != '0', # 背景填充
      matroska: argv[8].to_s.downcase == 'mkv', # 封装格式
      include_audio: true # 命令行默认保留音频
    )
    # 没有 ffmpeg 直接报错（界面里会引导用户定位，这里只提示）
    if XuFfmpeg.find_ffmpeg.empty?
      print_err('未找到 ffmpeg')
      return EXIT_EXPORT
    end
    # 进度回调：命令行直接打印（内部已按 0.4 秒节流，不会刷屏）
    progress = lambda do |_current, _total, message|
      # 每行前面加提示符，便于和错误信息区分
      puts message
      # 立即刷新，重定向到文件时也能实时看到
      $stdout.flush
    end
    # 取消回调：命令行下永远不取消（Ctrl+C 直接终止进程即可）
    cancel = -> { false }
    # 开始导出
    begin
      # 返回实际使用的编码器与帧数
      encoder, frames = XuFfmpeg.export_video(cfg, progress, cancel)
    rescue XuFfmpeg::ExportError => e
      # 导出失败（含“导出中断”“时长异常”等长视频校验）
      print_err("导出失败：#{e.message}")
      return EXIT_EXPORT
    rescue XuFfmpeg::Cancelled
      # 命令行不会走到这里，留作防御
      print_err('导出已取消')
      return EXIT_EXPORT
    end
    # 打印结果
    puts "exported #{cfg.output_path} encoder=#{encoder} frames=#{frames}"
    # 成功
    EXIT_OK
  end

  # ---------------------------------------------------------------------------
  # 子命令：--selftest 无界面自检（CI / 交付验收用）
  # ---------------------------------------------------------------------------
  # cmd_selftest：验证图集加载、渲染、TXT、PNG、长视频修复、同名防覆盖、错误路径
  def self.cmd_selftest
    # 打印项目署名，方便确认跑的是本版本
    puts '== 徐某 ASCII 自检开始（Ruby + Tk 版）=='
    # ---------------- 1) 图集加载 ----------------
    # 图集必须正好 95 个字符
    raise '图集字符数不对' unless XuAscii::MASKS.length == 95
    # 每个字符必须正好 4×8 = 32 个蒙版值
    raise '图集蒙版尺寸不对' unless XuAscii::MASKS.all? { |m| m.length == 32 }
    # 查找表必须 256 项
    raise '查找表长度不对' unless XuAscii::LOOKUP.length == 256
    # 全部通过才打印
    puts "[ok] 图集加载 95 字符 × 4×8 蒙版，查找表 256 项"

    # ---------------- 2) 渲染尺寸 ----------------
    # 合成 640×360 的渐变网格（不依赖任何外部素材）
    cols = 120
    # 行数按公式换算
    rows = XuAscii.row_count(640, 360, cols)
    # 网格必须是 cols×rows
    grid = XuAscii.gradient_grid(cols, rows)
    # 渲染
    art = XuAscii.render_grid(grid, cols, rows, true)
    # 输出字节数必须等于 rows*8 × cols*4 × 3
    expect = rows * XuAscii::CELL_H * cols * XuAscii::CELL_W * 3
    raise "渲染尺寸不对：#{art.bytesize} != #{expect}" unless art.bytesize == expect
    # 画面不能全黑（否则说明查表/蒙版有问题）
    raise '渲染结果全黑' if art.bytes.empty? || art.bytes.max.zero?
    # 打印尺寸信息
    puts "[ok] 渲染尺寸 #{cols * 4}x#{rows * 8}（#{cols} 列 × #{rows} 行，#{art.bytesize} 字节）"

    # ---------------- 3) TXT 字符画 ----------------
    # 生成文本
    text = XuAscii.text_art_grid(grid, cols, rows)
    # 行数必须正好是 rows（每行一个换行）
    raise "TXT 行数不对：#{text.count("\n")}" unless text.count("\n") == rows
    # 内容不能为空
    raise 'TXT 内容为空' if text.strip.empty?
    # 打印字符数
    puts "[ok] TXT 字符画 #{text.length} 字符 / #{rows} 行"

    # ---------------- 4) PNG 编码 ----------------
    # 临时目录里写一张，验证文件头与可解码性
    Dir.mktmpdir('xu-ruby-selftest-') do |dir|
      # 输出路径
      png = File.join(dir, 'art.png')
      # 写 PNG
      raise '保存 PNG 失败' unless XuAscii.save_png(png, cols * 4, rows * 8, art)
      # 读回前 8 字节校验 PNG 签名
      magic = File.binread(png, 8)
      # 签名必须完全一致
      raise 'PNG 签名不对' unless magic == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A].pack('C*')
      # 用 ffprobe 再确认一遍能被解码（有 ffmpeg 时）
      if XuFfmpeg.find_ffmpeg.empty?
        # 没 ffmpeg 就只报告文件大小
        puts "[ok] PNG 编码 #{File.size(png)} 字节（未安装 ffmpeg，跳过解码校验）"
      else
        # 探测产物
        info = XuFfmpeg.probe_media(png)
        # 尺寸必须与渲染结果一致
        raise "PNG 尺寸不对：#{info.width}x#{info.height}" unless info.width == cols * 4 && info.height == rows * 8
        # 打印结果
        puts "[ok] PNG 编码 #{File.size(png)} 字节，ffprobe 识别为 #{info.width}x#{info.height}"
      end
    end

    # ---------------- 5) 错误路径 ----------------
    # 不存在的图片必须返回 nil 而不是抛异常
    raise '错误路径未按预期失败' unless XuFfmpeg.decode_image_grid('/no/such/file.png', 10, 10).nil?
    # 不存在的视频导出必须抛 ExportError
    begin
      # 用一个明显不存在的路径
      XuFfmpeg.export_video(
        XuFfmpeg::ExportConfig.new(input_path: '/no/such/video.mp4', output_path: 'x.mp4',
                                   columns: 80, fps: 10), ->(*_a) {}, -> { false }
      )
      # 没抛异常就是错的
      raise '导出错误路径未按预期失败'
    rescue XuFfmpeg::ExportError
      # 预期行为
      nil
    end
    # 打印通过
    puts '[ok] 错误路径处理正确（图片解码返回 nil、导出抛 ExportError）'

    # ---------------- 6) 长视频修复 ----------------
    # 找 ffmpeg
    ffmpeg = XuFfmpeg.find_ffmpeg
    # 没有 ffmpeg 就没法做导出相关自检，明确告知
    if ffmpeg.empty?
      puts '[warn] 未找到 ffmpeg，跳过导出与长视频修复自检'
      puts '== 自检（部分）通过 =='
      return EXIT_OK
    end
    # 建临时目录做导出实验
    Dir.mktmpdir('xu-ruby-export-') do |dir|
      # 源视频：4 秒画面 + 1 秒音频（这正是原版被截断的典型场景）
      src = File.join(dir, 'long.mp4')
      # 输出文件
      out = File.join(dir, 'out.mp4')
      # 用 lavfi 合成：testsrc2 出画面，sine 出声音
      gen = [ffmpeg, '-hide_banner', '-v', 'error', '-y',
             '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=10:duration=4',
             '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1',
             '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
             '-c:a', 'aac', src]
      # 生成测试视频
      code, = XuFfmpeg.run(gen, 120.0)
      # 生成失败就跳过（不把环境问题当成代码问题）
      if code != 0 || !File.file?(src)
        puts '[warn] 生成测试视频失败，跳过导出自检'
        puts '== 自检（部分）通过 =='
        return EXIT_OK
      end
      # 读取源信息，确认“4 秒画面 + 1 秒音频”这个前提
      info = XuFfmpeg.probe_media(src)
      # 尺寸必须是 320×240 且有音轨
      raise "测试视频信息异常：#{info.width}x#{info.height} audio=#{info.has_audio}" unless info.width == 320 && info.has_audio
      # 导出配置：80 列 / 10fps / CPU 编码 / 中质量 / 保留音频
      cfg = XuFfmpeg::ExportConfig.new(input_path: src, output_path: out, columns: 80, fps: 10,
                                       encoder_preference: 'cpu', hevc: false, quality: 2,
                                       fill_background: true, matroska: false, include_audio: true)
      # 静默进度（自检不需要刷屏）
      quiet = ->(*_a) {}
      # 计时，顺便报告渲染速度
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # 第一次导出
      encoder, frames = XuFfmpeg.export_video(cfg, quiet, -> { false })
      # 耗时
      cost = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      # 产物必须存在
      raise '导出文件不存在' unless File.file?(out)
      # 探测产物时长
      produced = XuFfmpeg.probe_media(out)
      # 关键断言：输出时长应接近 4 秒（视频长度），而不是 1 秒（音频长度）
      raise format('长视频截断校验失败：输出 %.2fs（应为 4s 左右）', produced.duration) unless (produced.duration - 4.0).abs < 0.5
      # 打印结果
      puts format('[ok] 长视频/短音频导出 %.2fs，%d 帧，编码器 %s（耗时 %.1fs）',
                  produced.duration, frames, encoder, cost)

      # ---------------- 7) 同名防覆盖 ----------------
      # 再导出到同一路径，程序必须自动改名成 _1，且原文件不被改动
      before = File.size(out)
      # 第二次导出
      _, frames2 = XuFfmpeg.export_video(cfg, quiet, -> { false })
      # 原文件必须还在且大小不变
      raise '原输出被覆盖/删除' unless File.file?(out) && File.size(out) == before
      # _1 文件必须存在
      raise '没有生成防覆盖的 _1 文件' unless File.file?(File.join(dir, 'out_1.mp4'))
      # 打印结果
      puts "[ok] 同名导出自动改名为 out_1.mp4（#{frames2} 帧），原文件未被覆盖"
    end

    # 全部通过
    puts '== 自检全部通过 =='
    # 成功退出
    EXIT_OK
  end

  # ---------------------------------------------------------------------------
  # main：解析命令行，决定走 GUI 还是某个子命令
  # ---------------------------------------------------------------------------
  def self.main(argv)
    # 去掉脚本名
    args = argv[1..] || []
    # --selftest 优先级最高（CI 会直接调用）
    return cmd_selftest if args.include?('--selftest')
    # --render 后面跟参数
    return cmd_render(args[args.index('--render') + 1..] || []) if args.include?('--render')
    # --export-text
    return cmd_export_text(args[args.index('--export-text') + 1..] || []) if args.include?('--export-text')
    # --probe
    return cmd_probe(args[args.index('--probe') + 1..] || []) if args.include?('--probe')
    # --export-video
    return cmd_export_video(args[args.index('--export-video') + 1..] || []) if args.include?('--export-video')
    # --help / -h：打印用法（避免用户一头雾水）
    if args.include?('--help') || args.include?('-h')
      puts '徐某 ASCII 视频渲染器（Ruby + Tk）'
      puts '  无参数            启动图形界面（可带一个视频/图片路径）'
      puts '  --selftest        运行自检'
      puts '  --render          图片 → PNG 字符画'
      puts '  --export-text     图片 → TXT 字符画'
      puts '  --probe           打印媒体信息'
      puts '  --export-video    导出整段字符视频'
      return EXIT_OK
    end
    # 默认进图形界面；允许带一个文件路径参数
    setup_tk_env
    # 延迟到真正需要时才加载 Tk，保证命令行子命令不依赖 Tk
    require_relative 'xu_app'
    # 第一个不以 - 开头的参数当作要打开的文件
    path = args.find { |a| !a.start_with?('-') }
    # 启动界面
    XuApp.run(path)
    # 正常退出
    EXIT_OK
  end
end

# 只有被当作主程序执行时才跑 main（被 require 时不执行，便于单元测试）
if __FILE__ == $PROGRAM_NAME
  # 打包成 GUI 程序后 stdout/stderr 可能为 nil，这里兜底成空设备，避免 puts 抛异常
  $stdout = File.open(File::NULL, 'w') if $stdout.nil?
  # 同上
  $stderr = File.open(File::NULL, 'w') if $stderr.nil?
  # 把脚本名补回 argv[0]，退出码交给系统
  exit XuMouMain.main([$PROGRAM_NAME] + ARGV)
end
