# -*- coding: utf-8 -*-
# 徐某 ffmpeg 工具层（Ruby 版）：定位、探测、播放、导出，作者：徐某
#
# 设计要点：
#   * 播放与导出全部基于随程序分发的 ffmpeg / ffprobe / ffplay，目标机器无需安装任何东西；
#   * 导出采用“解码进程 → 本程序渲染 → 编码进程”的流式管道，逐帧处理，长视频不占内存；
#   * 针对原版“长视频被截断却提示已完成”的 bug 做了强制修复（帧数 + 时长双重校验、
#     临时文件原子改名、同名自动加序号），细节见 export_video 内的注释与 SPEC.md 第 3 节。
require 'json' # ffprobe 的 -of json 输出用标准库解析
require 'securerandom' # 临时文件/日志名里的随机码，避免并发冲突
require 'tmpdir' # Dir.tmpdir：日志文件落系统临时目录
require 'rbconfig' # 判断宿主平台（Windows 需要给工具名补 .exe）
require_relative 'xu_ascii' # 渲染引擎：导出时逐帧调用它（保证与预览逐像素一致）

module XuFfmpeg
  # 是否是 Windows：决定可执行文件后缀与进程清理方式
  WINDOWS = RbConfig::CONFIG['host_os'] =~ /mswin|mingw|cygwin/ ? true : false
  # 子进程通用参数：不打印横幅、禁止从 stdin 读命令（否则 ffmpeg 会等按键卡住）
  BASE_FLAGS = ['-hide_banner', '-nostdin'].freeze

  # exe_name：按平台补全后缀；Windows 上 ffmpeg 必须是 ffmpeg.exe
  def self.exe_name(name)
    WINDOWS ? "#{name}.exe" : name
  end

  # candidate_dirs：可能存放 ffmpeg 的目录，按优先级排列（随包目录永远优先于系统安装）
  def self.candidate_dirs
    # 程序根目录：src 的上一级，打包态/开发态结构一致
    root = XuAscii.app_root
    # 上一级目录：开发态从 src/ 启动时，ffmpeg 可能在仓库兄弟目录，一并纳入候选
    parent = File.dirname(root)
    # 环境变量优先，便于批处理临时指定别的 ffmpeg
    env = ENV['XU_FFMPEG'].to_s
    # 候选列表：先是随包分发的目录，再是各种常见安装位置
    dirs = []
    # 环境变量可能指向目录，也可能直接指向 ffmpeg.exe
    if !env.empty?
      # File.file? 为真说明用户给的是可执行文件路径，取它的目录
      dirs << (File.file?(env) ? File.dirname(env) : env)
    end
    # 随包分发的 ffmpeg 目录（构建脚本会把三个 exe 复制/硬链接到这里）
    dirs << File.join(root, 'ffmpeg')
    # 有些发行版会多一层 bin
    dirs << File.join(root, 'ffmpeg', 'bin')
    # 开发态：仓库里 shared/ffmpeg/bin 也在上一级目录附近
    dirs << File.join(parent, 'ffmpeg')
    # 程序根目录本身（有人喜欢把 exe 直接放在一起）
    dirs << root
    # 单文件 exe 解压目录下的 bin
    dirs << File.join(root, 'bin')
    # Linux/macOS 常见位置（本项目主要面向 Windows，但保留跨平台能力）
    dirs << '/usr/bin'
    # Linux 另一常见位置
    dirs << '/usr/local/bin'
    # Windows 手工安装位置（不存在时 File.file? 会自动跳过）
    dirs << 'C:\ffmpeg\bin'
    # Windows 程序目录安装位置
    dirs << 'C:\Program Files\ffmpeg\bin'
    # 返回候选目录列表
    dirs
  end

  # find_tool：在候选目录与 PATH 中查找工具，返回绝对路径（找不到返回空串）
  def self.find_tool(name)
    # 补全平台后缀
    file = exe_name(name)
    # 先按候选目录逐个试探
    candidate_dirs.each do |dir|
      # 拼出完整路径
      path = File.join(dir, file)
      # 命中就直接返回绝对路径
      return File.expand_path(path) if File.file?(path)
    end
    # 再扫 PATH（手工实现，避免依赖 shutil 那类外部库）
    ENV['PATH'].to_s.split(File::PATH_SEPARATOR).each do |dir|
      # 空目录项跳过（PATH 里常见连续分隔符）
      next if dir.to_s.empty?
      # 拼出完整路径
      path = File.join(dir, file)
      # 命中即返回
      return File.expand_path(path) if File.file?(path)
    end
    # 全部失败：返回空串，由上层提示“未找到 ffmpeg”
    ''
  end

  # find_ffmpeg：定位主程序 ffmpeg
  def self.find_ffmpeg
    find_tool('ffmpeg')
  end

  # find_ffprobe：优先与 ffmpeg 同目录，保证版本匹配（混用不同版本会解析出诡异结果）
  def self.find_ffprobe(ffmpeg = '')
    # 先试 ffmpeg 同级目录
    if !ffmpeg.to_s.empty?
      # 同目录下的 ffprobe
      path = File.join(File.dirname(ffmpeg), exe_name('ffprobe'))
      # 存在就用它
      return File.expand_path(path) if File.file?(path)
    end
    # 退回到全局查找
    find_tool('ffprobe')
  end

  # find_ffplay：定位 ffplay（只用来播放原视频声音）
  def self.find_ffplay(ffmpeg = '')
    # 先试 ffmpeg 同级目录
    if !ffmpeg.to_s.empty?
      # 同目录下的 ffplay
      path = File.join(File.dirname(ffmpeg), exe_name('ffplay'))
      # 存在就用它
      return File.expand_path(path) if File.file?(path)
    end
    # 退回到全局查找
    find_tool('ffplay')
  end

  # ---------------------------------------------------------------------------
  # 子进程执行工具
  # ---------------------------------------------------------------------------
  # run：同步执行命令并返回 [退出码, stdout, stderr]
  #   为什么要用“线程读管道”：ffmpeg 的 stderr 很长，若先 waitpid 再读，管道写满会让
  #   子进程永久阻塞（经典死锁）。所以必须先并发读干净再等退出。
  def self.run(args, timeout = 30.0)
    # 两根管道：标准输出与标准错误
    out_r, out_w = IO.pipe
    # 同上
    err_r, err_w = IO.pipe
    # ！关键：Windows 上管道默认是“文本模式”，会把 \r\n 折成 \n，
    #   而 ffmpeg 输出的是 rawvideo 原始像素，被改写就会丢字节（实测少 3 字节）。
    #   所以四个端都必须显式切到二进制模式。
    out_r.binmode
    # 写端同理
    out_w.binmode
    # 错误流也一并设成二进制，避免日志里出现折叠
    err_r.binmode
    # 同上
    err_w.binmode
    # 子进程 pid（spawn 失败时为 nil）
    pid = nil
    begin
      # 启动子进程：stdin 接空设备，stdout/stderr 接管道
      pid = Process.spawn(*args, in: File::NULL, out: out_w, err: err_w)
    ensure
      # 父进程必须关掉写端，否则读端永远等不到 EOF
      out_w.close unless out_w.closed?
      # 同上
      err_w.close unless err_w.closed?
    end
    # 输出缓冲（二进制，避免 Windows 默认 GBK 编码把 UTF-8 日志弄坏）
    out_buf = String.new(encoding: Encoding::BINARY)
    # 同上
    err_buf = String.new(encoding: Encoding::BINARY)
    # 读线程 1：把 stdout 读空
    t_out = Thread.new { out_buf << out_r.read.to_s }
    # 读线程 2：把 stderr 读空
    t_err = Thread.new { err_buf << err_r.read.to_s }
    # 看门狗线程：超时后强杀子进程，防止界面被卡死
    watchdog = Thread.new do
      # 等够超时时间
      sleep timeout
      # 强杀（进程已退出时 kill 会抛 Errno::ESRCH，直接吞掉）
      begin
        Process.kill('KILL', pid)
      rescue StandardError
        nil
      end
    end
    # 阻塞等到子进程结束
    _, status = Process.waitpid2(pid)
    # 正常结束后取消看门狗
    watchdog.kill
    # 等两个读线程收尾（EOF 之后会立刻返回）
    t_out.join
    # 同上
    t_err.join
    # 退出码：被信号杀掉时 exitstatus 为 nil，统一用 -1 表示异常
    [status.exitstatus || -1, out_buf, err_buf]
  ensure
    # 保证管道句柄不泄漏（Windows 上句柄泄漏会导致文件删不掉）
    out_r.close unless out_r.nil? || out_r.closed?
    # 同上
    err_r.close unless err_r.nil? || err_r.closed?
  end

  # ---------------------------------------------------------------------------
  # 媒体探测
  # ---------------------------------------------------------------------------
  # MediaInfo：与原版/ Python 版一致的字段集合
  MediaInfo = Struct.new(:width, :height, :duration, :has_audio, :error)

  # parse_ffmpeg_info：没有 ffprobe 时的兜底——从 `ffmpeg -i` 的文本里扒信息
  def self.parse_ffmpeg_info(text)
    # 新建结果对象（duration=0 表示未知）
    info = MediaInfo.new(0, 0, 0.0, false, '')
    # 匹配 Duration: 00:01:23.45
    if (m = text.match(/Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)/))
      # 时、分、秒换算成秒（部分 ffmpeg 用逗号做小数点，统一替换成点）
      info.duration = m[1].to_i * 3600 + m[2].to_i * 60 + m[3].tr(',', '.').to_f
    end
    # 是否已找到第一条视频流
    video_found = false
    # 逐行扫描
    text.each_line do |line|
      # 去掉首尾空白，便于关键字判断
      line = line.strip
      # 出现 Audio: 说明有音轨
      info.has_audio = true if line.include?('Audio:')
      # 只认第一条 Video 流，并且跳过封面图（attached pic）
      next if video_found || !line.include?('Video:') || line.include?('attached pic')
      # 标记已找到视频流
      video_found = true
      # 匹配 1920x1080 这种分辨率
      if (sm = line.match(/(\d{2,5})x(\d{2,5})(?=[\s,\[\(]|$)/))
        # 宽
        info.width = sm[1].to_i
        # 高
        info.height = sm[2].to_i
      end
    end
    # 旋转 90/270 度时要交换宽高，否则字符画比例会错
    if (rot = text.match(/rotation\s+of\s+(-?\d+)/))
      # 归一化到 0..359
      deg = rot[1].to_i % 360
      # 竖屏视频的两种情况
      if deg == 90 || deg == 270
        # 交换宽高
        info.width, info.height = info.height, info.width
      end
    end
    # 没找到视频流或尺寸非法：给出明确的错误说明
    info.error = '文件中没有可用的视频流' if !video_found || info.width <= 0 || info.height <= 0
    # 返回结果
    info
  end

  # probe_media：读取媒体信息，优先 ffprobe（JSON 稳定），失败再走 ffmpeg 文本兜底
  def self.probe_media(path, timeout = 30.0)
    # 输入文件必须存在，否则直接返回错误对象（界面要显示原因）
    return MediaInfo.new(0, 0, 0.0, false, "文件不存在：#{path}") unless File.file?(path)
    # 找工具
    ffmpeg = find_ffmpeg
    # 找 ffprobe（与 ffmpeg 同目录优先）
    ffprobe = find_ffprobe(ffmpeg)
    # 有 ffprobe 就走精确路径
    if !ffprobe.empty?
      # -show_entries 只取需要的字段，输出体积小、解析快
      code, out, = run([ffprobe, '-v', 'error', '-show_entries',
                        'stream=codec_type,width,height,duration:stream_tags=rotate:' \
                          'stream_side_data=rotation:format=duration',
                        '-of', 'json', path], timeout)
      # 成功且有输出才解析
      if code.zero? && !out.empty?
        begin
          # JSON 解析（异常时落到下面的 ffmpeg 兜底）
          data = JSON.parse(out.force_encoding(Encoding::UTF_8))
          # 结果对象
          info = MediaInfo.new(0, 0, 0.0, false, '')
          # format.duration 通常最准，优先使用
          info.duration = (data.dig('format', 'duration') || 0).to_f
          # 旋转角度
          rotation = 0
          # 是否已取到第一条视频流
          found = false
          # 遍历所有流
          (data['streams'] || []).each do |st|
            # 流的类型
            type = st['codec_type']
            # 音频：只要有一条就标记
            if type == 'audio'
              # 标记有音轨
              info.has_audio = true
            elsif type == 'video' && !found
              # 只取第一条视频流（后面的可能是封面图）
              found = true
              # 宽
              info.width = st['width'].to_i
              # 高
              info.height = st['height'].to_i
              # format 里没有时长时用流的时长
              info.duration = st['duration'].to_f if info.duration <= 0 && st['duration']
              # 老式 rotate tag
              rotation = st['tags']['rotate'].to_f.to_i if st['tags'] && st['tags']['rotate']
              # 新式 side_data 里的 rotation
              (st['side_data_list'] || []).each do |sd|
                # 取整后覆盖（side_data 更权威）
                rotation = sd['rotation'].to_f.round if sd.key?('rotation')
              end
            end
          end
          # 竖屏视频交换宽高
          info.width, info.height = info.height, info.width if [90, 270].include?(rotation % 360)
          # 尺寸正常就直接返回
          return info if found && info.width.positive?
          # 没有视频流：明确报错
          info.error = '文件中没有可用的视频流'
          # 返回带错误的结果
          return info
        rescue JSON::ParserError, TypeError
          # JSON 结构异常：继续往下走 ffmpeg 兜底
        end
      end
    end
    # ffmpeg -i 兜底：只读输入时退出码非 0 是正常现象，能否解析出信息才是判据
    if !ffmpeg.empty?
      # 注意 -v info：太低级别会把流信息也吞掉
      _, out, err = run([ffmpeg] + BASE_FLAGS + ['-v', 'info', '-i', path], timeout)
      # 合并两个流后解析
      info = parse_ffmpeg_info((err + out).force_encoding(Encoding::UTF_8).scrub(''))
      # 拿到尺寸就算成功
      return info if info.width.positive?
      # 仍失败：给一个兜底错误说明
      info.error = '无法解析视频信息' if info.error.to_s.empty?
      # 返回失败结果
      return info
    end
    # 连 ffmpeg 都没有
    MediaInfo.new(0, 0, 0.0, false, '未找到可用的 ffmpeg / ffprobe')
  end

  # probe_encoder：用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）
  #   为什么必须实测：显卡驱动/硬件不匹配时编码器虽然出现在列表里，初始化仍会失败，
  #   原版就是靠这一步才敢自动回退 CPU。
  def self.probe_encoder(ffmpeg, encoder, width, height)
    # 生成 1 帧纯黑测试源，编码到 null（不落盘），退出码 0 说明可用
    code, = run([ffmpeg] + BASE_FLAGS + [
      '-v', 'error', '-f', 'lavfi', '-i',
      "color=c=black:s=#{[width, 2].max}x#{[height, 2].max}:r=1:d=0.1",
      '-frames:v', '1', '-c:v', encoder, '-pix_fmt', 'yuv420p',
      '-f', 'null', '-'
    ], 15.0)
    # 退出码 0 才算可用
    code.zero?
  end

  # encoder_candidates：按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表
  def self.encoder_candidates(pref, hevc)
    # HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀
    prefix = hevc ? 'hevc_' : 'h264_'
    # CPU 兜底编码器
    cpu = hevc ? 'libx265' : 'libx264'
    # 归一化用户选择（大小写、空值都容错）
    pref = pref.to_s.strip.downcase
    # 用户选 cpu 时直接用 CPU 编码
    pref = 'cpu' if pref.empty?
    # 候选列表
    list = []
    # auto 或明确的显卡偏好才尝试硬件编码
    if pref != 'cpu'
      # auto 时三种硬件编码器都试
      list << "#{prefix}nvenc" if ['auto', 'nvenc'].include?(pref)
      # Intel QuickSync
      list << "#{prefix}qsv" if ['auto', 'qsv'].include?(pref)
      # AMD AMF
      list << "#{prefix}amf" if ['auto', 'amf'].include?(pref)
    end
    # 最后一定是 CPU 编码器（保证总能出片）
    list << cpu
    # 去重但保持顺序
    list.uniq { |v| v }
  end

  # quality_args：把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）
  def self.quality_args(encoder, quality)
    # 夹到 0..2，防止界面传来越界值
    q = [[quality.to_i, 0].max, 2].min
    # CPU 编码器用恒定质量 CRF
    if encoder.start_with?('libx')
      # H.265 同画质下 CRF 要比 H.264 高 2~5，这里分别取三档
      crf = (encoder == 'libx265' ? [20, 26, 30] : [18, 23, 28])[q]
      # medium 预设：编码速度与压缩率的平衡点
      return ['-preset', 'medium', '-crf', crf.to_s]
    end
    # 显卡编码器统一用码率，兼容性最好（不同厂商对 CRF 支持不一致）
    ['-b:v', ['10M', '6M', '3M'][q]]
  end

  # ExportError：导出失败（含长视频截断校验失败）
  class ExportError < StandardError
  end

  # Cancelled：用户主动取消导出
  class Cancelled < StandardError
  end

  # ExportConfig：导出参数，字段与原版 AsciiExportConfig 一一对应
  ExportConfig = Struct.new(
    :input_path, # 输入视频
    :output_path, # 期望的输出路径（已存在时会自动加 _1）
    :columns, # 列数
    :fps, # 帧率
    :encoder_preference, # auto / cpu / nvenc / qsv / amf
    :hevc, # true=H.265
    :quality, # 0 高 / 1 中 / 2 低
    :fill_background, # 是否填充背景色
    :matroska, # true=MKV，false=MP4
    :include_audio, # 是否保留原声
    keyword_init: true
  )

  # unique_path：目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复同名覆盖问题）
  def self.unique_path(path)
    # 不存在就直接用
    return path unless File.exist?(path)
    # 拆分主名与扩展名
    base = path.sub(/\.[^.\/\\]*\z/, '')
    # 扩展名（可能为空）
    ext = path[base.length..] || ''
    # 从 1 开始试到 9999
    (1..9999).each do |i|
      # 候选文件名
      cand = "#{base}_#{i}#{ext}"
      # 找到第一个不存在的就返回
      return cand unless File.exist?(cand)
    end
    # 极端情况用时间戳兜底
    "#{base}_#{Time.now.to_i}#{ext}"
  end

  # kill_proc：安全终止子进程（先 TERM，等 1 秒，再 KILL），任何异常都吞掉
  def self.kill_proc(pid)
    # 没有 pid 直接返回
    return if pid.nil?
    # 先礼后兵
    begin
      # 发送终止信号
      Process.kill('TERM', pid)
    rescue StandardError
      # 进程已退出或不存在
      nil
    end
    # 最多等 1 秒让它自己收尾
    deadline = Time.now + 1.0
    # 轮询等待
    while Time.now < deadline
      # 已退出就返回
      return if reap(pid)
      # 短暂让出 CPU，避免忙等
      sleep 0.02
    end
    # 还不退就强杀
    begin
      # KILL 在 Windows 上等价于 TerminateProcess，不会给收尾机会
      Process.kill('KILL', pid)
    rescue StandardError
      # 已经退出
      nil
    end
    # 回收僵尸
    reap(pid)
  end

  # reap：非阻塞回收子进程，已退出返回 true
  def self.reap(pid)
    # WNOHANG：有子进程退出返回 [pid, status]，否则 nil
    Process.waitpid(pid, Process::WNOHANG) ? true : false
  rescue Errno::ECHILD
    # 已经被回收过（例如 waitpid2 走过），视为已退出
    true
  end

  # tail：读取日志末尾一段，作为错误详情展示
  def self.tail(path, limit = 400)
    # 日志文件不存在就别报错
    return '无详细信息' unless File.file?(path)
    # 二进制读入（ffmpeg 日志可能是乱码字节）
    data = File.binread(path)
    # 取最后 limit 字节，转成可显示文本
    text = data[-limit..].to_s.force_encoding(Encoding::UTF_8).scrub('').strip
    # 空内容统一成提示语
    text.empty? ? '无详细信息' : text
  rescue SystemCallError
    # 读取失败也不影响主流程
    '无详细信息'
  end

  # cleanup：删除临时文件/日志，任何异常都吞掉（清理失败不该掩盖真正的错误）
  def self.cleanup(*paths)
    # 逐个尝试删除
    paths.each do |path|
      # 空路径跳过
      next if path.to_s.empty?
      # 存在才删
      begin
        # File.delete 在文件被占用时会抛异常，这里吞掉
        File.delete(path) if File.exist?(path)
      rescue SystemCallError
        # 删不掉就留着，不影响导出结果
        nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 导出字符视频（本项目的核心，长视频修复全在这里）
  # ---------------------------------------------------------------------------
  # export_video(cfg, progress, cancel) → [使用的编码器, 帧数]
  #   progress：Proc(frames, expected, message)，用于界面/命令行显示进度
  #   cancel：Proc() → true 表示用户点了取消
  #   ！失败抛 ExportError，取消抛 Cancelled，成功才返回编码器与帧数。
  # 核心修复（对照原版）：
  #   1) 音频加 -af apad 再 -shortest：用“视频长度”收尾，不再被较短音频截断；
  #   2) 逐帧计数，结束时帧数不足期望的 98% 判为“导出中断”，绝不报完成；
  #   3) 先写同目录临时文件，成功后原子改名；目标同名自动加序号，不覆盖旧文件；
  #   4) 完成后再次探测产物时长，容差 1.5%，防止封装层异常导致文件残缺。
  def self.export_video(cfg, progress, cancel)
    # 输入必须存在
    raise ExportError, "输入视频不存在：#{cfg.input_path}" unless File.file?(cfg.input_path.to_s)
    # 输出路径不能为空
    raise ExportError, '输出文件路径为空' if cfg.output_path.to_s.strip.empty?
    # 输出不能是输入本身（否则会把源文件写坏）
    if File.expand_path(cfg.input_path).downcase == File.expand_path(cfg.output_path).downcase
      raise ExportError, '输出文件不能与原视频相同'
    end
    # 找 ffmpeg
    ffmpeg = find_ffmpeg
    # 没有 ffmpeg 直接失败
    raise ExportError, '未找到 ffmpeg，无法导出视频' if ffmpeg.empty?
    # 读取源视频信息
    info = probe_media(cfg.input_path)
    # 尺寸非法说明文件不是视频
    raise ExportError, "无法读取视频信息：#{info.error}" if info.width <= 0 || info.height <= 0
    # 列数夹到合法区间
    columns = XuAscii.clamp_columns(cfg.columns)
    # 行数按源视频比例换算
    rows = XuAscii.row_count(info.width, info.height, columns)
    # 输出宽 = 列数 × 4
    width = columns * XuAscii::CELL_W
    # 输出高 = 行数 × 8
    height = rows * XuAscii::CELL_H
    # 帧率至少 1
    fps = [cfg.fps.to_i, 1].max
    # 期望帧数 = 时长 × 帧率（时长未知时为 0，后面跳过比例校验）
    expected = info.duration.positive? ? (info.duration * fps).round : 0
    # 每帧原始字节数（解码器输出的网格）
    frame_bytes = columns * rows * 3
    # 只有源视频真的有音轨、且用户勾选保留时才带音频
    with_audio = cfg.include_audio ? info.has_audio : false
    # 封装格式
    ext = cfg.matroska ? 'mkv' : 'mp4'
    # 输出绝对路径
    out_abs = File.expand_path(cfg.output_path)
    # 输出目录
    out_dir = File.dirname(out_abs)
    # 目录必须存在
    raise ExportError, "输出目录不存在：#{out_dir}" unless Dir.exist?(out_dir)
    # 临时文件与目标同目录：保证最后的改名是同一磁盘上的原子操作
    temp_path = File.join(out_dir,
                          ".#{File.basename(out_abs, '.*')}-ascii-#{SecureRandom.hex(4)}.#{ext}")
    # 解码器日志（放在临时目录，出错时能看原因，不污染用户目录）
    dec_log = File.join(Dir.tmpdir, "xu-decode-#{SecureRandom.hex(4)}.log")
    # 编码器日志
    enc_log = File.join(Dir.tmpdir, "xu-encode-#{SecureRandom.hex(4)}.log")

    # 解码参数：把输入按 fps 缩放到“列×行”的网格，输出原始 RGB 字节流
    decoder_args = [ffmpeg] + BASE_FLAGS + [
      '-v', 'error', '-i', File.expand_path(cfg.input_path),
      '-map', '0:v:0', '-an',
      '-vf', "scale=#{columns}:#{rows}:flags=lanczos,fps=#{fps}",
      '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'
    ]
    # 编码参数：从 stdin 读原始帧（尺寸正好等于输出画面尺寸）
    encoder_args = [ffmpeg, '-hide_banner', '-v', 'error', '-y',
                    '-f', 'rawvideo', '-pix_fmt', 'rgb24',
                    '-s', "#{width}x#{height}", '-r', fps.to_s, '-i', 'pipe:0']
    # 有音频时把原视频作为第二输入
    if with_audio
      # apad 会把音频补成无限长，-shortest 在“视频输入结束”时收尾
      #   这两者配合才不会让较短的音轨把视频截断（原版 bug 的根因）
      encoder_args += ['-i', File.expand_path(cfg.input_path),
                       '-map', '0:v:0', '-map', '1:a:0?',
                       '-c:a', 'aac', '-b:a', '192k', '-af', 'apad', '-shortest']
    else
      # 没有音频时只映射视频流，避免把封面图之类当成输入
      encoder_args += ['-map', '0:v:0']
    end
    # 编码器与质量参数（先占位，候选循环里替换成真实编码器）
    encoder_args += ['-c:v', '__ENCODER__']
    # 占位参数长度：后面按位置替换成真正的质量参数
    quality_slot = encoder_args.length
    # 先塞 4 个占位，保证后续替换不改变参数个数
    encoder_args += ['-preset', 'medium', '-crf', '23']
    # 统一像素格式，兼容性最好
    encoder_args += ['-pix_fmt', 'yuv420p']
    # HEVC + MP4 时加 hvc1 标签，QuickTime/Safari 更兼容
    encoder_args += ['-tag:v', 'hvc1'] if cfg.hevc && !cfg.matroska
    # MP4 走 faststart，把索引放到文件头，网页播放更友好
    encoder_args += ['-movflags', '+faststart'] unless cfg.matroska
    # 封装格式与输出路径（临时文件）
    encoder_args += ['-f', cfg.matroska ? 'matroska' : 'mp4', temp_path]

    # 记录每个编码器的失败原因，最后一起报给用户
    failures = []
    # 按候选顺序逐个尝试
    encoder_candidates(cfg.encoder_preference, cfg.hevc).each do |encoder|
      # 每次尝试前都检查取消
      raise Cancelled if cancel.call
      # 先告诉用户正在检测哪个编码器（GPU 失败会自动回退）
      progress.call(0, [expected, 1].max, "正在检测编码器 #{encoder}（GPU 失败自动回退 CPU）")
      # 实测不可用就跳到下一个候选
      unless probe_encoder(ffmpeg, encoder, width, height)
        # 记录失败原因
        failures << "#{encoder} 不可用"
        # 下一个候选
        next
      end
      # 组装本次真正使用的参数（替换编码器名与质量参数）
      args = encoder_args.dup
      # 找到编码器占位符的位置
      idx = args.index('__ENCODER__')
      # 换成真实编码器
      args[idx] = encoder
      # 质量参数按编码器类型重建（CPU 用 CRF，显卡用码率）
      args[quality_slot, 4] = quality_args(encoder, cfg.quality)
      # 两个子进程 pid
      dec_pid = nil
      # 同上
      enc_pid = nil
      # 管道句柄（异常清理时要用）
      dec_out_r = nil
      # 同上
      enc_in_w = nil
      begin
        # 告诉用户开始导出
        progress.call(0, [expected, 1].max, "使用 #{encoder} 导出")
        # 两根管道：解码器 stdout → 本程序；本程序 → 编码器 stdin
        dec_out_r, dec_out_w = IO.pipe
        # 同上
        enc_in_r, enc_in_w = IO.pipe
        # 二进制模式必须在这里设：Windows 文本模式会把 \r\n 折叠成 \n，像素数据会被破坏
        dec_out_r.binmode
        # 写端同样要二进制
        dec_out_w.binmode
        # 编码器输入读端
        enc_in_r.binmode
        # 编码器输入写端
        enc_in_w.binmode
        # 启动解码器：stderr 直接写日志文件（长视频日志很长，接管道会塞满卡死）
        dec_pid = Process.spawn(*decoder_args, in: File::NULL, out: dec_out_w, err: dec_log)
        # 父进程立刻关掉解码器的写端，这样 read 才能读到 EOF
        dec_out_w.close
        # 启动编码器：从管道读原始帧，stdout 丢弃，stderr 写日志
        enc_pid = Process.spawn(*args, in: enc_in_r, out: File::NULL, err: enc_log)
        # 父进程关掉编码器的读端
        enc_in_r.close
        # 已写帧数（Ruby 的 Integer 是任意精度，天然满足 64 位要求）
        frames = 0
        # 上次上报进度的时间，用于节流（每 0.4 秒最多发一次）
        last_report = 0.0
        # 逐帧循环：read(n) 会阻塞到读满 n 字节或 EOF，正好是一帧
        loop do
          # 用户取消
          raise Cancelled if cancel.call
          # 读一帧原始网格
          chunk = dec_out_r.read(frame_bytes)
          # 不足一帧说明解码结束（或文件坏了，下面按帧数校验兜底）
          break if chunk.nil? || chunk.bytesize < frame_bytes
          # 编码器提前退出：立刻失败，不再往死管道里写
          if reap(enc_pid)
            # 清掉 pid，避免 finally 重复回收
            enc_pid = nil
            # 抛出带日志的错误
            raise ExportError, "编码器提前退出：#{tail(enc_log)}"
          end
          # 渲染这一帧（与预览完全相同的算法，保证画面一致）
          art = XuAscii.render_grid(chunk, columns, rows, cfg.fill_background)
          # 写进编码器；写操作会阻塞形成背压，编码器慢就自然降速
          begin
            # 写入整帧
            enc_in_w.write(art)
          rescue Errno::EPIPE, IOError
            # 管道断了＝编码器已死，带上日志报错
            raise ExportError, "写入编码器失败：#{tail(enc_log)}"
          end
          # 帧计数 +1
          frames += 1
          # 当前时间
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          # 节流上报（避免界面/终端被刷屏）
          if now - last_report > 0.4
            # 记下时间
            last_report = now
            # 上报“已写帧数/期望帧数”
            progress.call(frames, [expected, frames].max,
                          "正在渲染第 #{frames} / #{expected.positive? ? expected : '?'} 帧")
          end
        end
        # 关掉读端，让解码器彻底结束
        dec_out_r.close
        # 等解码器退出并取退出码
        dec_status = Process.waitpid2(dec_pid)[1]
        # 回收过就不再重复回收
        dec_pid = nil
        # 1) 解码器必须正常退出（异常退出往往意味着输入损坏/磁盘读失败）
        unless dec_status.exitstatus == 0
          raise ExportError, "视频解码失败（退出码 #{dec_status.exitstatus.inspect}）：#{tail(dec_log)}"
        end
        # 2) 帧数校验：长视频截断的核心防线
        if expected.positive? && frames < expected * 0.98
          raise ExportError,
                "导出中断：只得到 #{frames} 帧，期望约 #{expected} 帧（视频未导出完整）"
        end
        # 一帧都没出来肯定是失败
        raise ExportError, '解码器没有输出任何视频帧' if frames <= 0
        # 3) 关闭编码器 stdin，让它冲洗收尾（这一步不能省，否则最后几帧会丢）
        begin
          # 关闭写端
          enc_in_w.close
        rescue IOError
          # 已经关了
          nil
        end
        # 等编码器退出
        enc_status = Process.waitpid2(enc_pid)[1]
        # 已回收
        enc_pid = nil
        # 编码器也必须正常退出
        unless enc_status.exitstatus == 0
          raise ExportError, "视频编码失败（退出码 #{enc_status.exitstatus.inspect}）：#{tail(enc_log)}"
        end
        # 产物必须存在且不是空壳（小于 1KB 基本是失败的文件头）
        if !File.file?(temp_path) || File.size(temp_path) < 1024
          raise ExportError, '编码器没有生成有效的输出文件'
        end
        # 4) 二次探测时长：与“写入帧数/帧率”比对，容差 1.5% + 0.5 秒
        produced = probe_media(temp_path)
        # 应该是多长
        want = frames.to_f / fps
        # 差异过大说明封装层出问题（例如被判为截断）
        if produced.duration.positive? && (produced.duration - want).abs > [0.5, want * 0.015].max
          raise ExportError,
                format('导出结果时长异常：%.2fs，应为 %.2fs', produced.duration, want)
        end
        # 5) 原子改名：目标同名自动加序号，绝不覆盖旧文件
        target = unique_path(out_abs)
        # 同一目录内的改名是原子的，不会留下“半成品”文件名
        File.rename(temp_path, target)
        # 告诉界面最终文件名（同名时会和用户填的不一样，必须提示）
        progress.call(frames, frames, "导出完成，共 #{frames} 帧 → #{File.basename(target)}")
        # 返回实际编码器与帧数
        return [encoder, frames]
      rescue Cancelled
        # 取消：杀掉两个子进程、删临时文件、继续向上抛
        kill_proc(dec_pid)
        # 同上
        kill_proc(enc_pid)
        # 清理临时文件与日志
        cleanup(temp_path, dec_log, enc_log)
        # 关掉管道
        safe_close(dec_out_r, enc_in_w)
        # 上抛给调用方
        raise
      rescue ExportError => e
        # 失败：同样先清理，再决定是否换编码器重试
        kill_proc(dec_pid)
        # 同上
        kill_proc(enc_pid)
        # 记录失败原因
        failures << "#{encoder} 失败：#{e.message}"
        # 明确是“截断/不完整”时不再尝试其它编码器，直接把真实原因抛给用户
        hard = e.message.include?('导出中断') || e.message.include?('时长异常')
        # 关掉管道并清理
        safe_close(dec_out_r, enc_in_w)
        # 残缺文件必须删掉，绝不能留在磁盘上冒充成品
        cleanup(temp_path, dec_log, enc_log)
        # 硬错误直接上抛
        raise if hard
      ensure
        # 无论成功失败，都保证子进程被回收、管道被关闭
        kill_proc(dec_pid)
        # 同上
        kill_proc(enc_pid)
        # 关掉可能还开着的管道
        safe_close(dec_out_r, enc_in_w)
      end
    end
    # 所有候选都失败
    cleanup(temp_path, dec_log, enc_log)
    # 汇总每个编码器的失败原因
    raise ExportError, "所有编码器均失败：\n#{failures.join("\n")}"
  end

  # safe_close：关掉管道句柄，忽略重复关闭
  def self.safe_close(*ios)
    # 逐个处理
    ios.each do |io|
      # nil / 已关闭的都跳过
      next if io.nil? || io.closed?
      # 关闭
      begin
        # 关闭句柄
        io.close
      rescue IOError, SystemCallError
        # 已经关了或句柄失效
        nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 图片 / 单帧解码：统一交给 ffmpeg，避免依赖任何 Ruby 图像库
  # ---------------------------------------------------------------------------
  # decode_image_grid：把任意格式图片（bmp/png/jpg/gif/webp…）解码成 cols×rows 的 RGB 网格
  #   返回二进制字符串（cols*rows*3 字节）；失败返回 nil，由调用方提示“无法读取图片”
  def self.decode_image_grid(path, cols, rows, flags = 'bilinear')
    # 文件必须存在
    return nil unless File.file?(path)
    # 找 ffmpeg
    ffmpeg = find_ffmpeg
    # 没有 ffmpeg 就失败
    return nil if ffmpeg.empty?
    # 用 ffmpeg 一次完成“解码 + 缩放”，输出原始 RGB 到管道
    code, out, = run([ffmpeg] + BASE_FLAGS + [
      '-v', 'error', '-i', path,
      '-vf', "scale=#{cols}:#{rows}:flags=#{flags}",
      '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'
    ], 60.0)
    # 字节数必须正好是网格大小，否则说明解码失败或图片有问题
    return nil unless code.zero? && out.bytesize >= cols * rows * 3
    # 只取第一帧的字节（有些图片会多输出）
    out.byteslice(0, cols * rows * 3)
  end

  # decode_video_frame_grid：取视频第一帧，用于“打开视频后立刻显示一帧静态画面”
  def self.decode_video_frame_grid(path, cols, rows, flags = 'bilinear')
    # 同样交给 ffmpeg：抽 1 帧并缩放到网格尺寸
    return nil unless File.file?(path)
    # 找 ffmpeg
    ffmpeg = find_ffmpeg
    # 没有就失败
    return nil if ffmpeg.empty?
    # -frames:v 1 只输出第一帧
    code, out, = run([ffmpeg] + BASE_FLAGS + [
      '-v', 'error', '-i', path,
      '-vf', "scale=#{cols}:#{rows}:flags=#{flags}",
      '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'
    ], 60.0)
    # 校验长度
    return nil unless code.zero? && out.bytesize >= cols * rows * 3
    # 取第一帧
    out.byteslice(0, cols * rows * 3)
  end

  # ---------------------------------------------------------------------------
  # 实时播放引擎：ffmpeg 解码视频帧 + ffplay 播放原声
  # ---------------------------------------------------------------------------
  # 为什么不用 GUI 自带的播放器：Tk 根本没有媒体组件；统一走 ffmpeg 才能保证
  # 与导出完全一致的取帧方式，也天然复用了随包分发的二进制。
  class PlaybackEngine
    # 当前视频路径（空串表示没打开）
    attr_reader :path
    # 媒体信息
    attr_reader :info
    # 是否正在播放
    attr_reader :playing
    # 列数（改动后需要重新 start 才生效）
    attr_accessor :columns
    # 帧率
    attr_accessor :fps
    # 音量（0~100，ffplay 命令行音量无法热改，下次 start 生效）
    attr_accessor :volume

    # initialize：建立空状态；真正的打开由 open 完成
    def initialize
      # 视频路径
      @path = ''
      # 列数默认 300（与原版一致）
      @columns = 300
      # 帧率默认 24
      @fps = 24
      # 音量默认 50
      @volume = 50
      # 媒体信息（空对象）
      @info = XuFfmpeg::MediaInfo.new(0, 0, 0.0, false, '')
      # 保护 @latest/@seq 的互斥锁（读线程写、界面线程读）
      @mutex = Mutex.new
      # 最新一帧的网格数据（未渲染）
      @latest = nil
      # 帧序号：界面发现序号没变就不用重画
      @seq = 0
      # 已解码帧数（用于换算播放位置）
      @frames = 0
      # 起始偏移秒数（暂停续播用）
      @start_offset = 0.0
      # 停止标志
      @stop_flag = false
      # 解码子进程 pid
      @decoder_pid = nil
      # 音频子进程 pid
      @audio_pid = nil
      # 读帧线程
      @thread = nil
      # 解码管道读端
      @pipe = nil
    end

    # rows：按当前列数与源分辨率算字符行数
    def rows
      # 复用引擎的几何换算，保证画面比例不变
      XuAscii.row_count(@info.width, @info.height, @columns)
    end

    # open：打开视频并读取信息（不自动播放）
    def open(path, columns, fps, volume)
      # 先关掉上一个
      close
      # 记住路径
      @path = path
      # 列数夹到合法区间
      @columns = XuAscii.clamp_columns(columns)
      # 帧率 1~60
      @fps = [[fps.to_i, 1].max, 60].min
      # 音量 0~100
      @volume = [[volume.to_i, 0].max, 100].min
      # 探测媒体信息
      @info = XuFfmpeg.probe_media(path)
      # 返回给界面显示
      @info
    end

    # start：从 offset 秒开始播放（暂停后恢复也走这里）
    def start(offset = 0.0)
      # 没打开或者信息非法就不能播
      return false if @path.empty? || @info.width <= 0
      # 先停掉正在播放的
      stop
      # 清空上一轮残留帧
      @mutex.synchronize do
        # 丢掉旧帧
        @latest = nil
        # 序号归零
        @seq = 0
      end
      # 帧计数归零
      @frames = 0
      # 记录起始位置
      @start_offset = [offset.to_f, 0.0].max
      # 清除停止标志
      @stop_flag = false
      # 找 ffmpeg
      ffmpeg = XuFfmpeg.find_ffmpeg
      # 没有 ffmpeg 就播不了
      return false if ffmpeg.empty?
      # 当前行数
      rws = rows
      # 行数非法直接失败
      return false if rws <= 0
      # 解码参数：-ss 放在 -i 前是快速定位（关键帧级，对“暂停续播”足够精确）
      args = [ffmpeg] + XuFfmpeg::BASE_FLAGS + [
        '-v', 'error',
        '-ss', format('%.3f', @start_offset),
        '-re', # 按原始速度读，避免瞬间把整段视频读完
        '-i', @path,
        '-map', '0:v:0', '-an',
        '-vf', "scale=#{@columns}:#{rws}:flags=bilinear,fps=#{@fps}",
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'
      ]
      # 建管道并启动解码器（stderr 丢弃，播放时不需要日志）
      @pipe, writer = IO.pipe
      # 二进制模式：Windows 文本模式会把像素里的 \r\n 折叠，画面会错位
      @pipe.binmode
      # 写端同样要二进制
      writer.binmode
      # 启动 ffmpeg：只把视频帧写进管道
      @decoder_pid = Process.spawn(*args, in: File::NULL, out: writer, err: File::NULL)
      # 关掉父进程的写端
      writer.close
      # 有音轨就同时放原声（ffplay 只出声，不显示画面）
      if @info.has_audio
        # 找 ffplay
        ffplay = XuFfmpeg.find_ffplay(ffmpeg)
        # 找到才放
        unless ffplay.empty?
          # ffplay 参数：-nodisp 不出画面、-autoexit 播完退出、-ss 与画面同步起点
          @audio_pid = Process.spawn(ffplay, '-nodisp', '-autoexit', '-loglevel', 'error',
                                     '-ss', format('%.3f', @start_offset),
                                     '-volume', @volume.to_s, @path,
                                     in: File::NULL, out: File::NULL, err: File::NULL)
        end
      end
      # 后台线程持续读帧；界面线程只取“最新一帧”，渲染跟不上时自动丢帧
      @thread = Thread.new { reader_loop(rws, @columns * rws * 3) }
      # 标记正在播放
      @playing = true
      # 启动成功
      true
    end

    # reader_loop：读帧线程主体——把管道里的原始 RGB 读成字符串，只保留最新一帧
    def reader_loop(rws, frame_bytes)
      # 记下本次的管道（stop 时会被关闭，read 会立刻返回 nil）
      pipe = @pipe
      # 没有管道就没得读
      return if pipe.nil?
      # 循环读帧
      until @stop_flag
        # 阻塞读满一帧（Ruby 阻塞在 C 层时会释放 GVL，界面不会被卡住）
        buf = pipe.read(frame_bytes)
        # 读到 EOF 或不足一帧就结束
        break if buf.nil? || buf.bytesize < frame_bytes
        # 存最新帧
        @mutex.synchronize do
          # 覆盖上一帧（不缓存历史，长视频不涨内存）
          @latest = buf
          # 序号 +1，界面据此判断要不要重画
          @seq += 1
          # 已解码帧数 +1
          @frames += 1
        end
      end
    rescue IOError, SystemCallError
      # 管道被 stop 关掉时会抛 IOError，属于正常流程
      nil
    ensure
      # 线程结束时更新播放状态
      @playing = false
    end

    # latest：取最新一帧与序号（返回 [网格字符串, 序号]）
    def latest
      # 加锁保证读到的是完整的一对值
      @mutex.synchronize { [@latest, @seq] }
    end

    # position：当前播放位置（秒），用于暂停后继续
    def position
      # 起始偏移 + 已播帧数/帧率
      @start_offset + @frames.to_f / [@fps, 1].max
    end

    # pause：暂停并返回当前位置
    def pause
      # 先算位置（stop 会清状态）
      pos = position
      # 停掉子进程
      stop
      # 返回位置供 GUI 记下
      pos
    end

    # stop：停止播放并回收所有子进程
    def stop
      # 置停止标志，让读线程尽快退出
      @stop_flag = true
      # 关掉管道读端（read 会立即返回，线程不会卡死）
      XuFfmpeg.safe_close(@pipe)
      # 管道句柄清空
      @pipe = nil
      # 杀解码器
      XuFfmpeg.kill_proc(@decoder_pid)
      # 杀音频进程
      XuFfmpeg.kill_proc(@audio_pid)
      # 清空 pid
      @decoder_pid = nil
      # 同上
      @audio_pid = nil
      # 读线程自己会退出，这里不 join，避免界面卡顿
      @thread = nil
      # 状态复位
      @playing = false
    end

    # close：关闭当前视频（等同 stop + 清空状态）
    def close
      # 先停
      stop
      # 清路径
      @path = ''
      # 清信息
      @info = XuFfmpeg::MediaInfo.new(0, 0, 0.0, false, '')
      # 清残留帧
      @mutex.synchronize do
        # 丢弃
        @latest = nil
        # 序号归零
        @seq = 0
      end
      # 计数归零
      @frames = 0
      # 偏移归零
      @start_offset = 0.0
    end
  end
end
