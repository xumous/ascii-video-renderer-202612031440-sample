' 徐某 ASCII 渲染引擎的缩放器（三角形滤波 / 双线性，带抗锯齿支持域缩放）。
' 为什么要单独一个文件：预览每帧、导出每帧都要把原视频帧缩到“列数×行数”的小网格，
' 这一步是整条渲染链路里最耗 CPU 的环节（一帧 640×360 → 300×84 要处理 20 多万像素），
' 拆出来可以独立优化、逐行注释，也方便以后换成多线程版本。
' 用到的知识：可分离滤波（separable filter）——先横向缩、再纵向缩，
' 把 O(W*H*K²) 的二维卷积降成 O(W*H*K*2)，速度差一个数量级；
' 缩放时把滤波核半径按缩放倍数放大（Pillow / Qt 平滑缩放的做法），降采样时才不会丢细节、不会出摩尔纹。

Imports System
Imports System.Collections.Generic

Namespace XuMouAscii.Engine

    ''' <summary>
    ''' 徐某专用双线性（三角形核）缩放器：把 RGB24 字节流任意缩放，视觉效果与 PIL 的 BILINEAR 一致。
    ''' 只缓存一套尺寸的权重，尺寸变化时重建；同一尺寸连续调用（播放 / 导出）零额外分配。
    ''' </summary>
    Friend NotInheritable Class BilinearResampler

        ' 上一次使用的源 / 目标尺寸；四个值都没变就复用权重，避免每帧重算。
        Private _srcW As Integer
        Private _srcH As Integer
        Private _dstW As Integer
        Private _dstH As Integer
        ' 横向：每个目标像素覆盖的源像素起始下标（长度 = dstW）。
        Private _hStart As Integer() = Array.Empty(Of Integer)()
        ' 横向：每个目标像素覆盖的源像素个数（长度 = dstW）。
        Private _hCount As Integer() = Array.Empty(Of Integer)()
        ' 横向：每个目标像素的权重在 _hWeights 里的段起点（长度 = dstW），预计算避免热路径累加。
        Private _hOffset As Integer() = Array.Empty(Of Integer)()
        ' 横向：权重展平表（所有段首尾相接，长度 = Σ _hCount）。
        Private _hWeights As Single() = Array.Empty(Of Single)()
        ' 纵向：每个目标像素覆盖的中间行起始下标（长度 = dstH）。
        Private _vStart As Integer() = Array.Empty(Of Integer)()
        ' 纵向：每个目标像素覆盖的中间行个数（长度 = dstH）。
        Private _vCount As Integer() = Array.Empty(Of Integer)()
        ' 纵向：权重段起点（长度 = dstH）。
        Private _vOffset As Integer() = Array.Empty(Of Integer)()
        ' 纵向：权重展平表。
        Private _vWeights As Single() = Array.Empty(Of Single)()
        ' 横向缩放的中间结果缓冲（dstW × srcH × 3 字节），尺寸变化时重新分配。
        Private _tmp As Byte() = Array.Empty(Of Byte)()

        ''' <summary>
        ''' 把 RGB24 的 src（srcW×srcH×3）缩放到 dstW×dstH，返回新的字节数组（RGB24）。
        ''' 调用方保证 src.Length ≥ srcW*srcH*3；内部不做长度校验，省掉热路径上的分支。
        ''' </summary>
        Public Function Resize(src As Byte(), srcW As Integer, srcH As Integer,
                               dstW As Integer, dstH As Integer) As Byte()
            ' 目标尺寸非法时返回空数组：调用方会当成“无图像”处理，避免后续除零。
            If srcW <= 0 OrElse srcH <= 0 OrElse dstW <= 0 OrElse dstH <= 0 OrElse src Is Nothing OrElse src.Length = 0 Then
                ' 非法输入 → 空结果（用零长度数组而不是 Nothing，调用方 .Length 不会崩）。
                Return Array.Empty(Of Byte)()
            End If
            ' 尺寸没变则跳过缩放，直接复制一份，保证调用方拿到独立缓冲、不会误改原帧。
            If srcW = dstW AndAlso srcH = dstH Then
                ' 需要的字节数 = 宽 × 高 × 3 通道。
                Dim need As Integer = srcW * srcH * 3
                ' 按实际长度分配（取较小值），防止调用方传了偏短的数组导致越界。
                Dim copy As Byte() = New Byte(Math.Min(need, src.Length) - 1) {}
                ' 整块复制，Array.Copy 是内存级批量拷贝，比逐字节循环快得多。
                Buffer.BlockCopy(src, 0, copy, 0, copy.Length)
                ' 返回副本，语义与“缩放”一致（调用方永远拿到新数组）。
                Return copy
            End If
            ' 尺寸变化：重建权重与中间缓冲（只在首帧、改列数、换视频时发生，不是热路径）。
            If _srcW <> srcW OrElse _srcH <> srcH OrElse _dstW <> dstW OrElse _dstH <> dstH Then
                ' 计算两轴权重表 + 分配中间缓冲。
                BuildWeights(srcW, srcH, dstW, dstH)
            End If
            ' —— 第一步：横向缩放 ——（源行数不变，每行独立处理，缓存友好）。
            For y As Integer = 0 To srcH - 1
                ' 源行在 src 里的字节偏移：第 y 行 × 每行宽度 × 3 字节。
                Dim sRow As Integer = y * srcW * 3
                ' 中间行在 _tmp 里的字节偏移（中间图宽度是 dstW）。
                Dim dRow As Integer = y * dstW * 3
                ' 逐目标列处理。
                For x As Integer = 0 To dstW - 1
                    ' 本目标像素覆盖区首个源像素下标。
                    Dim start As Integer = _hStart(x)
                    ' 覆盖的源像素个数（= 核半径 × 2 + 1，缩得越小越多）。
                    Dim count As Integer = _hCount(x)
                    ' 本目标像素权重段在展平表里的起点。
                    Dim wBase As Integer = _hOffset(x)
                    ' 三通道累加器（Single 精度足够，且 SIMD 友好；Double 会慢一倍）。
                    Dim accR As Single = 0.0F
                    Dim accG As Single = 0.0F
                    Dim accB As Single = 0.0F
                    ' 遍历覆盖到的每个源像素加权累加。
                    For k As Integer = 0 To count - 1
                        ' 归一化后的权重（同一条轴上权重和为 1，保证整体亮度不漂移）。
                        Dim w As Single = _hWeights(wBase + k)
                        ' 该源像素的字节偏移。
                        Dim p As Integer = sRow + (start + k) * 3
                        ' R 通道加权累加。
                        accR += CSng(src(p)) * w
                        ' G 通道加权累加。
                        accG += CSng(src(p + 1)) * w
                        ' B 通道加权累加。
                        accB += CSng(src(p + 2)) * w
                    Next
                    ' 中间结果像素偏移。
                    Dim q As Integer = dRow + x * 3
                    ' 写入 R（四舍五入 + 钳制到 0~255）。
                    _tmp(q) = ClampByte(accR)
                    ' 写入 G。
                    _tmp(q + 1) = ClampByte(accG)
                    ' 写入 B。
                    _tmp(q + 2) = ClampByte(accB)
                Next
            Next
            ' —— 第二步：纵向缩放 ——（把 dstW × srcH 的中间结果再压成 dstW × dstH）。
            Dim dst As Byte() = New Byte(dstW * dstH * 3 - 1) {}
            ' 逐目标行处理。
            For y As Integer = 0 To dstH - 1
                ' 本目标行覆盖区首个中间行下标。
                Dim start As Integer = _vStart(y)
                ' 覆盖的中间行数。
                Dim count As Integer = _vCount(y)
                ' 本目标行权重段的起点。
                Dim wBase As Integer = _vOffset(y)
                ' 输出行的字节偏移。
                Dim dRow As Integer = y * dstW * 3
                ' 逐列处理。
                For x As Integer = 0 To dstW - 1
                    ' 三通道累加器。
                    Dim accR As Single = 0.0F
                    Dim accG As Single = 0.0F
                    Dim accB As Single = 0.0F
                    ' 列在行内的字节偏移。
                    Dim col As Integer = x * 3
                    ' 遍历覆盖到的每个中间行。
                    For k As Integer = 0 To count - 1
                        ' 归一化权重。
                        Dim w As Single = _vWeights(wBase + k)
                        ' 中间结果里该像素的偏移。
                        Dim p As Integer = (start + k) * dstW * 3 + col
                        ' R 加权累加。
                        accR += CSng(_tmp(p)) * w
                        ' G 加权累加。
                        accG += CSng(_tmp(p + 1)) * w
                        ' B 加权累加。
                        accB += CSng(_tmp(p + 2)) * w
                    Next
                    ' 输出像素偏移。
                    Dim q As Integer = dRow + col
                    ' 写入 R。
                    dst(q) = ClampByte(accR)
                    ' 写入 G。
                    dst(q + 1) = ClampByte(accG)
                    ' 写入 B。
                    dst(q + 2) = ClampByte(accB)
                Next
            Next
            ' 返回缩放结果（RGB24，尺寸 dstW × dstH）。
            Return dst
        End Function

        ''' <summary>构建两轴权重表、段偏移表、中间缓冲；只在尺寸变化时调用一次。</summary>
        Private Sub BuildWeights(srcW As Integer, srcH As Integer, dstW As Integer, dstH As Integer)
            ' 记录本次尺寸，下次进来比对，相同就跳过重建。
            _srcW = srcW
            _srcH = srcH
            _dstW = dstW
            _dstH = dstH
            ' 横向权重（源宽 srcW → 目标宽 dstW），ByRef 一次带回四张表。
            BuildAxis(srcW, dstW, _hStart, _hCount, _hOffset, _hWeights)
            ' 纵向权重（源高 srcH → 目标高 dstH）。
            BuildAxis(srcH, dstH, _vStart, _vCount, _vOffset, _vWeights)
            ' 中间缓冲：宽度已缩到 dstW，行数仍为源高 srcH，每像素 3 字节。
            _tmp = New Byte(dstW * srcH * 3 - 1) {}
        End Sub

        ''' <summary>
        ''' 构建单轴权重：三角形（线性）核，核半径随缩放倍数放大，降采样时等价于低通滤波。
        ''' 输出四张表：每段起点 / 每段长度 / 每段在展平表里的偏移 / 展平权重。
        ''' </summary>
        Private Shared Sub BuildAxis(srcLen As Integer, dstLen As Integer,
                                    ByRef starts As Integer(), ByRef counts As Integer(),
                                    ByRef offsets As Integer(), ByRef weights As Single())
            ' 每个目标像素对应多少源像素：>1 是缩小，<1 是放大。
            Dim scale As Double = CDbl(srcLen) / CDbl(dstLen)
            ' 核半径：放大时用 1（纯双线性插值），缩小时按倍数放大（抗锯齿的关键）。
            Dim support As Double = Math.Max(1.0, scale)
            ' 每段起点表。
            Dim st As Integer() = New Integer(dstLen - 1) {}
            ' 每段长度表。
            Dim ct As Integer() = New Integer(dstLen - 1) {}
            ' 每段在展平权重表里的偏移。
            Dim ofs As Integer() = New Integer(dstLen - 1) {}
            ' 权重展平表：预估容量 = 目标像素数 × 每个像素覆盖的源像素数，避免 List 反复扩容。
            Dim list As List(Of Single) = New List(Of Single)(dstLen * (CInt(Math.Ceiling(support)) * 2 + 1))
            ' 逐目标像素构建。
            For i As Integer = 0 To dstLen - 1
                ' 目标像素中心映射回源坐标（+0.5 再 -0.5 是半像素对齐，保证图像不偏移）。
                Dim center As Double = (i + 0.5) * scale - 0.5
                ' 覆盖区左边界（四舍五入到整数源像素）。
                Dim left As Integer = CInt(Math.Round(center - support))
                ' 覆盖区右边界。
                Dim right As Integer = CInt(Math.Round(center + support))
                ' 左越界钳制（图像边缘）。
                If left < 0 Then left = 0
                ' 右越界钳制。
                If right > srcLen - 1 Then right = srcLen - 1
                ' 极端缩放（目标比源大很多）时保证至少覆盖 1 个源像素。
                If right < left Then right = left
                ' 记录本段在展平表里的起始下标（此刻 list.Count 正好是段首）。
                ofs(i) = list.Count
                ' 权重和，用于归一化。
                Dim sum As Single = 0.0F
                ' 遍历覆盖区，逐源像素算三角形核权重。
                For j As Integer = left To right
                    ' 到中心的归一化距离（0 = 正好命中，1 = 核边缘）。
                    Dim d As Double = Math.Abs(j - center) / support
                    ' 三角形核：中心权重 1，边缘线性降到 0。
                    Dim w As Single = CSng(Math.Max(0.0, 1.0 - d))
                    ' 追加权重。
                    list.Add(w)
                    ' 累计权重和。
                    sum += w
                Next
                ' 理论上不会发生（中心点权重恒为 1），兜底防除零。
                If sum <= 0.0F Then
                    ' 退化成单点最近邻。
                    list(ofs(i)) = 1.0F
                    ' 权重和修正为 1。
                    sum = 1.0F
                End If
                ' 归一化：整段权重除以和，保证该像素总权重 = 1（亮度不失真）。
                For k As Integer = ofs(i) To list.Count - 1
                    ' 逐项归一化。
                    list(k) /= sum
                Next
                ' 记录覆盖区起点。
                st(i) = left
                ' 记录覆盖像素个数。
                ct(i) = right - left + 1
            Next
            ' 把四张表回传给调用方。
            starts = st
            counts = ct
            offsets = ofs
            weights = list.ToArray()
        End Sub

        ''' <summary>把浮点累加值四舍五入并裁剪到 0~255，写成 Byte。</summary>
        Private Shared Function ClampByte(v As Single) As Byte
            ' 负数取 0（加权累加理论上不会出现负值，但浮点误差可能给出 -1e-7）。
            If v <= 0.0F Then Return 0
            ' 超上限取 255。
            If v >= 255.0F Then Return 255
            ' 加 0.5 后截断 = 四舍五入（比 Math.Round 快，且热路径上更直观）。
            Return CByte(v + 0.5F)
        End Function

    End Class

End Namespace
