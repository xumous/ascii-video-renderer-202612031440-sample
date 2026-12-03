' 徐某命令行自检（--selftest，VB.NET 版）。
' 目的：用一条命令验证“渲染引擎 + 文本导出 + ffmpeg 探测 + 长视频截断修复 + 同名不覆盖”五件事，
' 方便 CI 或人工在目标机器上零依赖验收（SPEC 第 7 节）。
' 自检内容：
'   1. 行数换算公式校验（1920×1080 / 300 列应为 84 行）；
'   2. 生成渐变测试图，渲染成 PNG，校验输出尺寸 = 列数×4 × 行数×8、内容非空、颜色丰富；
'   3. 同一张图导出 TXT，校验列数 / 行数与非空；
'   4. 错误路径：不存在的文件必须被判定为失败（不允许“静默成功”）；
'   5. 用 ffmpeg lavfi 造一个“4 秒视频 + 1 秒音频”的源，导出字符视频后断言产物约 4 秒
'      —— 这正是原版 bug 的表现（旧代码会被 1 秒音轨截断成 1 秒）；
'   6. 同名再导出一次，断言自动生成 _1 且旧文件仍在（绝不覆盖）。
' 用到的知识：lavfi 虚拟输入（testsrc / sine）不落盘造测试素材、ffprobe 时长校验、
' 位图 LockBits 抽样统计像素、进程退出码作为自动化判据。

Imports System
Imports System.Collections.Generic
Imports System.Drawing
Imports System.Drawing.Drawing2D
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Runtime.InteropServices
Imports System.Threading
Imports XuMouAscii.Engine
Imports XuMouAscii.Export
Imports XuMouAscii.Media

Namespace XuMouAscii

    ''' <summary>自检执行器：所有步骤顺序执行，任一步失败最终退出码为 1。</summary>
    Friend Module SelfTest

        ' 失败计数：0 表示全部通过（VB 模块字段天然是共享的）。
        Private _failed As Integer = 0

        ''' <summary>跑完整套自检，返回进程退出码（0 成功 / 1 失败）。</summary>
        Public Function Run() As Integer
            ' 重置失败计数。
            _failed = 0
            ' 打印标题。
            Console.WriteLine("=== 徐某 ASCII 视频渲染器 · 自检开始 ===")
            ' 临时工作目录：自检产生的文件都放这里，结束时整体删除。
            Dim work As String = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "xu-selftest-" & Guid.NewGuid().ToString("N").Substring(0, 8))
            ' 创建工作目录。
            Directory.CreateDirectory(work)
            ' 打印工作目录（失败时用户能拿到现场）。
            Console.WriteLine("工作目录：" & work)
            ' 各步骤包在 Try 里，异常也算失败。
            Try
                ' 0) 引擎自检：能构造单例即说明 3391 字节图集解码正确。
                Dim engine As XuMouAsciiEngine = XuMouAsciiEngine.Instance
                ' 行数换算：1920×1080 / 300 列 → 300*1080*4/(1920*8) = 84.375 → 84。
                Check(engine.RowCount(1920, 1080, 300) = 84,
                      $"行数换算 1920×1080/300列 应为 84，实际 {engine.RowCount(1920, 1080, 300)}")

                ' 1) 生成渐变测试图。
                Dim gradient As String = System.IO.Path.Combine(work, "gradient.png")
                ' 画一张 640×360 渐变图。
                MakeGradient(gradient, 640, 360)
                ' 校验文件真的生成且非空。
                Check(File.Exists(gradient) AndAlso New FileInfo(gradient).Length > 1000, "渐变测试图已生成且非空")

                ' 2) 渲染成字符画 PNG 并校验尺寸 / 内容。
                TestRender(engine, gradient, work)
                ' 3) 导出 TXT 并校验行列。
                TestText(engine, gradient, work)
                ' 4) 错误路径。
                TestErrors(work)
                ' 5) ffmpeg 与长视频修复。
                TestExportLongVideo(work)
            Catch e As Exception
                ' 未预料的异常也要算失败，并打印堆栈方便定位。
                Check(False, "自检过程抛出异常：" & e.ToString())
            Finally
                ' 全部通过就清理临时目录；失败时保留现场，方便用户把文件发回来分析。
                If _failed = 0 Then
                    ' 递归删除（ffmpeg 可能还没释放句柄，内部会重试）。
                    TryDeleteDir(work)
                Else
                    ' 保留现场并告知路径。
                    Console.WriteLine("自检失败，现场保留在：" & work)
                End If
            End Try
            ' 打印最终结论。
            If _failed = 0 Then
                ' 通过。
                Console.WriteLine("=== 自检通过（0 项失败）===")
                ' 成功退出码。
                Return 0
            End If
            ' 失败汇总。
            Console.WriteLine($"=== 自检失败（{_failed} 项）===")
            ' 失败退出码。
            Return 1
        End Function

        ''' <summary>断言辅助：条件成立打印 PASS，否则打印 FAIL 并累加失败计数。</summary>
        Private Sub Check(ok As Boolean, message As String)
            ' 成立的项只打印 PASS。
            If ok Then
                ' 通过。
                Console.WriteLine("[PASS] " & message)
            Else
                ' 失败计数 +1。
                _failed += 1
                ' 失败详情。
                Console.WriteLine("[FAIL] " & message)
            End If
        End Sub

        ''' <summary>
        ''' 删除自检临时目录：刚导出完时 ffmpeg / ffprobe 可能还持有文件句柄，
        ''' 直接删会失败，所以最多重试 3 次（每次间隔 400ms），仍失败只提示、不影响结论。
        ''' </summary>
        Private Sub TryDeleteDir(dir As String)
            ' 最多三次。
            For i As Integer = 0 To 2
                ' 删除过程中的异常靠重试消化。
                Try
                    ' 递归删除。
                    Directory.Delete(dir, True)
                    ' 成功即返回。
                    Return
                Catch ex As Exception
                    ' 等子进程彻底释放句柄。
                    Thread.Sleep(400)
                End Try
            Next
            ' 三次都失败：提示用户手动清理（不影响自检结论）。
            Console.WriteLine("提示：临时目录未能立即清理（可手动删除）：" & dir)
        End Sub

        ''' <summary>画一张对角线渐变图（左黑右亮、上暗下亮），保证每个字符格亮度都不同。</summary>
        Private Sub MakeGradient(path As String, width As Integer, height As Integer)
            ' 24bpp 位图，避免 alpha 干扰。
            Using bmp As New Bitmap(width, height, PixelFormat.Format24bppRgb)
                ' 取画布。
                Using g As Graphics = Graphics.FromImage(bmp)
                    ' 线性渐变画刷：从左下角黑色到右上角暖白，覆盖足够多的亮度区间。
                    Using brush As New LinearGradientBrush(New Rectangle(0, 0, width, height),
                                                           Color.FromArgb(0, 0, 0), Color.FromArgb(255, 240, 200),
                                                           LinearGradientMode.ForwardDiagonal)
                        ' 填满整幅。
                        g.FillRectangle(brush, 0, 0, width, height)
                    End Using
                    ' 再叠一块彩色矩形，保证不是纯灰度（能测出彩色字符画）。
                    Using brush2 As New LinearGradientBrush(New Rectangle(0, 0, width, height \ 2),
                                                            Color.FromArgb(0, 120, 255), Color.FromArgb(255, 40, 0),
                                                            LinearGradientMode.Horizontal)
                        ' 上半部分压彩色。
                        g.FillRectangle(brush2, 0, 0, width, height \ 2)
                    End Using
                End Using
                ' 存成 PNG。
                bmp.Save(path, ImageFormat.Png)
            End Using
        End Sub

        ''' <summary>渲染测试：读图 → 渲染 → 校验尺寸 / 非空 / 黑底开关差异。</summary>
        Private Sub TestRender(engine As XuMouAsciiEngine, image As String, work As String)
            ' 读图片所需的输出参数。
            Dim rgb As Byte() = Nothing
            ' 宽。
            Dim w As Integer = 0
            ' 高。
            Dim h As Integer = 0
            ' 错误描述。
            Dim err As String = String.Empty
            ' 读图。
            Dim loaded As Boolean = ImageLoader.LoadRgb(image, rgb, w, h, err)
            ' 读图失败就没法继续。
            Check(loaded, "读取渐变图成功（原因：" & err & "）")
            ' 失败直接返回。
            If Not loaded Then Return
            ' 用 120 列渲染，验证尺寸公式。
            Dim cols As Integer = 120
            ' 渲染（ByRef 带出行数）。
            Dim rows As Integer = 0
            ' 渲染结果。
            Dim art As Bitmap = engine.RenderFrame(rgb, w, h, cols, True, rows)
            ' 结果非空。
            Check(art IsNot Nothing, "渲染结果非空")
            ' 空结果没法继续。
            If art Is Nothing Then Return
            ' 后面所有校验都要保证位图被释放。
            Try
                ' 期望宽 = 列数 × 4。
                Dim wantW As Integer = cols * XuMouAsciiEngine.CellW
                ' 期望高 = 行数 × 8。
                Dim wantH As Integer = rows * XuMouAsciiEngine.CellH
                ' 尺寸必须完全一致。
                Check(art.Width = wantW AndAlso art.Height = wantH,
                      $"渲染尺寸正确（期望 {wantW}×{wantH}，实际 {art.Width}×{art.Height}）")
                ' 非黑像素数（内容非空的证据）。
                Dim nonBlack As Integer = 0
                ' 不同颜色集合（渐变没被抹平的证据）。
                Dim colors As New HashSet(Of Integer)
                ' 锁定整幅位图只读。
                Dim bd As BitmapData = art.LockBits(New Rectangle(0, 0, art.Width, art.Height),
                                                    ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb)
                ' 必须解锁。
                Try
                    ' 单行缓冲（32bpp：每像素 4 字节）。
                    Dim row As Byte() = New Byte(art.Width * 4 - 1) {}
                    ' 每 3 行抽样一次（够用且快）。
                    For y As Integer = 0 To art.Height - 1 Step 3
                        ' 拷一行到托管数组。
                        Marshal.Copy(IntPtr.Add(bd.Scan0, y * bd.Stride), row, 0, row.Length)
                        ' 每 3 列抽样。
                        For x As Integer = 0 To art.Width - 1 Step 3
                            ' 取 BGR（32bpp 的字节顺序）。
                            Dim bb As Integer = row(x * 4)
                            ' 取 G。
                            Dim gg As Integer = row(x * 4 + 1)
                            ' 取 R。
                            Dim rr As Integer = row(x * 4 + 2)
                            ' 亮度阈值判非黑。
                            If rr + gg + bb > 12 Then nonBlack += 1
                            ' 记录颜色（打包成 24 位整数）。
                            colors.Add((rr << 16) Or (gg << 8) Or bb)
                        Next
                    Next
                Finally
                    ' 解锁位图。
                    art.UnlockBits(bd)
                End Try
                ' 内容非空。
                Check(nonBlack > 50, $"渲染结果有内容（非黑抽样像素 {nonBlack}，期望 >50）")
                ' 颜色丰富。
                Check(colors.Count > 20, $"渲染结果颜色丰富（{colors.Count} 种，期望 >20）")
                ' 保存一份 PNG，验证落盘路径也通。
                Dim png As String = System.IO.Path.Combine(work, "render.png")
                ' 保存并校验大小。
                Check(XuMouAsciiEngine.SaveBitmap(art, png) AndAlso New FileInfo(png).Length > 1000, "保存渲染 PNG 成功")
                ' 关掉背景填充：应该出现大量纯黑像素（只留彩色笔画）。
                Dim noFillRows As Integer = 0
                ' 不填充背景再渲染一张。
                Dim noFill As Bitmap = engine.RenderFrame(rgb, w, h, cols, False, noFillRows)
                ' 对比黑像素数。
                If noFill Is Nothing Then
                    ' 渲染失败也要算一次失败。
                    Check(False, "关闭背景填充后渲染失败")
                Else
                    ' 比较并释放。
                    Try
                        ' 关掉填充后黑像素必须明显变多。
                        Check(CountBlack(noFill) > CountBlack(art), "关闭背景填充后黑色像素明显增多")
                    Finally
                        ' 释放临时位图。
                        noFill.Dispose()
                    End Try
                End If
            Finally
                ' 释放主位图。
                art.Dispose()
            End Try
        End Sub

        ''' <summary>统计位图里近乎纯黑的像素数（用于验证背景填充开关）。</summary>
        Private Function CountBlack(bmp As Bitmap) As Integer
            ' 计数。
            Dim count As Integer = 0
            ' 锁定只读。
            Dim bd As BitmapData = bmp.LockBits(New Rectangle(0, 0, bmp.Width, bmp.Height),
                                                ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb)
            ' 必须解锁。
            Try
                ' 单行缓冲。
                Dim row As Byte() = New Byte(bmp.Width * 4 - 1) {}
                ' 隔行抽样。
                For y As Integer = 0 To bmp.Height - 1 Step 2
                    ' 拷一行。
                    Marshal.Copy(IntPtr.Add(bd.Scan0, y * bd.Stride), row, 0, row.Length)
                    ' 隔列抽样。
                    For x As Integer = 0 To bmp.Width - 1 Step 2
                        ' 三通道都接近 0 才算黑。
                        If row(x * 4) < 6 AndAlso row(x * 4 + 1) < 6 AndAlso row(x * 4 + 2) < 6 Then count += 1
                    Next
                Next
            Finally
                ' 解锁。
                bmp.UnlockBits(bd)
            End Try
            ' 返回黑像素数。
            Return count
        End Function

        ''' <summary>TXT 测试：行数 / 列数必须与渲染一致，且内容非空。</summary>
        Private Sub TestText(engine As XuMouAsciiEngine, image As String, work As String)
            ' 读图所需的输出参数。
            Dim rgb As Byte() = Nothing
            ' 宽。
            Dim w As Integer = 0
            ' 高。
            Dim h As Integer = 0
            ' 错误描述（这里不关心）。
            Dim err As String = String.Empty
            ' 读图。
            Dim loaded As Boolean = ImageLoader.LoadRgb(image, rgb, w, h, err)
            ' 读不到就没法继续。
            If Not loaded Then
                ' 记一次失败。
                Check(False, "TXT 测试读图成功")
                ' 返回。
                Return
            End If
            ' 用 80 列做文本测试。
            Dim cols As Integer = 80
            ' 期望行数。
            Dim rows As Integer = engine.RowCount(w, h, cols)
            ' 生成文本字符画。
            Dim text As String = engine.TextArt(rgb, w, h, cols)
            ' 文本非空。
            Check(text.Length > 0, "文本字符画非空")
            ' 拆行（末尾换行会产生一个空项）。
            Dim lines As String() = text.Split(ControlChars.Lf)
            ' 行列数正确（行数允许末尾多一个空项）。
            Check(lines.Length >= rows AndAlso lines(0).Length = cols,
                  $"文本行列数正确（行 {lines.Length - 1}/{rows}，首行列数 {lines(0).Length}/{cols}）")
            ' 落盘路径。
            Dim txt As String = System.IO.Path.Combine(work, "render.txt")
            ' 写盘并校验大小。
            Check(ImageLoader.SaveText(txt, text) AndAlso New FileInfo(txt).Length > 100, "保存 TXT 成功")
            ' 打印首行前 40 个字符，便于人工确认字形。
            Console.WriteLine("  文本字符画前两行：" & lines(0).Substring(0, Math.Min(40, lines(0).Length)))
        End Sub

        ''' <summary>错误路径测试：不存在的文件必须被判失败（避免“静默成功”）。</summary>
        Private Sub TestErrors(work As String)
            ' 读图所需的输出参数。
            Dim rgb As Byte() = Nothing
            ' 宽。
            Dim w As Integer = 0
            ' 高。
            Dim h As Integer = 0
            ' 错误描述。
            Dim err As String = String.Empty
            ' 读不存在的图片。
            Dim ok As Boolean = ImageLoader.LoadRgb(System.IO.Path.Combine(work, "nope.png"), rgb, w, h, err)
            ' 必须失败且给出原因。
            Check(Not ok AndAlso err.Length > 0, "读取不存在的图片正确失败并给出原因")
            ' 探测不存在的视频。
            Dim info As MediaInfo = MediaProbe.Probe(System.IO.Path.Combine(work, "nope.mp4"))
            ' 必须判失败。
            Check(Not info.Ok, "探测不存在的视频正确失败")
            ' 导出不存在的视频应抛异常。
            Try
                ' 构造最小参数（指向不存在的文件）。
                Dim cfg As New ExportConfig()
                ' 输入路径不存在。
                cfg.InputPath = System.IO.Path.Combine(work, "nope.mp4")
                ' 输出路径随便给。
                cfg.OutputPath = System.IO.Path.Combine(work, "nope_out.mp4")
                ' 调用导出（应当抛异常）。
                VideoExporter.Export(cfg, Nothing, System.Threading.CancellationToken.None)
                ' 走到这里说明它静默返回了，属于失败。
                Check(False, "导出不存在的视频应抛出异常（但它静默返回了）")
            Catch ex As ExportFailedException
                ' 抛了正确的异常。
                Check(True, "导出不存在的视频正确抛出 ExportFailedException")
            End Try
        End Sub

        ''' <summary>
        ''' 长视频修复测试：造“4 秒视频 + 1 秒音频”，导出后必须约 4 秒；
        ''' 同名再导出必须生成 _1，且旧文件不被覆盖。
        ''' </summary>
        Private Sub TestExportLongVideo(work As String)
            ' 定位 ffmpeg。
            Dim ffmpeg As String = FfmpegTools.FindFfmpeg()
            ' 自检必须能用到随包 ffmpeg。
            Check(ffmpeg.Length > 0, "已找到 ffmpeg（自检需要随包 ffmpeg/ffmpeg.exe）")
            ' 找不到就跳过后续（已经记一次失败）。
            If ffmpeg.Length = 0 Then Return
            ' 源视频路径。
            Dim src As String = System.IO.Path.Combine(work, "src4s.mp4")
            ' 生成参数：视频 4 秒、音频只有 1 秒 —— 正是会触发原版截断 bug 的素材。
            Dim genArgs As String() = {
                "-hide_banner", "-v", "error", "-y",
                "-f", "lavfi", "-i", "testsrc=size=320x240:rate=25:duration=4",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                "-map", "0:v", "-map", "1:a",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "96k",
                src
            }
            ' 生成测试素材（最多等 2 分钟）。
            Dim r = FfmpegTools.Run(ffmpeg, genArgs, 120000)
            ' 素材必须真的生成。
            Check(File.Exists(src) AndAlso New FileInfo(src).Length > 1000,
                  "已生成 4 秒测试视频（错误：" & r.StdErr.Trim() & "）")
            ' 没生成就没法继续。
            If Not File.Exists(src) Then Return
            ' 校验素材：视频约 4 秒、有音轨。
            Dim srcInfo As MediaInfo = MediaProbe.Probe(src)
            ' 素材信息正确。
            Check(srcInfo.Ok AndAlso srcInfo.Duration > 3.5 AndAlso srcInfo.HasAudio, $"测试素材正确：{srcInfo.Summary}")
            ' 导出目标路径。
            Dim outPath As String = System.IO.Path.Combine(work, "ascii4s.mp4")
            ' 导出参数：列数 40 足够小、fps 10 让自检快（4 秒 = 40 帧）。
            Dim cfg As New ExportConfig()
            ' 输入。
            cfg.InputPath = src
            ' 输出。
            cfg.OutputPath = outPath
            ' 列数。
            cfg.Columns = 40
            ' 帧率。
            cfg.Fps = 10
            ' 自检不依赖显卡，强制 CPU 编码器。
            cfg.EncoderPreference = "cpu"
            ' H.264。
            cfg.Hevc = False
            ' 最低质量档（体积小、编码快）。
            cfg.Quality = 2
            ' 背景填充。
            cfg.FillBackground = True
            ' MP4 封装。
            cfg.Matroska = False
            ' 保留音频（这正是复现 bug 的关键）。
            cfg.IncludeAudio = True
            ' 第一次导出结果。
            Dim first As ExportResult = Nothing
            ' 导出失败就没法继续断言。
            Try
                ' 执行导出（命令行式无进度回调）。
                first = VideoExporter.Export(cfg, Nothing, System.Threading.CancellationToken.None)
            Catch ex As Exception
                ' 记失败并返回。
                Check(False, "导出字符视频失败：" & ex.Message)
                ' 结束。
                Return
            End Try
            ' 产物文件必须存在。
            Check(File.Exists(first.TargetPath), "导出结果文件存在")
            ' 打印结果概要。
            Console.WriteLine($"  导出完成：{first.TargetPath}（{first.Frames} 帧，编码器 {first.Encoder}）")
            ' —— 关键断言：时长必须约 4 秒（修复前会被 1 秒音轨砍成 1 秒）——
            Dim produced As MediaInfo = MediaProbe.Probe(first.TargetPath)
            ' 允许 3.9~4.4 秒（容器对齐 / 首尾帧取整会带来几十毫秒误差）。
            Check(produced.Duration >= 3.9 AndAlso produced.Duration <= 4.4,
                  $"截断修复验证通过：产物时长 {produced.Duration:0.00}s（应约 4.00s）")
            ' —— 同名再导出：必须生成 _1，且旧文件仍在 ——
            Dim second As ExportResult = Nothing
            ' 第二次导出失败只记失败，不中断。
            Try
                ' 同一份 cfg，同名的输出路径。
                second = VideoExporter.Export(cfg, Nothing, System.Threading.CancellationToken.None)
            Catch ex As Exception
                ' 记失败。
                Check(False, "同名再次导出失败：" & ex.Message)
            End Try
            ' 第二次成功才做覆盖相关的断言。
            If second IsNot Nothing Then
                ' 原文件必须还在。
                Check(File.Exists(first.TargetPath), "同名再导出后原文件仍存在")
                ' 新旧路径必须不同。
                Check(Not String.Equals(first.TargetPath, second.TargetPath, StringComparison.OrdinalIgnoreCase),
                      "同名再导出生成了新文件（不是覆盖旧文件）")
                ' 新文件名必须带 _1 后缀。
                Check(second.TargetPath.EndsWith("_1.mp4", StringComparison.OrdinalIgnoreCase),
                      "同名再导出的文件名带 _1 后缀（实际：" & System.IO.Path.GetFileName(second.TargetPath) & "）")
            End If
        End Sub

    End Module

End Namespace
