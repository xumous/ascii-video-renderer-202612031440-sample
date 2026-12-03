# -*- coding: utf-8 -*-
# 徐某 ASCII 字符画渲染引擎（Ruby 版）—— 全项目唯一的“像素级”算法实现，作者：徐某
#
# 为什么要单独一个文件：
#   图形界面预览、命令行 --render、视频导出这三条路径必须共用同一份算法，
#   否则“预览看到的”和“导出的成品”会出现细微差异，用户会认为程序有 bug。
#
# 与 Python 版（numpy 向量化）的差异：
#   Ruby 没有向量化数组运算，所以这里把算法改成“以字符格为单位”的标量循环，
#   并用三张预计算表把每个格子的开销压到最低（这是本文件性能的关键）：
#     1) IR/IG/IB 亮度定点表：把 0.2126R + 0.7152G + 0.0722B 变成两次整数加法；
#     2) LOOKUP 亮度查找表：亮度直接索引到字符序号（图集里已经按墨量排好序）；
#     3) MUL 混合表：把 bg + (fg-bg)*alpha/255 变成“一次数组下标 + 一次加法”。
#   实测 300 列 × 84 行 的一帧约 110 毫秒（纯 Ruby 的合理水平，详见 README 性能一节）。

require 'base64' # 图集数据是 base64 文本，用标准库解码（不引入任何第三方 gem）
require 'zlib' # PNG 编码要用 zlib 压缩（Ruby 自带，无需外部 DLL）

module XuAscii
  # ---------------------------------------------------------------------------
  # 一、与 SPEC 完全一致的固定参数（改这里就等于改全项目的行为，务必谨慎）
  # ---------------------------------------------------------------------------
  CELL_W = 4 # 字符格宽度（像素）：与原版 task6_3 的 Xyx 渲染器一致，不可随意改
  CELL_H = 8 # 字符格高度（像素）：4×8 是字符笔画的最小可读单元
  MIN_COLUMNS = 10 # 列数下限：滑块最小值，太小的列数没有意义（不足显示一个词）
  MAX_COLUMNS = 800 # 列数上限：滑块最大值，再大就超过常见屏幕宽度且渲染太慢
  GLYPH_COUNT = 95 # 可打印 ASCII 字符个数：32(空格) 到 126(~)，共 95 个
  FIRST_CODE = 32 # ASCII 起点码位，字符顺序表里的下标 0 对应空格

  # 版本名与说明：标题栏、状态栏、“关于”对话框、README 都引用这里，改一处全局生效
  VERSION_NAME = 'V6 字符视频·Ruby+Tk 跨平台·视频/TXT导出'
  VERSION_NUMBER = '1.0.0' # 语义化版本号，用于“关于”对话框与命令行自检输出

  # ---------------------------------------------------------------------------
  # 二、程序目录定位
  #   单文件 exe 运行时会先解压到 <exe名>_runtime，目录结构与开发态完全一致，
  #   所以这里只认“相对本文件”的路径：src/xu_ascii.rb 的上一级就是程序根目录。
  # ---------------------------------------------------------------------------
  # app_root：返回程序根目录（含 assets/、ffmpeg/、src/ 的那一层）
  def self.app_root
    # File.expand_path('..', __dir__) 把 src 目录上跳一级，得到程序根目录
    File.expand_path('..', __dir__)
  end

  # atlas_candidates：图集数据可能出现的几个位置，按优先级排列（开发态/打包态都能命中）
  def self.atlas_candidates
    [
      File.join(app_root, 'assets', 'atlas_base64.txt'), # 随包分发的资产目录（首选）
      File.join(app_root, 'shared', 'atlas_base64.txt'), # 偶尔有仓库把 shared 拷进来
      File.expand_path('../../shared/atlas_base64.txt', __dir__) # 开发态：仓库根目录的 shared
    ]
  end

  # load_atlas_blob：读取并解码 3391 字节的图集二进制块；找不到就抛异常（缺资产必须报错）
  def self.load_atlas_blob
    # 逐个候选路径试探，找到第一个存在的文件就返回，避免依赖固定工作目录
    atlas_candidates.each do |path|
      # File.file? 判断是否真的是普通文件（目录同名也不会误判）
      next unless File.file?(path)
      # read 出 base64 文本后 strip 去掉换行/空白，再交给 Base64.strict_decode64 解码
      return Base64.strict_decode64(File.read(path).strip)
    end
    # 全部候选都不存在：抛运行时错误，让上层统一提示“资产缺失”
    raise "找不到图集数据 atlas_base64.txt（应位于 #{File.join(app_root, 'assets')}）"
  end

  # ---------------------------------------------------------------------------
  # 三、图集解码（模块加载时做一次，之后所有帧共用，绝不每帧重复解析）
  #   布局（与 shared/ascii_atlas.json 完全一致）：
  #     前 95×32 字节 = 每个字符 4×8 的 alpha 蒙版
  #     接着 95 字节  = 按墨量升序排序后的字符顺序
  #     最后 256 字节 = 亮度(0..255) → 字符序号 的查找表
  # ---------------------------------------------------------------------------
  ATLAS = load_atlas_blob # 只要这一次 I/O，后面全在内存里算

  # 蒙版起点之后、字符顺序表之前的偏移量（95 个字符 × 32 像素）
  MASK_BYTES = GLYPH_COUNT * CELL_W * CELL_H

  # MASKS[i] = 第 i 个字符的 32 个 alpha 值（0..255 的整数数组，逐行 4 像素）
  #   用 Array#bytes 一次转成整数数组，比每次 getbyte 再转换快得多
  MASKS = Array.new(GLYPH_COUNT) { |i| ATLAS.byteslice(i * (CELL_W * CELL_H), CELL_W * CELL_H).bytes }

  # ORDER[i] = 第 i 个字符的 ASCII 码位（整数）；导出 TXT 时用 ORDER[idx].chr 取字符
  ORDER = ATLAS.byteslice(MASK_BYTES, GLYPH_COUNT).bytes

  # LOOKUP[luma] = 该亮度应该用哪个字符（下标 0..94），比每次二分查找更快也更简单
  LOOKUP = ATLAS.byteslice(MASK_BYTES + GLYPH_COUNT, 256).bytes

  # COVERAGE[i] = 第 i 个字符的“墨量”（alpha 平均值 / 255，0..1）
  #   背景填充公式要靠它反推：平均亮度 = 墨量×前景亮度 + (1-墨量)×背景亮度
  COVERAGE = MASKS.map { |m| m.sum / (32.0 * 255.0) }

  # ---------------------------------------------------------------------------
  # 四、预计算表：把浮点运算换成整数查表（Ruby 里这两者的速度差接近 3 倍）
  # ---------------------------------------------------------------------------
  # 亮度权重乘 65536 后取整，得到 3 张定点表：IR[r] + IG[g] + IB[b] 就是
  # “luma×255×65536”的整数近似，右移 16 位即得四舍五入后的 0..255 亮度。
  IR_TABLE = Array.new(256) { |v| (0.2126 * v * 65536.0).to_i }
  IG_TABLE = Array.new(256) { |v| (0.7152 * v * 65536.0).to_i }
  IB_TABLE = Array.new(256) { |v| (0.0722 * v * 65536.0).to_i }

  # LUMA_SCALE：定点整数 → 0..1 浮点亮度 的乘数（1 / 65536 / 255）
  LUMA_SCALE = 1.0 / (65536.0 * 255.0)

  # MUL 表的下标基数：颜色差值 d ∈ [-255, 255]，加 255 变成 0..510，再 ×256 与 alpha 拼接
  MUL_STRIDE = 256

  # MUL[(d+255)*256 + alpha] = round(d * alpha / 255)
  #   这正是“背景色向前景色线性插值”的那一步；预计算后每像素只需一次下标访问。
  #   用 511×256 = 130816 个整数换取每像素 3 次乘除法的节省，非常划算。
  MUL = Array.new(511 * MUL_STRIDE) do |k|
    # k 拆成“差值索引”和“alpha”两部分，避免二维数组的二次寻址
    d = (k / MUL_STRIDE) - 255
    # alpha 就是低 8 位
    a = k % MUL_STRIDE
    # Ruby 的整数除法向负无穷取整，这里用手工四舍五入（远离零）以贴合原版 rint 行为
    (d * a + (d >= 0 ? 127 : -127)) / 255
  end

  # ---------------------------------------------------------------------------
  # 五、几何换算：列数 + 源尺寸 → 字符行数
  # ---------------------------------------------------------------------------
  # row_count：按字符格宽高比换算行数，保证输出画面与原视频比例完全一致
  #   公式：rows = round(columns * srcH * cellW / (srcW * cellH))
  #   例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行
  def self.row_count(src_w, src_h, columns, cell_w = CELL_W, cell_h = CELL_H)
    # 任一参数非法（0 或负数）都返回 0，调用方据此显示“无图像”，也避免除零
    return 0 if src_w.to_i <= 0 || src_h.to_i <= 0 || columns.to_i <= 0
    # 字符格至少 1 像素，防止外部传入 0 造成除零
    cw = cell_w.to_i < 1 ? 1 : cell_w.to_i
    # 同上，高度也做保护
    ch = cell_h.to_i < 1 ? 1 : cell_h.to_i
    # 浮点计算 + round 四舍五入，最少给 1 行，避免超宽视频算出 0 行导致画面空白
    [1, (columns.to_f * src_h.to_f * cw / (src_w.to_f * ch)).round].max
  end

  # clamp_columns：把列数夹到合法区间，GUI 滑块与命令行参数都走这里，行为统一
  def self.clamp_columns(columns)
    # to_i 容错（字符串/浮点都能接受），再与上下限比较
    [[columns.to_i, MIN_COLUMNS].max, MAX_COLUMNS].min
  end

  # ---------------------------------------------------------------------------
  # 六、颜色工具说明（对应原版 Xyx::scaledColor）
  #   scaleColor 的语义是“保持色相、把颜色整体缩放到指定亮度，峰值超 255 时等比压回”。
  #   这个操作每个字符格要算 2 次（前景 + 背景），是全程序最热的路径，
  #   所以真实实现直接内联在 render_grid 里（见第七章），避免每格创建临时数组。
  # ---------------------------------------------------------------------------

  # ---------------------------------------------------------------------------
  # 七、核心渲染：把“列数×行数”的小网格变成 (rows*8) × (cols*4) 的彩色字符画
  # ---------------------------------------------------------------------------
  # render_grid(grid, cols, rows, fill)
  #   grid：二进制字符串（cols*rows*3 字节，RGB 顺序）或整数数组
  #   返回：二进制字符串（rows*CELL_H*cols*CELL_W*3 字节，RGB 顺序），可直接存 PNG / 喂编码器
  #
  # 逐格算法（与 SPEC §2 完全一致）：
  #   luma   = (0.2126R + 0.7152G + 0.0722B) / 255
  #   char   = LOOKUP[round(luma*255)]          ← 取“墨量 ≤ 目标亮度”的最后一个字符
  #   wantFg = min(1, luma + 0.26)              ← 笔画比底色亮一点，字才看得清
  #   fg     = scaleColor(src, wantFg)
  #   bgY    = clamp((luma - coverage*wantFg) / (1 - coverage), 0, 1)  ← 反推背景亮度
  #   bg     = 填充开关 ? scaleColor(src, bgY) : 黑
  #   out    = bg + (fg - bg) * mask / 255      ← 用 4×8 蒙版插值，全不透明
  def self.render_grid(grid, cols, rows, fill_background = true)
    # 列/行必须为正，否则返回空串，调用方按“无图像”处理
    return ''.b if cols.to_i <= 0 || rows.to_i <= 0
    # 统一成整数数组：字符串走 unpack（C 实现，很快），数组直接复用
    src = grid.is_a?(String) ? grid.unpack('C*') : grid
    # 字节数必须正好等于 cols*rows*3，否则说明上游算错，直接返回空串而不是画花屏
    return ''.b if src.nil? || src.length < cols * rows * 3
    # 最终输出缓冲：每格 4×8×3 = 96 字节，预分配容量避免反复扩容（扩容要整块复制）
    out = String.new(capacity: cols * rows * CELL_W * CELL_H * 3)
    # 8 条“像素子行”缓冲：一个字符行由 8 条子行组成，必须先横向拼完再整行接进 out
    #   这是最容易写错的地方——若把一个格子的 8 行连续写入，画面会整列错位
    bands = Array.new(CELL_H) { String.new(capacity: cols * CELL_W * 3) }
    # 当前字符行（0 基）
    row = 0
    # 逐字符行循环
    while row < rows
      # 子行下标（清空缓冲用）
      s = 0
      # 逐条清空 8 条子行（String#clear 保留容量，不产生垃圾）
      while s < CELL_H
        # 清空第 s 条子行
        bands[s].clear
        # 下一条
        s += 1
      end
      # 该字符行在源网格里的首格下标（一行 cols 个格子）
      row_base = row * cols
      # 当前列（0 基）
      col = 0
      # 逐格（列）循环：这里是全程序最热的循环，能省的运算都省掉了
      while col < cols
        # 当前格子在源数组里的首字节偏移（每格 3 字节）
        o = (row_base + col) * 3
        # 取红色分量
        r = src[o]
        # 取绿色分量
        g = src[o + 1]
        # 取蓝色分量
        b = src[o + 2]
        # 定点亮度：两次加法得到 65536 倍的亮度×255
        fixed = IR_TABLE[r] + IG_TABLE[g] + IB_TABLE[b]
        # 四舍五入的整数亮度（0..255），加上半格再右移 16 位
        li = (fixed + 32768) >> 16
        # 夹到 0..255（浮点误差可能让极少数像素越界 1）
        li = 255 if li > 255
        # 负数保护（理论上不会出现，但夹一下更稳）
        li = 0 if li < 0
        # 查表得到该格子使用的字符序号
        ci = LOOKUP[li]
        # 该字符的墨量（0..1），背景反推要用
        cov = COVERAGE[ci]
        # 0..1 的浮点亮度：定点值乘一个常数即可（比再做三次浮点乘法快）
        luma = fixed * LUMA_SCALE
        # 前景目标亮度：原版 wantFg = min(1, t + 0.26)
        want = luma + 0.26
        # 上限 1.0（不能比纯白更亮）
        want = 1.0 if want > 1.0
        # 前景色：保持色相缩放到 want（内联展开，避免 scale_rgb 里建临时数组）
        if luma < 1.0e-6
          # 全黑像素：前景也是黑
          fgr = 0
          # 同上
          fgg = 0
          # 同上
          fgb = 0
        else
          # 缩放系数 = 目标亮度 / 当前亮度
          s1 = want / luma
          # 红色通道缩放
          fr = r * s1
          # 绿色通道缩放
          fg_ = g * s1
          # 蓝色通道缩放
          fb = b * s1
          # 取三通道最大值，判断过曝
          peak = fr > fg_ ? (fr > fb ? fr : fb) : (fg_ > fb ? fg_ : fb)
          # 过曝时整体压回 255，保证不偏色
          if peak > 255.0
            # 压回系数
            k = 255.0 / peak
            # 红色压回
            fr *= k
            # 绿色压回
            fg_ *= k
            # 蓝色压回
            fb *= k
          end
          # 四舍五入并夹到 0..255
          fgr = fr.round
          # 同上
          fgg = fg_.round
          # 同上
          fgb = fb.round
        end
        # 背景色：勾选“背景颜色填充”时按覆盖率反推亮度，否则纯黑
        if fill_background && cov < 0.999
          # 由 “平均亮度 = 墨量×前景亮度 + (1-墨量)×背景亮度” 反解背景亮度
          by = (luma - cov * want) / (1.0 - cov)
          # 负数（深色格）按下限 0 处理
          by = 0.0 if by < 0.0
          # 超亮（过曝格）按上限 1 处理
          by = 1.0 if by > 1.0
          # 亮度为 0 或背景亮度为 0 时直接黑，避免除零
          if by <= 0.0 || luma < 1.0e-6
            # 黑色背景
            bgr = 0
            # 同上
            bgg = 0
            # 同上
            bgb = 0
          else
            # 背景缩放系数
            s2 = by / luma
            # 红色缩放
            br = r * s2
            # 绿色缩放
            bg_ = g * s2
            # 蓝色缩放
            bb = b * s2
            # 峰值判断（过曝要压回）
            peak = br > bg_ ? (br > bb ? br : bb) : (bg_ > bb ? bg_ : bb)
            # 只有过曝才压缩，绝大部分格子走不到这里
            if peak > 255.0
              # 压回系数
              k = 255.0 / peak
              # 红色压回
              br *= k
              # 绿色压回
              bg_ *= k
              # 蓝色压回
              bb *= k
            end
            # 四舍五入并夹到 0..255
            bgr = br.round
            # 同上
            bgg = bg_.round
            # 同上
            bgb = bb.round
          end
        else
          # 未开启背景填充，或该字符墨量≈1（实心），背景一律纯黑
          bgr = 0
          # 同上
          bgg = 0
          # 同上
          bgb = 0
        end
        # 三个通道的“前景-背景”差值，MUL 表要用它做插值
        dr = fgr - bgr
        # 同上
        dg = fgg - bgg
        # 同上
        db = fgb - bgb
        # 三张 MUL 表的行首下标（(d+255)×256），每格算一次、每像素复用 32 次
        base_r = (dr + 255) * MUL_STRIDE
        # 同上
        base_g = (dg + 255) * MUL_STRIDE
        # 同上
        base_b = (db + 255) * MUL_STRIDE
        # 该字符的 32 个 alpha 值（4×8 逐行排列：前 4 个是第一子行，依此类推）
        mask = MASKS[ci]
        # 子行下标 0..CELL_H-1
        p = 0
        # 逐子行处理：手工展开 4 个像素，省掉一层内层循环（Ruby 的循环开销不可忽略）
        while p < CELL_H
          # 本子行要写入的缓冲（字符行的第 p 条像素子行）
          sb = bands[p]
          # 本子行 4 个像素在蒙版里的起始下标
          q = p * CELL_W
          # 取出这 4 个像素的 alpha，后面 12 次写入都要用（先取出来避免重复下标计算）
          a0 = mask[q]
          # 第 2 个像素的 alpha
          a1 = mask[q + 1]
          # 第 3 个像素的 alpha
          a2 = mask[q + 2]
          # 第 4 个像素的 alpha
          a3 = mask[q + 3]
          # 按 R,G,B 交错顺序写 4 个像素：String#<< 直接追加单字节，不产生临时字符串
          sb << (bgr + MUL[base_r + a0]) << (bgg + MUL[base_g + a0]) << (bgb + MUL[base_b + a0]) <<
            (bgr + MUL[base_r + a1]) << (bgg + MUL[base_g + a1]) << (bgb + MUL[base_b + a1]) <<
            (bgr + MUL[base_r + a2]) << (bgg + MUL[base_g + a2]) << (bgb + MUL[base_b + a2]) <<
            (bgr + MUL[base_r + a3]) << (bgg + MUL[base_g + a3]) << (bgb + MUL[base_b + a3])
          # 下一条子行
          p += 1
        end
        # 下一个格子
        col += 1
      end
      # 8 条子行按顺序接到输出缓冲，得到“行优先”的最终图像
      s = 0
      # 逐条追加
      while s < CELL_H
        # 追加第 s 条子行
        out << bands[s]
        # 下一条
        s += 1
      end
      # 下一个字符行
      row += 1
    end
    # 返回二进制字符串：长度 rows*8*cols*4*3，可用于 PNG 编码或 rawvideo 喂给编码器
    out
  end

  # render：便捷封装——外部只给“源帧已缩放后的网格”就能出图（等价于 Python 的 render_grid 直调）
  #   说明：视频路径由 ffmpeg 的 scale 滤镜直接给出 cols×rows 网格，省掉一次缩放；
  #   图片路径同样交给 ffmpeg 缩放，因此 Ruby 侧不再实现重采样，保证跨平台结果一致。
  def self.render(grid, columns, fill_background = true)
    # 列数夹到合法区间，避免外部传 0 或超大值把内存撑爆
    cols = clamp_columns(columns)
    # 网格必须至少 3 字节才能推断出宽度，异常时返回空串
    return ''.b if !grid || grid.bytesize < 3
    # 由网格字节数反推行数（cols × rows × 3 = bytesize）
    rows = grid.bytesize / (cols * 3)
    # 行数不足 1 说明尺寸对不上，直接返回空
    return ''.b if rows < 1
    # 交给核心函数渲染
    render_grid(grid, cols, rows, fill_background)
  end

  # ---------------------------------------------------------------------------
  # 八、TXT 字符画
  # ---------------------------------------------------------------------------
  # text_art_grid：把 cols×rows 网格直接转成纯文本（每格一个 ASCII 字符）
  #   不走渲染管线，因为它不需要颜色，只查亮度表取字符，速度很快
  def self.text_art_grid(grid, cols, rows)
    # 参数保护：网格字节数必须足够
    return '' if !grid || cols.to_i <= 0 || rows.to_i <= 0
    # 字符串走 unpack，数组直接用
    src = grid.is_a?(String) ? grid.unpack('C*') : grid
    # 字节数校验，防止越界读到 nil 造成 NoMethodError
    return '' if src.length < cols * rows * 3
    # 预分配输出容量：每行 cols 个字符 + 1 个换行
    out = String.new(capacity: (cols + 1) * rows)
    # 逐行拼接，减少中间字符串数量
    y = 0
    # 行循环
    while y < rows
      # 该行首格在源数组里的偏移
      row_off = y * cols * 3
      # 列循环
      x = 0
      # 逐格查询亮度并追加对应字符
      while x < cols
        # 当前格首字节
        o = row_off + x * 3
        # 定点亮度（与渲染完全相同的公式，保证 TXT 与 PNG 构图一致）
        fixed = IR_TABLE[src[o]] + IG_TABLE[src[o + 1]] + IB_TABLE[src[o + 2]]
        # 四舍五入到 0..255
        li = (fixed + 32768) >> 16
        # 越界夹取（防御浮点误差）
        li = 255 if li > 255
        # 查表得到字符序号，再取 ASCII 码位拼成字符（LOOKUP[idx] 是序号，ORDER[序号] 是码位）
        out << ORDER[LOOKUP[li]].chr
        # 下一列
        x += 1
      end
      # 行尾换行（Windows 文本编辑器也认 \n，保持与 Python 版一致）
      out << "\n"
      # 下一行
      y += 1
    end
    # 返回多行文本
    out
  end

  # text_art：便捷封装，自动由字节数推行数
  def self.text_art(grid, columns)
    # 列数夹取
    cols = clamp_columns(columns)
    # 至少 3 字节才可能是一格
    return '' if !grid || grid.bytesize < 3
    # 反推行数
    rows = grid.bytesize / (cols * 3)
    # 行数非法则返回空串
    return '' if rows < 1
    # 调用核心实现
    text_art_grid(grid, cols, rows)
  end

  # ---------------------------------------------------------------------------
  # 九、PNG 编码（纯 Ruby + 标准库 zlib，不依赖 rmagick / ImageMagick）
  #   为什么自己写：目标机器必须“零依赖”运行，任何 C 图像库都会带来额外 DLL；
  #   PNG 的最小可用子集（8 位真彩、无调色板、filter=0）只有几十行，非常值得。
  # ---------------------------------------------------------------------------
  # png_chunk：拼一个 PNG 数据块 = 长度(4) + 类型(4) + 数据 + CRC32(4)
  def self.png_chunk(type, data)
    # 网络字节序（大端）是 PNG 规定的写法，pack('N') 正好
    [data.bytesize].pack('N') + type + data + [Zlib.crc32(type + data)].pack('N')
  end

  # save_png：把 RGB 字节串写成 PNG 文件，返回 true/false
  def self.save_png(path, width, height, rgb)
    # 尺寸和像素数必须自洽，否则 PNG 会损坏
    return false if width.to_i <= 0 || height.to_i <= 0
    # 字节数校验：必须正好 width*height*3
    return false if !rgb || rgb.bytesize < width * height * 3
    # 每行像素字节数
    stride = width * 3
    # 原始扫描线数据：每行开头加 1 字节 filter 类型 0（None），最简单也足够快
    raw = String.new(capacity: (stride + 1) * height)
    # 逐行拼装（byteslice 不复制整块数据以外的东西，开销很小）
    y = 0
    # 行循环
    while y < height
      # filter 字节 0：不做行间预测，解码端也最省事
      raw << 0.chr
      # 该行的像素字节
      raw << rgb.byteslice(y * stride, stride)
      # 下一行
      y += 1
    end
    # zlib 压缩（BEST_SPEED：字符画是高频噪点，压缩比本来就不高，速度优先）
    idat = Zlib::Deflate.deflate(raw, Zlib::BEST_SPEED)
    # 组装整个 PNG：签名 + IHDR + IDAT + IEND
    png = String.new(capacity: idat.bytesize + 1024)
    # PNG 文件签名（固定 8 字节，任何解码器都靠它识别）
    png << [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A].pack('C*')
    # IHDR：宽、高、位深 8、颜色类型 2(真彩 RGB)、压缩 0、滤波 0、隔行 0
    png << png_chunk('IHDR', [width, height, 8, 2, 0, 0, 0].pack('N2C5'))
    # IDAT：压缩后的扫描线数据
    png << png_chunk('IDAT', idat)
    # IEND：结束块（数据为空）
    png << png_chunk('IEND', ''.b)
    # 二进制写文件；磁盘满/无权限等异常交给上层提示
    File.binwrite(path, png)
    # 一切正常
    true
  rescue SystemCallError, IOError
    # 写文件失败（路径不存在、被占用等）返回 false，不向上抛，界面更好处理
    false
  end

  # ---------------------------------------------------------------------------
  # 十、自检用的合成图（不依赖任何外部素材，保证 --selftest 在任何机器都能跑）
  # ---------------------------------------------------------------------------
  # gradient_grid：生成 cols×rows 的渐变网格（R 随列变、G 随行变、B 为两者平均）
  def self.gradient_grid(cols, rows)
    # 输出缓冲：每格 3 字节
    buf = String.new(capacity: cols * rows * 3)
    # 行循环
    y = 0
    # 逐行填充
    while y < rows
      # 该行的绿色分量（0..255 均匀分布）
      gv = rows > 1 ? (y * 255 / (rows - 1)) : 0
      # 列循环
      x = 0
      # 逐列填充
      while x < cols
        # 该列的红色分量
        rv = cols > 1 ? (x * 255 / (cols - 1)) : 0
        # 红色
        buf << rv
        # 绿色
        buf << gv
        # 蓝色取红绿平均，形成斜向渐变，方便肉眼判断方向是否正确
        buf << ((rv + gv) / 2)
        # 下一列
        x += 1
      end
      # 下一行
      y += 1
    end
    # 返回 RGB 网格
    buf
  end

  # 版本说明文字：进“关于”对话框，也进 README，内容与原版功能描述对齐
  def self.style_detail
    <<~TEXT
      播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。
      帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。
      显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），字符格固定 4×8 像素。
      导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，不可用时回退 libx264 / libx265。
      导出文本：可把当前画面导出为 TXT 字符画；保存 PNG 走纯 Ruby 编码，不依赖 rmagick。
      长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；帧数/时长双重校验，
      残缺文件绝不会报告“已完成”，也不会覆盖同名文件。
    TEXT
  end
end
