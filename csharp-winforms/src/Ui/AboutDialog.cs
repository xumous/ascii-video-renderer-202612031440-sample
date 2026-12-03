// 徐某“关于”对话框。
// 职责：显示版本名、功能说明、随包 ffmpeg 路径与署名（SPEC 第 5、8 节要求署名“徐某”）。
// 为什么单独一个文件：关于框在主窗体里只需要一句 ShowDialog，拆出来让主窗体代码聚焦于播放/渲染逻辑。
// 用到的知识：Form 的手工布局（Label/Button 绝对定位）、DockStyle、Modal 对话框的 DialogResult。

using System;
using System.Drawing;
using System.Windows.Forms;
using XuMouAscii.Media;

namespace XuMouAscii.Ui
{
    /// <summary>关于对话框：静态内容 + 关闭按钮。</summary>
    public sealed class AboutDialog : Form
    {
        /// <summary>构造函数：搭界面并填入版本说明。</summary>
        public AboutDialog()
        {
            // 标题栏文字（署名）。
            Text = "关于 · 徐某 ASCII 视频渲染器";
            // 对话框固定大小，避免用户把布局拖乱。
            FormBorderStyle = FormBorderStyle.FixedDialog;
            // 不允许最大化/最小化。
            MaximizeBox = false;
            MinimizeBox = false;
            // 居中显示在父窗口之上。
            StartPosition = FormStartPosition.CenterParent;
            // 客户区尺寸（大致能完整容纳下方说明文字）。
            ClientSize = new Size(560, 430);
            // 白底，贴近系统风格。
            BackColor = Color.White;

            // 标题：版本名。
            var title = new Label
            {
                Text = "徐某 ASCII 视频渲染器",
                Font = new Font("Microsoft YaHei UI", 15f, FontStyle.Bold),
                AutoSize = true,
                Location = new Point(20, 18),
            };
            Controls.Add(title);

            // 副标题：版本号 + 技术栈。
            var sub = new Label
            {
                Text = "版本 6.3 · V6 字符视频·跨平台·视频/TXT导出 · C# .NET 8 WinForms",
                ForeColor = Color.FromArgb(90, 90, 90),
                AutoSize = true,
                Location = new Point(22, 56),
            };
            Controls.Add(sub);

            // 功能说明：与 SPEC 第 1 节一一对应。
            var detail = new Label
            {
                Text =
                    "播放：随包 ffmpeg 解码，逐帧转换为彩色字符画，ffplay 同步输出原声。\r\n" +
                    "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\r\n" +
                    "显示：字符画按原比例最大程度填满窗口；列数 10~800（默认 300），字符格固定 4×8 像素。\r\n" +
                    "导出图片：当前字符画保存为 PNG/JPEG；导出 TXT：把当前画面存成纯文本字符画。\r\n" +
                    "导出视频：H.264/HEVC、MP4/MKV、帧率/列数/质量三档、NVENC/QSV/AMF 硬件加速\r\n" +
                    "           （不可用时自动回退 libx264/libx265）、保留音频、背景填充。\r\n" +
                    "长视频修复：音频 apad 补静音 + shortest 由视频收尾；逐帧计数 + 时长双重校验，\r\n" +
                    "           截断一律报“导出中断”并删除临时文件；同名输出自动加 _1/_2，绝不覆盖。",
                Font = new Font("Microsoft YaHei UI", 9f),
                Location = new Point(22, 90),
                Size = new Size(516, 210),
            };
            Controls.Add(detail);

            // ffmpeg 状态：告诉用户到底用的是哪个 ffmpeg（排查零依赖问题最有用）。
            string ffmpeg = FfmpegTools.FindFfmpeg();
            var ff = new Label
            {
                Text = "ffmpeg：" + (ffmpeg.Length > 0 ? ffmpeg : "未找到（请把 ffmpeg 放到程序目录 ffmpeg\\ 下）"),
                ForeColor = ffmpeg.Length > 0 ? Color.FromArgb(30, 120, 60) : Color.Firebrick,
                AutoSize = false,
                Location = new Point(22, 306),
                Size = new Size(516, 40),
            };
            Controls.Add(ff);

            // 署名行。
            var author = new Label
            {
                Text = "作者：徐某 · 本项目为 task6_3 全平台重写版本之一",
                Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold),
                Location = new Point(22, 344),
                AutoSize = true,
            };
            Controls.Add(author);

            // 关闭按钮。
            var ok = new Button
            {
                Text = "关闭(&C)",
                DialogResult = DialogResult.OK,
                Location = new Point(450, 372),
                Size = new Size(90, 30),
            };
            Controls.Add(ok);                                          // 加入窗体
            // 回车/ESC 都等同点击关闭。
            AcceptButton = ok;
            CancelButton = ok;
        }
    }
}
