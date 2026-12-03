' 徐某 ASCII 字符画渲染引擎（VB.NET 版）。
' 职责：解码图集、把任意尺寸的 RGB 帧渲染成彩色字符画位图、生成纯文本字符画。
' 为什么单独一个文件：预览、保存 PNG、导出 TXT、导出视频四条路径必须共用同一套算法，
' 才能保证“屏幕上看到的”和“导出文件里的”逐像素一致（SPEC 第 2 节）。
' 用到的知识：
'   * Rec.709 亮度公式 Y = 0.2126R + 0.7152G + 0.0722B；
'   * 字符墨量 coverage = 4×8 alpha 蒙版的均值，用来反解背景亮度；
'   * 亮度查找表：把 0~255 亮度直接映射成字符序号，省掉每帧比较 95 次的开销；
'   * BGRA32 位图 + LockBits 直写像素，避开 SetPixel 的逐像素封送（快 100 倍以上）。

Imports System
Imports System.Drawing
Imports System.Drawing.Drawing2D
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Runtime.InteropServices
Imports System.Text

Namespace XuMouAscii.Engine

    ''' <summary>
    ''' 徐某 ASCII 渲染引擎（进程级单例）：图集只解码一次，全进程共用。
    ''' 除缓存的缩放器外不持有可变状态，渲染方法可在解码 / 导出线程里直接调用。
    ''' </summary>
    Public NotInheritable Class XuMouAsciiEngine

        ' 字符格宽：4 像素，与原版 task6_3 固定一致（SPEC 第 2 节）。
        Public Const CellW As Integer = 4
        ' 字符格高：8 像素，一个字符占 4×8 的像素块。
        Public Const CellH As Integer = 8
        ' 列数下限：10，和原版滑块一致，再小就看不出内容。
        Public Const MinColumns As Integer = 10
        ' 列数上限：800，和原版滑块一致，再大输出位图会吃掉大量内存（800×4 宽 × 800 行 × 8 高）。
        Public Const MaxColumns As Integer = 800
        ' 可打印 ASCII 个数：32(空格)~126(~)，共 95 个。
        Public Const GlyphCount As Integer = 95
        ' 图集总字节数 = 95×4×8 蒙版 + 95 字符顺序 + 256 查找表 = 3391。
        Private Const AtlasBytes As Integer = GlyphCount * CellW * CellH + GlyphCount + 256

        ' 进程级单例：图集解码有成本，绝不能在每帧渲染时重复做。
        Private Shared ReadOnly _instance As XuMouAsciiEngine = New XuMouAsciiEngine()

        ' 每个字符 4×8 的 alpha 蒙版，紧密排布：glyph*32 + py*4 + px。
        Private ReadOnly _masks As Byte()
        ' 图集里字符的排序字符串（按墨量从淡到浓），长度 95。
        Private ReadOnly _order As String
        ' 亮度查找表：下标 0~255，值 = 字符序号。
        Private ReadOnly _lookup As Byte()
        ' 每个字符的墨量（0~1），用于反解背景亮度。
        Private ReadOnly _coverage As Single()
        ' 缩放器实例：缓存权重，播放 / 导出连续同尺寸调用时不产生额外开销。
        Private ReadOnly _resampler As BilinearResampler = New BilinearResampler()

        ''' <summary>取单例（VB 里 Shared 是关键字，所以属性名用 Instance）。</summary>
        Public Shared ReadOnly Property Instance As XuMouAsciiEngine
            Get
                ' 直接返回静态构造阶段创建好的唯一实例。
                Return _instance
            End Get
        End Property

        ''' <summary>
        ''' 构造函数：解码内嵌图集并做完整性校验，任何不一致立刻抛异常
        ''' （宁可启动即失败，也不能用坏图集渲染出错色画面）。
        ''' </summary>
        Private Sub New()
            ' base64 → 原始字节；AtlasData 里的字符串与 shared/atlas_base64.txt 完全一致。
            Dim raw As Byte() = Convert.FromBase64String(AtlasData.Base64)
            ' 长度必须是 3391，否则说明图集被改坏，直接抛异常提示。
            If raw.Length <> AtlasBytes Then
                ' 抛异常让程序启动失败，避免后面渲染出乱码。
                Throw New InvalidOperationException($"图集长度异常：{raw.Length}，应为 {AtlasBytes}")
            End If
            ' 前 3040 字节是 95 个 4×8 蒙版，分配后整块拷贝。
            _masks = New Byte(GlyphCount * CellW * CellH - 1) {}
            ' 从 raw 的第 0 字节开始拷满整个蒙版区。
            Buffer.BlockCopy(raw, 0, _masks, 0, _masks.Length)
            ' 中间 95 字节是排序后的字符（ASCII 顺序被按墨量重排过），按 Latin1 逐字节转成字符串。
            _order = Encoding.Latin1.GetString(raw, _masks.Length, GlyphCount)
            ' 最后 256 字节是亮度查找表。
            _lookup = New Byte(255) {}
            ' 从蒙版区 + 字符顺序区之后开始拷 256 字节。
            Buffer.BlockCopy(raw, _masks.Length + GlyphCount, _lookup, 0, 256)
            ' 逐字符计算墨量：32 个像素的 alpha 平均值 ÷ 255。
            _coverage = New Single(GlyphCount - 1) {}
            ' 遍历 95 个字符。
            For i As Integer = 0 To GlyphCount - 1
                ' 蒙版 alpha 累加器（最大 32×255 = 8160，Integer 足够）。
                Dim sum As Integer = 0
                ' 遍历该字符的 32 个像素。
                For j As Integer = 0 To CellW * CellH - 1
                    ' 累加 alpha：字符 i 的蒙版起点是 i*32。
                    sum += _masks(i * CellW * CellH + j)
                Next
                ' 归一化到 0~1（除以 32×255）。
                _coverage(i) = sum / CSng(CellW * CellH * 255)
            Next
        End Sub

        ''' <summary>把外部传入的列数钳制到 10~800，所有入口都必须先过这一关。</summary>
        Public Shared Function ClampColumns(columns As Integer) As Integer
            ' 下限保护：小于 10 一律按 10 处理。
            If columns < MinColumns Then Return MinColumns
            ' 上限保护：大于 800 一律按 800 处理。
            If columns > MaxColumns Then Return MaxColumns
            ' 合法值原样返回。
            Return columns
        End Function

        ''' <summary>
        ''' 按原视频宽高比换算字符行数：rows = round(cols * srcH * CellW / (srcW * CellH))，至少 1 行。
        ''' 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行。
        ''' </summary>
        Public Function RowCount(srcW As Integer, srcH As Integer, columns As Integer) As Integer
            ' 任一参数非法就返回 0，调用方显示“无图像”，避免除零崩溃。
            If srcW <= 0 OrElse srcH <= 0 OrElse columns <= 0 Then Return 0
            ' 用 Double 计算再四舍五入，和 Python/Qt 版的 round 结果一致（4×8 格宽高比换算）。
            Dim rows As Double = columns * CDbl(srcH) * CellW / (CDbl(srcW) * CellH)
            ' 四舍五入（AwayFromZero 与 Python 的 round 在半整数处略有差异，但差 1 行肉眼不可见）。
            Dim r As Integer = CInt(Math.Round(rows, MidpointRounding.AwayFromZero))
            ' 至少 1 行：极端扁长画面也不能返回 0。
            If r < 1 Then Return 1
            ' 返回换算结果。
            Return r
        End Function

        ''' <summary>把一帧完整图像（任意尺寸）渲染成字符画位图；调用方负责 Dispose。</summary>
        Public Function RenderFrame(rgb As Byte(), srcW As Integer, srcH As Integer, columns As Integer,
                                   fillBackground As Boolean, ByRef rows As Integer) As Bitmap
            ' 先钳制列数，保证任何入口传 0 或 5000 都不会拖垮内存。
            columns = ClampColumns(columns)
            ' 计算行数（按源帧宽高比）。
            rows = RowCount(srcW, srcH, columns)
            ' 源帧为空或行数非法时返回 Nothing，界面据此保持空状态。
            If rgb Is Nothing OrElse rgb.Length < CLng(srcW) * srcH * 3 OrElse rows <= 0 Then
                ' 明确置 0，避免调用方误用行数。
                rows = 0
                ' 返回空引用，由调用方判空。
                Return Nothing
            End If
            ' 先缩到“一格一像素”的小网格，再走统一的格子渲染，避免两套颜色逻辑不一致。
            Dim grid As Byte() = _resampler.Resize(rgb, srcW, srcH, columns, rows)
            ' 网格 → 位图。
            Return RenderGrid(grid, columns, rows, fillBackground)
        End Function

        ''' <summary>把已经是“列×行”的 RGB 网格渲染成位图（导出视频时 ffmpeg 已缩好，省一次缩放）。</summary>
        Public Function RenderGrid(gridRgb As Byte(), columns As Integer, rows As Integer,
                                   fillBackground As Boolean) As Bitmap
            ' 先得到 RGB24 渲染结果（导出视频也走这个方法，避免位图往返）。
            Dim rgb As Byte() = RenderGridRgb(gridRgb, columns, rows, fillBackground)
            ' 参数非法时返回 Nothing，由调用方判空。
            If rgb Is Nothing Then Return Nothing
            ' RGB24 → BGRA32 后封装成 GDI+ 位图。
            Return CreateBitmap(RgbToBgra(rgb, columns * CellW * rows * CellH), columns * CellW, rows * CellH)
        End Function

        ''' <summary>
        ''' 把“列×行”网格渲染成 RGB24 紧密字节流；导出视频时直接喂给编码器，省掉一次位图往返。
        ''' 内部只用局部变量，可在工作线程安全调用。
        ''' </summary>
        Public Function RenderGridRgb(gridRgb As Byte(), columns As Integer, rows As Integer,
                                      fillBackground As Boolean) As Byte()
            ' 参数校验：行列必须为正，网格字节数必须够，否则返回 Nothing。
            If gridRgb Is Nothing OrElse columns <= 0 OrElse rows <= 0 OrElse
               gridRgb.Length < CLng(columns) * rows * 3 Then
                ' 无效输入 → 空引用（调用方判空后报错）。
                Return Nothing
            End If
            ' 输出位图宽度：列数 × 4 像素。
            Dim width As Integer = columns * CellW
            ' 输出位图高度：行数 × 8 像素。
            Dim height As Integer = rows * CellH
            ' RGB24 输出缓冲：每像素 3 字节。
            Dim rgbOut As Byte() = New Byte(width * height * 3 - 1) {}
            ' 逐字符行渲染。
            For ry As Integer = 0 To rows - 1
                ' 该行在网格里的起始像素偏移（每格 3 字节）。
                Dim gridRow As Integer = ry * columns * 3
                ' 该行在输出位图里的起始字节偏移（一格高 8 像素 × 每像素 3 字节）。
                Dim outRow As Integer = ry * CellH * width * 3
                ' 逐字符列渲染。
                For cx As Integer = 0 To columns - 1
                    ' 网格像素的字节偏移。
                    Dim p As Integer = gridRow + cx * 3
                    ' 取出源色三个通道（0~255）。
                    Dim r As Double = gridRgb(p)
                    ' G 通道。
                    Dim g As Double = gridRgb(p + 1)
                    ' B 通道。
                    Dim b As Double = gridRgb(p + 2)
                    ' Rec.709 亮度，归一化到 0~1。
                    Dim luma As Double = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
                    ' 0~255 整数亮度，作为查找表下标（ToEven 与 Python 的 rint 一致）。
                    Dim l255 As Integer = CInt(Math.Round(0.2126 * r + 0.7152 * g + 0.0722 * b, MidpointRounding.ToEven))
                    ' 下限钳制（浮点误差可能给出 -1）。
                    If l255 < 0 Then l255 = 0
                    ' 上限钳制。
                    If l255 > 255 Then l255 = 255
                    ' 查表拿到该亮度应该用的字符序号。
                    Dim gi As Integer = _lookup(l255)
                    ' 该字符的墨量，用于反解背景亮度。
                    Dim cov As Double = _coverage(gi)
                    ' 前景目标亮度：比原色亮 0.26，笔画才看得清（与原版 wantFg 一致）。
                    Dim wantFg As Double = Math.Min(1.0, luma + 0.26)
                    ' 前景色三通道（保持色相缩放到 wantFg 亮度）。
                    Dim fgR As Double = 0
                    Dim fgG As Double = 0
                    Dim fgB As Double = 0
                    ' 调用缩放函数，ByRef 带回结果。
                    ScaleColor(r, g, b, luma, wantFg, fgR, fgG, fgB)
                    ' 背景色初值（纯黑）。
                    Dim bgR As Double = 0
                    Dim bgG As Double = 0
                    Dim bgB As Double = 0
                    ' 勾选了“背景颜色填充”才反解背景亮度。
                    If fillBackground Then
                        ' 分母保护：墨量接近 1 时 1-cov 会趋近 0。
                        Dim denom As Double = Math.Max(0.000001, 1.0 - cov)
                        ' 由“平均亮度 = 墨量×前景亮度 + (1-墨量)×背景亮度”反解背景亮度。
                        Dim bgY As Double = (luma - cov * wantFg) / denom
                        ' 下限钳制，避免出现负色。
                        If bgY < 0 Then bgY = 0
                        ' 上限钳制，避免过曝。
                        If bgY > 1 Then bgY = 1
                        ' 背景色同样保持色相缩放。
                        ScaleColor(r, g, b, luma, bgY, bgR, bgG, bgB)
                    End If
                    ' 该字符蒙版在 _masks 里的起始下标。
                    Dim maskBase As Integer = gi * CellW * CellH
                    ' 该字符格左上角在输出缓冲里的字节偏移。
                    Dim cellBase As Integer = outRow + cx * CellW * 3
                    ' 逐蒙版行（8 行）。
                    For py As Integer = 0 To CellH - 1
                        ' 该蒙版行在输出缓冲里的字节偏移。
                        Dim rowBase As Integer = cellBase + py * width * 3
                        ' 逐蒙版列（4 列）。
                        For px As Integer = 0 To CellW - 1
                            ' alpha：0 = 纯背景，255 = 纯前景。
                            Dim a As Integer = _masks(maskBase + py * CellW + px)
                            ' 归一化 alpha 到 0~1。
                            Dim af As Double = a / 255.0
                            ' 在背景色与前景色之间按 alpha 线性插值（R）。
                            Dim orv As Double = bgR + (fgR - bgR) * af
                            ' G 通道插值。
                            Dim ogv As Double = bgG + (fgG - bgG) * af
                            ' B 通道插值。
                            Dim obv As Double = bgB + (fgB - bgB) * af
                            ' 输出像素的字节偏移。
                            Dim q As Integer = rowBase + px * 3
                            ' 写 R（四舍五入 + 钳制）。
                            rgbOut(q) = ToByteValue(orv)
                            ' 写 G。
                            rgbOut(q + 1) = ToByteValue(ogv)
                            ' 写 B。
                            rgbOut(q + 2) = ToByteValue(obv)
                        Next
                    Next
                Next
            Next
            ' 返回 RGB24 结果，长度 = width*height*3。
            Return rgbOut
        End Function

        ''' <summary>RGB24 → BGRA32（GDI+ 的通道顺序），顺便把 alpha 填满 255。</summary>
        Public Shared Function RgbToBgra(rgb As Byte(), pixels As Integer) As Byte()
            ' 输出缓冲：每像素 4 字节。
            Dim bgra As Byte() = New Byte(pixels * 4 - 1) {}
            ' 源下标 s 每次 +3，目标下标 d 每次 +4。
            Dim s As Integer = 0
            ' 目标下标从 0 开始。
            Dim d As Integer = 0
            ' 逐像素搬运。
            For i As Integer = 0 To pixels - 1
                ' 目标第 0 字节放 B（源第 2 字节）。
                bgra(d) = rgb(s + 2)
                ' 第 1 字节放 G（源第 1 字节）。
                bgra(d + 1) = rgb(s + 1)
                ' 第 2 字节放 R（源第 0 字节）。
                bgra(d + 2) = rgb(s)
                ' 第 3 字节 alpha 固定不透明（字符画没有透明区域）。
                bgra(d + 3) = 255
                ' 源偏移前进 3 字节。
                s += 3
                ' 目标偏移前进 4 字节。
                d += 4
            Next
            ' 返回 BGRA 缓冲。
            Return bgra
        End Function

        ''' <summary>把 BGRA32 字节缓冲封装成 32 位位图；处理行对齐（stride）差异。</summary>
        Public Shared Function CreateBitmap(bgra As Byte(), width As Integer, height As Integer) As Bitmap
            ' 32bppRgb：不带 alpha 语义，绘制更快，也不会被某些显卡当半透明处理。
            Dim bmp As New Bitmap(width, height, PixelFormat.Format32bppRgb)
            ' 锁定整幅位图，拿到首地址直接写内存（比 SetPixel 快两个数量级）。
            Dim data As BitmapData = bmp.LockBits(New Rectangle(0, 0, width, height),
                                                  ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb)
            ' 无论如何都要解锁，否则位图不可再使用。
            Try
                ' 逐行拷贝：32bpp 的行字节数一般是 width*4，但 GDI+ 可能补齐，所以按实际 stride 前进。
                For y As Integer = 0 To height - 1
                    ' 目标行首地址 = 首地址 + y 行 × stride。
                    Dim dst As IntPtr = IntPtr.Add(data.Scan0, y * data.Stride)
                    ' 源行首偏移（源数据本身是紧密的 width*4）。
                    Dim srcOff As Integer = y * width * 4
                    ' 拷一整行（width*4 字节）。
                    Marshal.Copy(bgra, srcOff, dst, width * 4)
                Next
            Finally
                ' 解锁位图（必须执行，否则 GetHbitmap/Save 都会失败）。
                bmp.UnlockBits(data)
            End Try
            ' 返回可用位图。
            Return bmp
        End Function

        ''' <summary>把一帧任意尺寸图像转成纯文本字符画（每格一个字符，行尾换行）。</summary>
        Public Function TextArt(rgb As Byte(), srcW As Integer, srcH As Integer, columns As Integer) As String
            ' 列数钳制，保证 TXT 与 PNG 的构图完全一致。
            columns = ClampColumns(columns)
            ' 按源宽高比算行数。
            Dim rows As Integer = RowCount(srcW, srcH, columns)
            ' 非法输入返回空串，调用方提示失败。
            If rgb Is Nothing OrElse rows <= 0 OrElse rgb.Length < CLng(srcW) * srcH * 3 Then Return String.Empty
            ' 缩到“一格一像素”的网格。
            Dim grid As Byte() = _resampler.Resize(rgb, srcW, srcH, columns, rows)
            ' 复用网格版文本渲染，避免再写一遍查表逻辑。
            Return TextArtGrid(grid, columns, rows)
        End Function

        ''' <summary>把已经是“列×行”的网格直接转成文本字符画，播放 / 导出时避免二次缩放。</summary>
        Public Function TextArtGrid(gridRgb As Byte(), columns As Integer, rows As Integer) As String
            ' 参数校验：行列必须为正，网格字节数必须够。
            If gridRgb Is Nothing OrElse columns <= 0 OrElse rows <= 0 OrElse
               gridRgb.Length < CLng(columns) * rows * 3 Then
                ' 无效网格 → 空串（调用方据此提示导出失败）。
                Return String.Empty
            End If
            ' 预分配字符串构造器：列数×行数 + 每行一个换行 + 少量余量，避免反复扩容。
            Dim sb As New StringBuilder(columns * rows + rows + 8)
            ' 逐行拼接。
            For y As Integer = 0 To rows - 1
                ' 该行在网格里的字节偏移。
                Dim rowBase As Integer = y * columns * 3
                ' 逐列取字符。
                For x As Integer = 0 To columns - 1
                    ' 像素字节偏移。
                    Dim p As Integer = rowBase + x * 3
                    ' 计算加权亮度（0~255 浮点）。
                    Dim lum As Double = 0.2126 * gridRgb(p) + 0.7152 * gridRgb(p + 1) + 0.0722 * gridRgb(p + 2)
                    ' 四舍五入成查找表下标（ToEven 与 numpy.rint 一致）。
                    Dim l255 As Integer = CInt(Math.Round(lum, MidpointRounding.ToEven))
                    ' 下限钳制。
                    If l255 < 0 Then l255 = 0
                    ' 上限钳制。
                    If l255 > 255 Then l255 = 255
                    ' 追加字符：查找表 → 字符序号 → 排序字符串取字符。
                    sb.Append(_order(_lookup(l255)))
                Next
                ' 行尾换行（末尾也保留一个换行，与原版 Python 输出一致）。
                sb.Append(ControlChars.Lf)
            Next
            ' 返回完整文本。
            Return sb.ToString()
        End Function

        ''' <summary>
        ''' 保持色相把颜色缩放到目标亮度（0~1）。峰值超过 255 时整体等比压回，
        ''' 避免单通道先溢出造成偏色。对应原版 Xyx::scaledColor 与 Python 版 _scale_color。
        ''' </summary>
        Private Shared Sub ScaleColor(r As Double, g As Double, b As Double, luma As Double, target As Double,
                                     ByRef outR As Double, ByRef outG As Double, ByRef outB As Double)
            ' 原色全黑或目标亮度为 0：统一输出黑色，避免 0*inf 的数值噪声。
            If luma < 0.000001 OrElse target < 0.000001 Then
                ' 直接黑。
                outR = 0
                ' G 也置 0。
                outG = 0
                ' B 也置 0。
                outB = 0
                ' 提前返回。
                Return
            End If
            ' 缩放系数 = 目标亮度 / 当前亮度。
            Dim scale As Double = target / luma
            ' 三通道同乘，色相不变。
            Dim nr As Double = r * scale
            ' G 同乘。
            Dim ng As Double = g * scale
            ' B 同乘。
            Dim nb As Double = b * scale
            ' 取最大通道值，判断是否需要压缩。
            Dim peak As Double = nr
            ' 与 G 比较。
            If ng > peak Then peak = ng
            ' 与 B 比较。
            If nb > peak Then peak = nb
            ' 峰值超过 255 就整体等比压回（保证不发生单通道裁剪造成的偏色）。
            If peak > 255.0 Then
                ' 压缩系数。
                Dim k As Double = 255.0 / peak
                ' R 压回。
                nr *= k
                ' G 压回。
                ng *= k
                ' B 压回。
                nb *= k
            End If
            ' 输出结果。
            outR = nr
            ' 输出 G。
            outG = ng
            ' 输出 B。
            outB = nb
        End Sub

        ''' <summary>0~255 浮点值转 Byte：四舍五入 + 钳制。</summary>
        Private Shared Function ToByteValue(v As Double) As Byte
            ' 负数取 0。
            If v <= 0.0 Then Return 0
            ' 超上限取 255。
            If v >= 255.0 Then Return 255
            ' 加 0.5 截断 = 四舍五入。
            Return CByte(v + 0.5)
        End Function

        ''' <summary>把渲染结果存成 PNG 或 JPEG（按扩展名决定），成功返回 True。</summary>
        Public Shared Function SaveBitmap(bmp As Bitmap, path As String) As Boolean
            ' 空位图或空路径不保存，避免生成 0 字节文件。
            If bmp Is Nothing OrElse String.IsNullOrWhiteSpace(path) Then Return False
            ' 保存过程中的 IO 异常统一转成 False，由界面弹提示。
            Try
                ' 取扩展名判断格式（.jpg/.jpeg → JPEG，其它一律 PNG）。
                Dim ext As String = System.IO.Path.GetExtension(path).ToLowerInvariant()
                ' JPEG 分支。
                If ext = ".jpg" OrElse ext = ".jpeg" Then
                    ' 查系统 JPEG 编码器。
                    Dim enc As ImageCodecInfo = GetEncoder(ImageFormat.Jpeg)
                    ' 找不到编码器就退化成默认质量保存（极少数精简系统会缺编码器）。
                    If enc Is Nothing Then
                        ' 用 GDI+ 默认质量写 JPEG。
                        bmp.Save(path, ImageFormat.Jpeg)
                        ' 视为成功。
                        Return True
                    End If
                    ' 构造编码参数集合（只有一项：质量）。
                    Using ps As New EncoderParameters(1)
                        ' 质量 90：兼顾体积与清晰度（字符画边缘锐利，太高体积暴涨）。
                        ps.Param(0) = New EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 90L)
                        ' 按指定编码器 + 参数保存。
                        bmp.Save(path, enc, ps)
                    End Using
                Else
                    ' 其余扩展名一律存 PNG（无损，字符画最合适）。
                    bmp.Save(path, ImageFormat.Png)
                End If
                ' 保存成功。
                Return True
            Catch ex As Exception
                ' 磁盘满、无权限、路径非法等一律返回 False。
                Return False
            End Try
        End Function

        ''' <summary>按格式查 GDI+ 编码器，找不到返回 Nothing。</summary>
        Private Shared Function GetEncoder(format As ImageFormat) As ImageCodecInfo
            ' 遍历系统已注册的全部图像编码器。
            For Each codec As ImageCodecInfo In ImageCodecInfo.GetImageEncoders()
                ' 比对格式 GUID，命中即返回。
                If codec.FormatID = format.Guid Then Return codec
            Next
            ' 未找到。
            Return Nothing
        End Function

    End Class

End Namespace
