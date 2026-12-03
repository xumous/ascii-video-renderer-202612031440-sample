' 徐某“关于”对话框（VB.NET 版）。
' 职责：显示版本名、功能说明、随包 ffmpeg 路径与署名（SPEC 第 5、8 节要求署名“徐某”）。
' 为什么单独一个文件：关于框在主窗体里只需要一句 ShowDialog，拆出来让主窗体聚焦播放 / 渲染逻辑。
' 用到的知识：Form 的手工布局（Label / Button 绝对定位）、FixedDialog 边框、DialogResult。

Imports System
Imports System.Drawing
Imports System.Windows.Forms

Namespace XuMouAscii.Ui

    ''' <summary>关于对话框：静态内容 + 关闭按钮。</summary>
    Public NotInheritable Class AboutDialog
        Inherits Form

        ''' <summary>构造函数：搭界面并填入版本说明。</summary>
        Public Sub New()
            ' 标题栏文字（署名）。
            Text = "关于 · 徐某 ASCII 视频渲染器"
            ' 对话框固定大小，避免用户把布局拖乱。
            FormBorderStyle = FormBorderStyle.FixedDialog
            ' 不允许最大化。
            MaximizeBox = False
            ' 不允许最小化。
            MinimizeBox = False
            ' 居中显示在父窗口之上。
            StartPosition = FormStartPosition.CenterParent
            ' 客户区尺寸（刚好容纳下方说明文字）。
            ClientSize = New Size(560, 430)
            ' 白底，贴近系统风格。
            BackColor = Color.White
            ' 统一字体（微软雅黑 UI 在 Win10/11 上是标准中文字体）。
            Font = New Font("Microsoft YaHei UI", 9.0F)

            ' 标题标签。
            Dim title As New Label()
            ' 标题文字。
            title.Text = "徐某 ASCII 视频渲染器"
            ' 大号加粗。
            title.Font = New Font("Microsoft YaHei UI", 15.0F, FontStyle.Bold)
            ' 自动宽度。
            title.AutoSize = True
            ' 位置。
            title.Location = New Point(20, 18)
            ' 加入窗体。
            Controls.Add(title)

            ' 副标题：版本号 + 技术栈。
            Dim sub1 As New Label()
            ' 副标题文字。
            sub1.Text = "版本 6.3 · V6 字符视频·跨平台·视频/TXT导出 · VB.NET 8 WinForms"
            ' 深灰色。
            sub1.ForeColor = Color.FromArgb(90, 90, 90)
            ' 自动宽度。
            sub1.AutoSize = True
            ' 位置。
            sub1.Location = New Point(22, 56)
            ' 加入窗体。
            Controls.Add(sub1)

            ' 功能说明：与 SPEC 第 1 节逐条对应。
            Dim detail As New Label()
            ' 说明正文（多行字符串用拼接，保持每行可读）。
            detail.Text = "播放：随包 ffmpeg 解码，逐帧转换为彩色字符画，ffplay 同步输出原声。" & vbCrLf &
                          "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。" & vbCrLf &
                          "显示：字符画按原比例最大程度填满窗口；列数 10~800（默认 300），字符格固定 4×8 像素。" & vbCrLf &
                          "导出图片：当前字符画保存为 PNG/JPEG；导出 TXT：把当前画面存成纯文本字符画。" & vbCrLf &
                          "导出视频：H.264/HEVC、MP4/MKV、帧率/列数/质量三档、NVENC/QSV/AMF 硬件加速" & vbCrLf &
                          "           （不可用时自动回退 libx264/libx265）、保留音频、背景填充。" & vbCrLf &
                          "长视频修复：音频 apad 补静音 + shortest 由视频收尾；逐帧计数 + 时长双重校验，" & vbCrLf &
                          "           截断一律报「导出中断」并删除临时文件；同名输出自动加 _1/_2，绝不覆盖。"
            ' 正文字体。
            detail.Font = New Font("Microsoft YaHei UI", 9.0F)
            ' 位置。
            detail.Location = New Point(22, 90)
            ' 尺寸（固定宽高，文字自动换行）。
            detail.Size = New Size(516, 210)
            ' 加入窗体。
            Controls.Add(detail)

            ' ffmpeg 状态：告诉用户到底用的是哪个 ffmpeg（排查零依赖问题最有用）。
            Dim ffmpeg As String = Media.FfmpegTools.FindFfmpeg()
            ' 状态标签。
            Dim ff As New Label()
            ' 找到就显示路径，找不到给安装提示。
            ff.Text = "ffmpeg：" & If(ffmpeg.Length > 0, ffmpeg, "未找到（请把 ffmpeg 放到程序目录 ffmpeg\ 下）")
            ' 有 ffmpeg 用绿色，没有用砖红色警示。
            ff.ForeColor = If(ffmpeg.Length > 0, Color.FromArgb(30, 120, 60), Color.Firebrick)
            ' 不自动调整尺寸（交给固定 Size 换行）。
            ff.AutoSize = False
            ' 位置。
            ff.Location = New Point(22, 306)
            ' 尺寸。
            ff.Size = New Size(516, 40)
            ' 加入窗体。
            Controls.Add(ff)

            ' 署名行（SPEC 第 8 节要求）。
            Dim author As New Label()
            ' 署名文字。
            author.Text = "作者：徐某 · 本项目为 task6_3 全平台重写版本之一"
            ' 加粗。
            author.Font = New Font("Microsoft YaHei UI", 9.0F, FontStyle.Bold)
            ' 位置。
            author.Location = New Point(22, 344)
            ' 自动宽度。
            author.AutoSize = True
            ' 加入窗体。
            Controls.Add(author)

            ' 关闭按钮。
            Dim ok As New Button()
            ' 按钮文字（带助记符）。
            ok.Text = "关闭(&C)"
            ' 点它返回 OK 并关窗。
            ok.DialogResult = DialogResult.OK
            ' 位置。
            ok.Location = New Point(450, 372)
            ' 尺寸。
            ok.Size = New Size(90, 30)
            ' 加入窗体。
            Controls.Add(ok)
            ' 回车等同点击关闭。
            AcceptButton = ok
            ' ESC 也等同点击关闭。
            CancelButton = ok
        End Sub

    End Class

End Namespace
