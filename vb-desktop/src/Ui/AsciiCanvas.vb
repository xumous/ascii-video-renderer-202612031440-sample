' 徐某字符画画布控件（VB.NET 自绘面板）。
' 职责：黑底显示当前字符画，等比最大填满窗口，放大时保持字符笔画锐利；空状态给拖入提示。
' 为什么自绘而不用 PictureBox：PictureBox 的 SizeMode 只能四选一，
' 无法同时做到“等比 + 居中 + 最近邻放大”，自己重写 OnPaint 反而更短、更可控。
' 用到的知识：双缓冲（DoubleBuffered）消除闪烁、Graphics 插值模式（NearestNeighbor 保笔画）、
' 文本居中绘制（StringFormat）。

Imports System
Imports System.Drawing
Imports System.Drawing.Drawing2D
Imports System.Windows.Forms

Namespace XuMouAscii.Ui

    ''' <summary>字符画画布：黑底 + 等比居中 + 空状态提示。</summary>
    Public NotInheritable Class AsciiCanvas
        Inherits Panel

        ' 当前要显示的字符画位图；Nothing 表示空状态。
        Private _art As Bitmap = Nothing

        ' 空状态提示文字（由主窗体设置）。
        Public Property HintText As String = "把视频或图片拖到这里，或点击右侧「打开视频」"

        ''' <summary>构造函数：打开双缓冲与重绘策略，避免窗口缩放时闪烁。</summary>
        Public Sub New()
            ' 双缓冲：所有绘制先在内存位图上完成再一次性贴到屏幕。
            DoubleBuffered = True
            ' 尺寸变化触发重绘（否则拉大窗口会留下旧画面残影）。
            ResizeRedraw = True
            ' 黑底：字符画本来就是黑底，控件背景也设黑，视觉更统一。
            BackColor = Color.Black
            ' 画布不需要键盘焦点（快捷键由主窗体处理）。
            TabStop = False
        End Sub

        ''' <summary>设置要显示的字符画；传 Nothing 回到空状态。旧位图由调用方负责 Dispose。</summary>
        Public Sub SetArt(art As Bitmap)
            ' 记录新位图（不负责释放旧图，避免重复 Dispose）。
            _art = art
            ' 请求重绘。
            Invalidate()
        End Sub

        ''' <summary>重绘逻辑：黑底 → 有图则等比居中绘制，无图则画提示文字。</summary>
        Protected Overrides Sub OnPaint(e As PaintEventArgs)
            ' 先让基类处理背景（Panel 的默认绘制）。
            MyBase.OnPaint(e)
            ' 取绘图对象。
            Dim g As Graphics = e.Graphics
            ' 再刷一遍纯黑，确保任何遗留像素都被清掉。
            g.Clear(Color.Black)
            ' 本地快照，避免绘制中途被其它线程改掉。
            Dim art As Bitmap = _art
            ' 空状态：居中的灰色提示文字。
            If art Is Nothing OrElse art.Width <= 0 OrElse art.Height <= 0 Then
                ' 灰色画刷。
                Using brush As New SolidBrush(Color.FromArgb(150, 150, 150))
                    ' 居中对齐格式。
                    Using fmt As New StringFormat()
                        ' 水平居中。
                        fmt.Alignment = StringAlignment.Center
                        ' 垂直居中。
                        fmt.LineAlignment = StringAlignment.Center
                        ' 把提示文字画在客户区中央。
                        g.DrawString(HintText, Font, brush, ClientRectangle, fmt)
                    End Using
                End Using
                ' 空状态绘制结束。
                Return
            End If
            ' 计算等比缩放：取宽 / 高两个方向的较小比例，保证完整显示且不变形。
            Dim scale As Double = Math.Min(ClientSize.Width / CDbl(art.Width), ClientSize.Height / CDbl(art.Height))
            ' 窗口被压到 0 时直接跳过（避免除零 / 负尺寸）。
            If scale <= 0 Then Return
            ' 目标宽度（至少 1 像素）。
            Dim w As Integer = Math.Max(1, CInt(Math.Round(art.Width * scale)))
            ' 目标高度（至少 1 像素）。
            Dim h As Integer = Math.Max(1, CInt(Math.Round(art.Height * scale)))
            ' 居中偏移 X：多余空间平均分到两侧。
            Dim x As Integer = (ClientSize.Width - w) \ 2
            ' 居中偏移 Y。
            Dim y As Integer = (ClientSize.Height - h) \ 2
            ' 最近邻插值：字符蒙版是 4×8 的硬边像素，用双线性会被糊成灰边。
            g.InterpolationMode = InterpolationMode.NearestNeighbor
            ' 像素对齐到半像素，避免放大后行列错位一像素。
            g.PixelOffsetMode = PixelOffsetMode.Half
            ' 关闭平滑，保持笔画锐利。
            g.SmoothingMode = SmoothingMode.None
            ' 一次绘制完成（源矩形 = 整幅图，目标矩形 = 等比居中区域）。
            g.DrawImage(art, New Rectangle(x, y, w, h), New Rectangle(0, 0, art.Width, art.Height), GraphicsUnit.Pixel)
        End Sub

    End Class

End Namespace
