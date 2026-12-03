' 徐某图片读取 / 文本落盘（VB.NET 版）。
' 职责：把任意图片文件读成 RGB24 字节流供字符画渲染；把 TXT 字符画写到磁盘。
' 为什么需要两种解码方式：GDI+ 覆盖 bmp/png/jpg/gif/tiff，但不支持 webp；
' 遇到 GDI+ 打不开的格式就回退到随包 ffmpeg 解一帧，保证“什么图都能打开”。
' 用到的知识：Bitmap.LockBits + 行 stride（GDI+ 每行可能补对齐字节）、
' Graphics.DrawImage 统一转 24bpp 去掉 alpha 与调色板、ffmpeg rawvideo 管道。

Imports System
Imports System.Diagnostics
Imports System.Drawing
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Runtime.InteropServices
Imports System.Text

Namespace XuMouAscii.Media

    ''' <summary>图片与文本的读写工具（纯静态）。</summary>
    Public NotInheritable Class ImageLoader

        ' 私有构造：纯静态工具类，禁止实例化。
        Private Sub New()
        End Sub

        ''' <summary>
        ''' 读取图片为 RGB24 字节流。成功返回 True；失败时 errorMsg 里带原因。
        ''' 优先 GDI+（快），失败回退 ffmpeg（支持 webp 等冷门格式）。
        ''' </summary>
        Public Shared Function LoadRgb(path As String, ByRef rgb As Byte(), ByRef width As Integer,
                                       ByRef height As Integer, ByRef errorMsg As String) As Boolean
            ' 默认空结果（调用方拿到 Nothing 也能安全判空）。
            rgb = Array.Empty(Of Byte)()
            ' 默认宽 0。
            width = 0
            ' 默认高 0。
            height = 0
            ' 默认无错误。
            errorMsg = String.Empty
            ' 文件不存在直接失败，避免后面抛异常。
            If String.IsNullOrWhiteSpace(path) OrElse Not File.Exists(path) Then
                ' 写明原因。
                errorMsg = "文件不存在：" & path
                ' 返回失败。
                Return False
            End If
            ' 先试 GDI+，失败再回退 ffmpeg。
            Try
                ' GDI+ 读图（会在文件上持有句柄，直到 Bitmap 释放，所以用 Using）。
                Using src As New Bitmap(path)
                    ' 统一转成 24bpp：去掉 alpha（透明部分补黑，符合黑底渲染）、去掉调色板。
                    Using converted As New Bitmap(src.Width, src.Height, PixelFormat.Format24bppRgb)
                        ' 用 Graphics 把原图画到 24bpp 画布上（顺带完成像素格式转换）。
                        Using g As Graphics = Graphics.FromImage(converted)
                            ' 透明区域用黑色填充（字符画是黑底，透明 = 黑最自然）。
                            g.Clear(Color.Black)
                            ' 整幅绘制（不缩放，只做格式转换）。
                            g.DrawImage(src, New Rectangle(0, 0, src.Width, src.Height))
                        End Using
                        ' 锁定像素数据只读访问。
                        Dim data As BitmapData = converted.LockBits(New Rectangle(0, 0, converted.Width, converted.Height),
                                                                    ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb)
                        ' 必须解锁，否则内存里的位图数据不完整。
                        Try
                            ' GDI+ 的 24bpp 是 BGR 顺序，且每行按 4 字节对齐。
                            Dim stride As Integer = data.Stride
                            ' 单行缓冲（取绝对值，理论上 stride 为正，防御一下）。
                            Dim row As Byte() = New Byte(Math.Abs(stride) - 1) {}
                            ' 输出宽。
                            width = converted.Width
                            ' 输出高。
                            height = converted.Height
                            ' 输出 RGB24 缓冲。
                            rgb = New Byte(width * height * 3 - 1) {}
                            ' 逐行搬运。
                            For y As Integer = 0 To height - 1
                                ' 该行在非托管内存里的首地址。
                                Dim p As IntPtr = IntPtr.Add(data.Scan0, y * stride)
                                ' 拷一行到托管数组（Marshal.Copy 是批量拷贝）。
                                Marshal.Copy(p, row, 0, row.Length)
                                ' 输出行的字节偏移。
                                Dim dst As Integer = y * width * 3
                                ' 逐像素做 BGR → RGB 交换。
                                For x As Integer = 0 To width - 1
                                    ' R 来自源的第 3 个字节。
                                    rgb(dst + x * 3) = row(x * 3 + 2)
                                    ' G 保持不变。
                                    rgb(dst + x * 3 + 1) = row(x * 3 + 1)
                                    ' B 来自源的第 1 个字节。
                                    rgb(dst + x * 3 + 2) = row(x * 3)
                                Next
                            Next
                        Finally
                            ' 解锁位图（必须执行）。
                            converted.UnlockBits(data)
                        End Try
                    End Using
                End Using
                ' GDI+ 读取成功。
                Return True
            Catch gdiError As Exception
                ' GDI+ 不支持该格式（典型是 webp）：回退 ffmpeg 解一帧。
                Dim subErr As String = String.Empty
                ' 回退成功就直接返回 True（错误信息不再重要）。
                If LoadRgbByFfmpeg(path, rgb, width, height, subErr) Then Return True
                ' 两条路都失败：把 GDI+ 的原因带上，便于用户判断。
                errorMsg = "无法读取图片：" & gdiError.Message
                ' 追加 ffmpeg 的失败原因（非空才追加）。
                If subErr.Length > 0 Then errorMsg &= " / " & subErr
                ' 返回失败。
                Return False
            End Try
        End Function

        ''' <summary>用随包 ffmpeg 把图片解成 RGB24（webp/tiff 等 GDI+ 不支持的格式兜底）。</summary>
        Private Shared Function LoadRgbByFfmpeg(path As String, ByRef rgb As Byte(), ByRef width As Integer,
                                                ByRef height As Integer, ByRef errorMsg As String) As Boolean
            ' 默认空结果。
            rgb = Array.Empty(Of Byte)()
            ' 默认宽 0。
            width = 0
            ' 默认高 0。
            height = 0
            ' 默认无错误。
            errorMsg = String.Empty
            ' 没有 ffmpeg 就没法兜底。
            Dim ffmpeg As String = FfmpegTools.FindFfmpeg()
            ' 定位不到 ffmpeg 直接失败。
            If ffmpeg.Length = 0 Then
                ' 写明原因。
                errorMsg = "未找到 ffmpeg，无法解码该图片格式"
                ' 返回失败。
                Return False
            End If
            ' 先用 ffprobe 拿宽高（图片的 duration 可能为 0，但宽高一定在）。
            Dim info As MediaInfo = MediaProbe.Probe(path)
            ' 探测失败就无法知道缓冲大小。
            If Not info.Ok Then
                ' 有错误描述就用它，否则给通用提示。
                errorMsg = If(info.ErrorMessage.Length > 0, info.ErrorMessage, "无法读取图片尺寸")
                ' 返回失败。
                Return False
            End If
            ' 记录宽。
            width = info.Width
            ' 记录高。
            height = info.Height
            ' 解码过程中的任何异常都转成失败提示。
            Try
                ' 解码参数：只输出一帧原始 RGB，走 stdio 管道直接读走。
                Dim args As String() = {
                    "-v", "error",
                    "-i", System.IO.Path.GetFullPath(path),
                    "-frames:v", "1",
                    "-f", "rawvideo",
                    "-pix_fmt", "rgb24",
                    "pipe:1"
                }
                ' 启动解码进程（统一启动参数：隐藏窗口 + 重定向）。
                Using p As Process = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, args))
                    ' 原始字节流（不能用 TextReader，否则会被解码成文本）。
                    Dim stream As Stream = p.StandardOutput.BaseStream
                    ' 目标缓冲：宽 × 高 × 3。
                    Dim buf As Byte() = New Byte(width * height * 3 - 1) {}
                    ' 已读字节数。
                    Dim off As Integer = 0
                    ' 循环读满一帧（管道读可能分多次返回）。
                    While off < buf.Length
                        ' 读一段。
                        Dim n As Integer = stream.Read(buf, off, buf.Length - off)
                        ' EOF 说明解码结束。
                        If n <= 0 Then Exit While
                        ' 累加已读字节。
                        off += n
                    End While
                    ' 最多等 15 秒（图片解码很快，不会真的等这么久）。
                    p.WaitForExit(15000)
                    ' 没读满说明解码失败。
                    If off < buf.Length Then
                        ' 带上实际字节数便于排查。
                        errorMsg = "ffmpeg 解码图片失败（只得到 " & off & " 字节）"
                        ' 返回失败。
                        Return False
                    End If
                    ' 把结果交给调用方。
                    rgb = buf
                    ' 成功。
                    Return True
                End Using
            Catch e As Exception
                ' 进程启动失败等异常。
                errorMsg = "ffmpeg 解码图片异常：" & e.Message
                ' 返回失败。
                Return False
            End Try
        End Function

        ''' <summary>把文本写盘（UTF-8 无 BOM），成功返回 True。</summary>
        Public Shared Function SaveText(path As String, text As String) As Boolean
            ' 磁盘满 / 无权限等异常统一返回 False。
            Try
                ' 取目标目录（用户可能直接写“新目录\a.txt”）。
                Dim dir As String = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(path))
                ' 目录不存在就创建（空串表示根目录，不做处理）。
                If Not String.IsNullOrEmpty(dir) Then Directory.CreateDirectory(dir)
                ' UTF-8 无 BOM：Windows 记事本、Linux 编辑器都能正确识别。
                File.WriteAllText(path, text, New UTF8Encoding(False))
                ' 成功。
                Return True
            Catch ex As Exception
                ' 写盘失败。
                Return False
            End Try
        End Function

    End Class

End Namespace
