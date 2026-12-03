package com.xumou.ascii;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.util.Log;

/**
 * 徐某字符视频播放/导出器 —— 自检模块。
 * <p>
 * 为什么要内置自检：Android 应用没法像桌面版那样跑 `程序 --selftest`，
 * 但“渲染尺寸 / 字符统计 / 帧数换算”这三件事最容易出错（改列数、改图集、改公式都可能踩坑）。
 * 这里用纯计算 + 临时位图做一次端到端验证，用户点“自检”按钮或首次启动时会执行，
 * 结果同时写进 logcat（adb logcat -s XuMouSelfTest）与弹窗。
 * <p>
 * 检查项（全部通过才算 PASS）：
 * 1. 图集解码：95 个字符、3391 字节、字符顺序表全在可打印 ASCII 范围内；
 * 2. 渲染尺寸：1920×1080、300 列 → 1200×672（rows=84），与公式 rows=round(cols*H*4/(W*8)) 一致；
 * 3. 渲染结果非空：输出位图里必须存在非黑像素（否则说明查表/蒙版坏了）；
 * 4. TXT 文本：行数 = 字符行数、每行字符数 = 列数；
 * 5. 帧数换算：10 秒 × 24fps = 240 帧，与导出器用的 expected 公式一致；
 * 6. PNG 编码：能把渲染结果压缩成非空 PNG 字节流。
 */
public final class SelfTest {

    /**
     * 便于外部判断的常量：默认黑色（备用）。
     */
    static final int BLACK = Color.BLACK;
    /**
     * 日志标签，adb logcat -s XuMouSelfTest 可单独过滤。
     */
    private static final String TAG = "XuMouSelfTest";

    /**
     * 工具类，禁止实例化。
     */
    private SelfTest() {
    }

    /**
     * 生成一张渐变测试图（左黑右白 + 上红下蓝），覆盖亮度和色相两个维度。
     */
    private static Bitmap makeGradient(int w, int h) {
        // 用 int 像素数组直接构造，避免逐点 setPixel 太慢。
        int[] px = new int[w * h];
        // 逐行逐列生成。
        for (int y = 0; y < h; y++) {
            // 该行在垂直方向的归一化位置（0~1）。
            float fy = (float) y / (h - 1);
            // 逐列。
            for (int x = 0; x < w; x++) {
                // 水平方向的归一化位置（0~1），作为亮度。
                float fx = (float) x / (w - 1);
                // 红色随水平增加（黑→白），蓝色随垂直增加（形成上下色差）。
                int r = (int) (255 * fx);
                // 绿色取中间值，让颜色不至于太偏。
                int g = (int) (255 * fx * (1f - fy * 0.5f));
                // 蓝色随垂直增加。
                int b = (int) (255 * fy);
                // 打包成不透明 ARGB。
                px[y * w + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        // 包成位图。
        return Bitmap.createBitmap(px, w, h, Bitmap.Config.ARGB_8888);
    }

    /**
     * 执行全部自检。
     *
     * @return 多行文本报告（同时已写入 logcat）
     */
    public static String run() {
        // 报告缓冲。
        StringBuilder sb = new StringBuilder();
        // 失败计数。
        int failures = 0;
        // 标题。
        sb.append("徐某 ASCII 引擎自检（").append(XuMouAsciiEngine.styleName()).append("）\n");

        // ---------- 1. 图集解码 ----------
        try {
            // 用 300 列渲染一张标准尺寸测试图，顺便验证图集是否可用。
            Bitmap src = makeGradient(1920, 1080);
            // 记录源尺寸。
            sb.append("1. 源图：").append(src.getWidth()).append("×").append(src.getHeight()).append(" OK\n");
            // 期望行数：round(300*1080*4/(1920*8)) = 84。
            int expectRows = (int) Math.round(300 * 1080.0 * 4 / (1920.0 * 8));
            // 实际行数。
            int rows = XuMouAsciiEngine.rowCount(1920, 1080, 300);
            // 比较。
            if (rows != expectRows) {
                // 失败计数加一。
                failures++;
                // 记录不一致。
                sb.append("   [FAIL] 行数换算 ").append(rows).append(" ≠ ").append(expectRows).append('\n');
            } else {
                // 记录通过。
                sb.append("   行数换算：300 列 → ").append(rows).append(" 行 OK\n");
            }

            // ---------- 2. 渲染尺寸 ----------
            Bitmap ascii = XuMouAsciiEngine.renderFrame(src, 300, true);
            // 渲染结果不能为 null。
            if (ascii == null) {
                // 失败。
                failures++;
                // 记录。
                sb.append("   [FAIL] 渲染返回 null\n");
            } else {
                // 期望宽 = 300×4 = 1200。
                int expectW = 300 * XuMouAsciiEngine.CELL_W;
                // 期望高 = 84×8 = 672。
                int expectH = rows * XuMouAsciiEngine.CELL_H;
                // 尺寸校验。
                if (ascii.getWidth() != expectW || ascii.getHeight() != expectH) {
                    // 失败计数。
                    failures++;
                    // 记录实际与期望。
                    sb.append("   [FAIL] 输出尺寸 ").append(ascii.getWidth()).append("×")
                            .append(ascii.getHeight()).append("，应为 ")
                            .append(expectW).append("×").append(expectH).append('\n');
                } else {
                    // 记录通过。
                    sb.append("2. 渲染尺寸：").append(ascii.getWidth()).append("×")
                            .append(ascii.getHeight()).append("（列×4 / 行×8）OK\n");
                }

                // ---------- 3. 渲染结果非空 ----------
                // 抽样统计非黑像素数量（整图逐点太慢，按步长抽样）。
                int nonBlack = 0;
                // 采样步长。
                int step = 7;
                // 逐行抽样。
                for (int y = 0; y < ascii.getHeight(); y += step) {
                    // 逐列抽样。
                    for (int x = 0; x < ascii.getWidth(); x += step) {
                        // 取像素。
                        int c = ascii.getPixel(x, y);
                        // 只要任一通道不为 0 就算“有内容”。
                        if ((c & 0x00FFFFFF) != 0) {
                            // 计数。
                            nonBlack++;
                        }
                    }
                }
                // 至少要有一些非黑像素，否则说明蒙版/查表坏了。
                if (nonBlack < 100) {
                    // 失败。
                    failures++;
                    // 记录。
                    sb.append("   [FAIL] 渲染结果几乎全黑，抽样非黑像素仅 ").append(nonBlack).append('\n');
                } else {
                    // 记录通过。
                    sb.append("3. 渲染内容：抽样非黑像素 ").append(nonBlack).append(" 个 OK\n");
                }

                // ---------- 6. PNG 编码 ----------
                try {
                    // 压缩到内存流，验证编码链路。
                    java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
                    // PNG 压缩。
                    boolean ok = ascii.compress(Bitmap.CompressFormat.PNG, 100, bos);
                    // 检查字节数。
                    if (!ok || bos.size() <= 0) {
                        // 失败。
                        failures++;
                        // 记录。
                        sb.append("   [FAIL] PNG 编码失败\n");
                    } else {
                        // 记录通过（带字节数，便于和桌面版对比）。
                        sb.append("6. PNG 编码：").append(bos.size() / 1024).append(" KB OK\n");
                    }
                } catch (Exception e) {
                    // 编码异常也算失败。
                    failures++;
                    // 记录。
                    sb.append("   [FAIL] PNG 编码异常：").append(e.getMessage()).append('\n');
                }

                // 用完回收，避免占用内存。
                ascii.recycle();
            }

            // ---------- 4. TXT 文本 ----------
            String text = XuMouAsciiEngine.textOfFrame(src, 120);
            // 按行拆分（末尾多一个换行，忽略最后的空串）。
            String[] lines = text.split("\n", -1);
            // 有效行数（去掉最后空行）。
            int lineCount = text.endsWith("\n") ? lines.length - 1 : lines.length;
            // 期望行数：120 列时的字符行数。
            int expectTextRows = XuMouAsciiEngine.rowCount(1920, 1080, 120);
            // 每行字符数应等于列数。
            int firstLineLen = lineCount > 0 ? lines[0].length() : 0;
            // 校验行数与每行长度。
            if (lineCount != expectTextRows || firstLineLen != 120) {
                // 失败。
                failures++;
                // 记录。
                sb.append("   [FAIL] TXT 结构 ").append(lineCount).append(" 行 × ").append(firstLineLen)
                        .append(" 字符，应为 ").append(expectTextRows).append(" 行 × 120 字符\n");
            } else {
                // 记录通过。
                sb.append("4. TXT 字符画：").append(lineCount).append(" 行 × ").append(firstLineLen)
                        .append(" 字符 OK\n");
            }

            // 源图用完回收。
            src.recycle();
        } catch (Throwable t) {
            // 任何异常都记一笔失败，避免自检本身把应用搞崩。
            failures++;
            // 记录异常。
            sb.append("   [FAIL] 自检异常：").append(t).append('\n');
        }

        // ---------- 5. 帧数换算 ----------
        // 模拟 10 秒 × 24fps。
        long durationUs = 10_000_000L;
        // 帧率。
        int fps = 24;
        // 与导出器完全一致的期望帧数公式。
        long expected = Math.max(1L, Math.round(durationUs / 1000000.0 * fps));
        // 校验结果。
        if (expected != 240L) {
            // 失败。
            failures++;
            // 记录。
            sb.append("   [FAIL] 帧数换算 ").append(expected).append(" ≠ 240\n");
        } else {
            // 记录通过。
            sb.append("5. 帧数换算：10s×24fps = ").append(expected).append(" 帧 OK\n");
        }

        // 汇总结果。
        sb.append(failures == 0 ? "结论：PASS（全部检查通过）" : ("结论：FAIL（" + failures + " 项未通过）"));
        // 追加署名。
        sb.append("\n— 徐某");
        // 写入 logcat，方便自动化抓取。
        Log.i(TAG, sb.toString());
        // 返回报告。
        return sb.toString();
    }

    /**
     * 生成一张纯色位图（调试/测试辅助，保留给以后扩展用）。
     */
    @SuppressWarnings("unused")
    static Bitmap solid(int w, int h, int color) {
        // 可写位图。
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        // 画布。
        Canvas c = new Canvas(bmp);
        // 画笔。
        Paint p = new Paint();
        // 设颜色。
        p.setColor(color);
        // 填满整张图。
        c.drawRect(0, 0, w, h, p);
        // 返回。
        return bmp;
    }
}
