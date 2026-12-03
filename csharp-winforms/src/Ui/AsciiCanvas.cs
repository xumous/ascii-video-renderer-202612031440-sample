// 徐某字符画画布控件（自绘面板）。
// 职责：黑底显示当前字符画，等比最大填满窗口，缩放到整数倍时保持字符笔画锐利；空状态给拖入提示。
// 为什么自绘而不用 PictureBox：PictureBox 的 SizeMode 只能四选一，无法同时做到“等比 + 居中 + 最近邻放大”，
// 自己画一行 OnPaint 反而更短、更可控，也顺便避免了每次设置 Image 都触发一次重排。
// 用到的知识：双缓冲（DoubleBuffered）消除闪烁、Graphics 插值模式（NearestNeighbor 保笔画）、
// 文本居中绘制（StringFormat）。

using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace XuMouAscii.Ui
{
    /// <summary>字符画画布：黑底 + 等比居中 + 空状态提示。</summary>
    public sealed class AsciiCanvas : Panel
    {
        // 当前要显示的字符画位图；null 表示空状态。
        private Bitmap? _art;
        // 空状态提示文字。
        public string HintText { get; set; } = "把视频或图片拖到这里，或点击左侧“打开视频”";

        /// <summary>构造函数：打开双缓冲与重绘策略，避免窗口缩放时闪烁。</summary>
        public AsciiCanvas()
        {
            // 双缓冲：所有绘制先在内存位图上完成再一次性贴到屏幕。
            DoubleBuffered = true;
            // 尺寸变化触发重绘（否则拉大窗口会留下旧画面）。
            ResizeRedraw = true;
            // 黑底：字符画本来就是黑底，控件背景也设黑，视觉更统一。
            BackColor = Color.Black;
            // 让画布能被键盘/拖放操作（拖放要在窗体上启用，这里只是允许焦点）。
            TabStop = false;
        }

        /// <summary>设置要显示的字符画；传 null 回到空状态。旧位图由调用方负责 Dispose。</summary>
        public void SetArt(Bitmap? art)
        {
            _art = art;                                                // 记录新位图
            Invalidate();                                              // 请求重绘
        }

        /// <summary>重绘逻辑：黑底 → 有图则等比居中绘制，无图则画提示文字。</summary>
        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);                                           // 先让基类处理背景
            Graphics g = e.Graphics;                                   // 绘图对象
            // 再刷一遍纯黑，确保任何遗留像素都被清掉。
            g.Clear(Color.Black);
            Bitmap? art = _art;                                        // 本地快照，避免绘制中途被改
            if (art == null || art.Width <= 0 || art.Height <= 0)
            {
                // 空状态：居中的灰色提示文字。
                using var brush = new SolidBrush(Color.FromArgb(150, 150, 150)); // 灰色
                using var fmt = new StringFormat
                {
                    Alignment = StringAlignment.Center,                // 水平居中
                    LineAlignment = StringAlignment.Center,            // 垂直居中
                };
                g.DrawString(HintText, Font, brush, ClientRectangle, fmt); // 画提示
                return;                                                // 结束
            }
            // 计算等比缩放：取宽/高两个方向的较小比例，保证完整显示且不变形。
            double scale = Math.Min(ClientSize.Width / (double)art.Width,
                                    ClientSize.Height / (double)art.Height);
            if (scale <= 0) return;                                    // 窗口被压到 0 时直接跳过
            // 目标尺寸（至少 1 像素）。
            int w = Math.Max(1, (int)Math.Round(art.Width * scale));
            int h = Math.Max(1, (int)Math.Round(art.Height * scale));
            // 居中偏移：多余空间平均分到两侧。
            int x = (ClientSize.Width - w) / 2;
            int y = (ClientSize.Height - h) / 2;
            // 最近邻插值：字符蒙版是 4×8 的硬边像素，用双线性会被糊成灰边。
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            // 像素对齐到半像素，避免放大后行列错位一像素。
            g.PixelOffsetMode = PixelOffsetMode.Half;
            // 关闭平滑，保持笔画锐利。
            g.SmoothingMode = SmoothingMode.None;
            // 一次绘制完成（源矩形 = 整幅图，目标矩形 = 等比居中区域）。
            g.DrawImage(art, new Rectangle(x, y, w, h),
                        new Rectangle(0, 0, art.Width, art.Height), GraphicsUnit.Pixel);
        }
    }
}
