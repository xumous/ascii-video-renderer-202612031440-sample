package com.xumou.ascii;

import android.content.Context;
import android.graphics.Bitmap;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.net.Uri;
import android.util.Log;

import java.io.IOException;
import java.nio.ByteBuffer;

/**
 * 徐某字符视频播放/导出器 —— 视频逐帧解码器（MediaExtractor + MediaCodec）。
 * <p>
 * 知识点：
 * 1. MediaExtractor 负责“解封装”：把 MP4/MKV 里的视频轨样本按时间顺序读出来（压缩数据）。
 * 2. MediaCodec 负责“解码”：把 H.264/H.265 压缩帧解成 YUV 图像。这里用 ByteBuffer 输出模式
 * （而不是 Surface 模式），因为我们要拿到像素自己转 ASCII；用 ImageReader/Surface 反而更绕。
 * 3. YUV→RGB 用定点整数运算 + 预生成的查找表，一帧 1200×676 只需十几毫秒；用浮点会慢一倍。
 * BT.601 / BT.709 两套系数按解码器给的 color-standard 选，颜色才不会偏。
 * 4. 旋转：手机拍的视频常带 90°/270° 旋转元数据，解码出来的图是“横”的，必须自己转正，
 * 否则字符画的行列比会算错。
 * 5. 复用缓冲：逐帧 new Bitmap 会在长视频里制造大量 GC 抖动，这里复用 int[] 与 Bitmap，
 * 只在尺寸变化时重建。
 */
public final class VideoFrameReader {

    /**
     * 日志标签，过滤日志时用 adb logcat -s XuMouFrame。
     */
    private static final String TAG = "XuMouFrame";
    /**
     * 编解码超时时间（微秒）：10ms 足够，太长会让取消/暂停响应变慢。
     */
    private static final long TIMEOUT_US = 10000L;
    /**
     * 亮度表：1.164×(Y-16)×1024，下标 = 原始 Y。
     */
    private static final int[] TAB_Y = new int[256];
    /**
     * BT.601 红通道：1.596×(V-128)×1024。
     */
    private static final int[] TAB_RV_601 = new int[256];
    /**
     * BT.601 绿通道 U 项：-0.391×(U-128)×1024。
     */
    private static final int[] TAB_GU_601 = new int[256];
    /**
     * BT.601 绿通道 V 项：-0.813×(V-128)×1024。
     */
    private static final int[] TAB_GV_601 = new int[256];
    /**
     * BT.601 蓝通道：2.018×(U-128)×1024。
     */
    private static final int[] TAB_BU_601 = new int[256];
    /**
     * BT.709 红通道：1.793×(V-128)×1024。
     */
    private static final int[] TAB_RV_709 = new int[256];
    /**
     * BT.709 绿通道 U 项：-0.213×(U-128)×1024。
     */
    private static final int[] TAB_GU_709 = new int[256];
    /**
     * BT.709 绿通道 V 项：-0.534×(V-128)×1024。
     */
    private static final int[] TAB_GV_709 = new int[256];
    /**
     * BT.709 蓝通道：2.115×(U-128)×1024。
     */
    private static final int[] TAB_BU_709 = new int[256];

    // 静态初始化：一次性把所有查找表算好，运行时只做整数加法与移位。
    static {
        // 逐项填表。
        for (int i = 0; i < 256; i++) {
            // 亮度项：标准公式 1.164×(Y-16)，乘 1024 转定点。
            TAB_Y[i] = (int) Math.round(1.164 * (i - 16) * 1024.0);
            // 色度偏移量（U/V 都是减去 128 后使用）。
            int c = i - 128;
            // BT.601 各通道色度项。
            TAB_RV_601[i] = (int) Math.round(1.596 * c * 1024.0);
            // 绿色 U 项（负系数）。
            TAB_GU_601[i] = (int) Math.round(-0.391 * c * 1024.0);
            // 绿色 V 项（负系数）。
            TAB_GV_601[i] = (int) Math.round(-0.813 * c * 1024.0);
            // 蓝色 U 项。
            TAB_BU_601[i] = (int) Math.round(2.018 * c * 1024.0);
            // BT.709 各通道色度项。
            TAB_RV_709[i] = (int) Math.round(1.793 * c * 1024.0);
            // 绿色 U 项。
            TAB_GU_709[i] = (int) Math.round(-0.213 * c * 1024.0);
            // 绿色 V 项。
            TAB_GV_709[i] = (int) Math.round(-0.534 * c * 1024.0);
            // 蓝色 U 项。
            TAB_BU_709[i] = (int) Math.round(2.115 * c * 1024.0);
        }
    }

    /**
     * 上下文（打开 content:// 需要 ContentResolver）。
     */
    private final Context context;
    /**
     * 媒体地址，重启解码（循环播放）时要用。
     */
    private final Uri uri;
    /**
     * 容器里读到的旋转角（0/90/180/270）。
     */
    private final int rotation;
    /**
     * 编码宽（旋转前）。
     */
    private final int codedWidth;
    /**
     * 编码高（旋转前）。
     */
    private final int codedHeight;
    /**
     * 解封装器：按时间顺序吐压缩样本。
     */
    private MediaExtractor extractor;
    /**
     * 解码器。
     */
    private MediaCodec codec;
    /**
     * 视频轨下标。
     */
    private int trackIndex = -1;
    /**
     * 是否已经把输入喂到结尾（解码器收到了 EOS）。
     */
    private boolean inputDone;
    /**
     * 是否已经解出结尾（解码器回了 EOS 输出）。
     */
    private boolean outputDone;
    /**
     * 当前帧时间戳（微秒）。
     */
    private long ptsUs;
    /**
     * 当前帧位图（复用，尺寸 = 显示宽×显示高）。
     */
    private Bitmap frameBitmap;
    /**
     * YUV 转换用的像素缓冲（复用）。
     */
    private int[] pixelBuffer;
    /**
     * 旋转用的像素缓冲（复用，只有旋转角非 0 时才用）。
     */
    private int[] rotateBuffer;
    /**
     * 是否使用 BT.709 系数（4K/HD 视频常见；默认按 BT.601 处理）。
     */
    private boolean bt709;

    // ------------------------------------------------------------------
    // YUV → RGB 定点查找表（10 位小数，>>10 相当于除以 1024）。
    // 知识点：4:2:0 视频是“有限范围”YUV（Y 16~235，UV 16~240），
    // 所以先减 16/128 再乘系数，否则黑色会发灰、白色发暗。
    // 数字来源就是 ITU-R BT.601 / BT.709 的标准转换矩阵。
    // ------------------------------------------------------------------

    /**
     * 构造并立即打开解码器。
     *
     * @param context 上下文
     * @param uri     媒体地址
     * @param info    probe() 得到的媒体信息（提供旋转角与编码宽高）
     */
    public VideoFrameReader(Context context, Uri uri, MediaInfo info) throws IOException {
        // 保存上下文。
        this.context = context;
        // 保存地址。
        this.uri = uri;
        // 保存旋转角。
        this.rotation = info.rotation;
        // 保存编码宽（宽高为 0 时下面用解码器输出格式补）。
        this.codedWidth = info.rawWidth;
        // 保存编码高。
        this.codedHeight = info.rawHeight;
        // 立即打开，失败直接抛 IOException，界面提示“无法解码”。
        open();
    }

    /**
     * 打开解封装器与解码器。
     */
    private void open() throws IOException {
        // 新建解封装器。
        extractor = new MediaExtractor();
        // 用 ContentResolver 打开，兼容 content:// 与 file://。
        extractor.setDataSource(context, uri, null);
        // 找第一条视频轨。
        for (int i = 0; i < extractor.getTrackCount(); i++) {
            // 轨道格式。
            MediaFormat f = extractor.getTrackFormat(i);
            // 轨道 MIME。
            String mime = f.getString(MediaFormat.KEY_MIME);
            // 跳过非视频轨。
            if (mime == null || !mime.startsWith("video/")) {
                continue;
            }
            // 记录下标。
            trackIndex = i;
            // 只选这一条轨道（选中后 readSampleData 只读它的数据）。
            extractor.selectTrack(i);
            // 创建对应解码器；不认识这个编码就抛异常。
            codec = MediaCodec.createDecoderByType(mime);
            // 配置解码器：输出到 ByteBuffer（不传 Surface），异步模式关闭（用同步模式更好控制节奏）。
            codec.configure(f, null, null, 0);
            // 启动解码器。
            codec.start();
            // 找到第一条视频轨就够了。
            break;
        }
        // 一条视频轨都没有，说明不是视频文件。
        if (trackIndex < 0 || codec == null) {
            // 释放已打开的资源，避免泄漏。
            release();
            // 抛出可读错误。
            throw new IOException("文件里没有视频轨");
        }
    }

    /**
     * 当前帧时间戳（微秒）；还没解出帧时为 0。
     */
    public long getPtsUs() {
        // 直接返回缓存值。
        return ptsUs;
    }

    /**
     * 当前帧位图（复用对象，下一次 decodeNext 会被覆盖，调用方必须立即用完）。
     */
    public Bitmap getBitmap() {
        // 直接返回引用。
        return frameBitmap;
    }

    /**
     * 是否已经解到文件结尾。
     */
    public boolean isEof() {
        // 由 EOS 标志驱动。
        return outputDone;
    }

    /**
     * 解码下一帧。
     *
     * @return true = 解出一帧（可用 getBitmap/getPtsUs 取）；false = 已到结尾或解码失败
     */
    public boolean decodeNext() {
        // 已经结尾直接返回 false。
        if (outputDone) {
            // 没有更多帧。
            return false;
        }
        // 记录“连续空转次数”，防止解码器异常时死循环。
        int idle = 0;
        // 循环直到拿到一帧或判定结尾。
        while (true) {
            // 还有输入没喂完，就继续喂压缩数据。
            if (!inputDone) {
                // 取一个可用的输入缓冲；没有就返回 -1。
                int inIdx = codec.dequeueInputBuffer(TIMEOUT_US);
                // 拿到缓冲才能写数据。
                if (inIdx >= 0) {
                    // 取该缓冲的 ByteBuffer 视图。
                    ByteBuffer inBuf = codec.getInputBuffer(inIdx);
                    // 从解封装器读一个压缩样本。
                    int size = (inBuf == null) ? -1 : extractor.readSampleData(inBuf, 0);
                    // 读不到（-1）说明输入已经到结尾。
                    if (size < 0) {
                        // 给解码器喂 EOS，告诉它没有更多数据了。
                        codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                        // 标记输入结束，后面不再喂。
                        inputDone = true;
                    } else {
                        // 该样本的时间戳（微秒）。
                        long sampleTime = extractor.getSampleTime();
                        // 把样本交给解码器，flags=0 表示普通帧。
                        codec.queueInputBuffer(inIdx, 0, size, sampleTime, 0);
                        // 解封装器前进到下一个样本。
                        extractor.advance();
                    }
                }
            }
            // 取解码输出。
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            // 同步模式下返回输出缓冲下标，或 INFO_ 常量。
            int outIdx = codec.dequeueOutputBuffer(info, TIMEOUT_US);
            // 输出格式变化（第一次出帧前一定会有一次），记录色彩标准后继续等帧。
            if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                // 新的输出格式。
                MediaFormat outFormat = codec.getOutputFormat();
                // 尝试读色彩标准：BT.709 用另一套 YUV 系数，否则按 BT.601。
                if (outFormat.containsKey(MediaFormat.KEY_COLOR_STANDARD)) {
                    // 读整数色彩标准常量。
                    int cs = outFormat.getInteger(MediaFormat.KEY_COLOR_STANDARD);
                    // COLOR_STANDARD_BT709 = 1，其余（BT601/未知）都按 601 处理。
                    bt709 = (cs == MediaFormat.COLOR_STANDARD_BT709);
                }
                // 继续循环去取真正的帧。
                continue;
            }
            // 暂时没有输出：计一次空转。
            if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                // 空转次数加一。
                idle++;
                // 输入已结束且连续空转很多次，判定解码器卡死/结束。
                if (inputDone && idle > 200) {
                    // 标记结尾，避免调用方一直等。
                    outputDone = true;
                    // 返回 false 表示没有更多帧。
                    return false;
                }
                // 继续尝试。
                continue;
            }
            // 负数下标还有 INFO_OUTPUT_BUFFERS_CHANGED（已废弃），直接忽略继续。
            if (outIdx < 0) {
                // 继续下一轮。
                continue;
            }
            // 复位空转计数：拿到有效输出说明解码器还在正常跑。
            idle = 0;
            // 是否是流结尾标记。
            boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
            // 是否有真实画面数据（size>0 且不是纯配置帧）。
            boolean hasPicture = info.size > 0;
            // 有画面就转成位图。
            if (hasPicture) {
                // 拿到这一帧的 YUV 图像（API 21+，自动处理平面/半平面等不同内存布局）。
                Image image = codec.getOutputImage(outIdx);
                // 图像有效才转换。
                if (image != null) {
                    try {
                        // YUV → ARGB 像素（写入复用的 pixelBuffer）。
                        convertImageToPixels(image);
                        // 记录该帧时间戳（后面按它做播放节奏与导出对齐）。
                        ptsUs = info.presentationTimeUs;
                    } finally {
                        // Image 必须关闭，否则解码器的缓冲永远不释放（会导致解码卡住）。
                        image.close();
                    }
                }
            }
            // 释放输出缓冲，false 表示不渲染到 Surface（我们只要 ByteBuffer/Image 数据）。
            codec.releaseOutputBuffer(outIdx, false);
            // 解出了一帧就返回成功。
            if (hasPicture && frameBitmap != null) {
                // 成功。
                return true;
            }
            // 收到 EOS 且没有画面，说明真的结束了。
            if (eos) {
                // 标记结尾。
                outputDone = true;
                // 返回 false。
                return false;
            }
        }
    }

    /**
     * 顺序解码直到“当前帧时间戳 ≥ targetUs”，用于导出时按目标帧率对齐。
     *
     * @param targetUs 目标时间（微秒）
     * @return true = 已就绪（getBitmap 可用）；false = 源视频提前结束
     */
    public boolean advanceTo(long targetUs) {
        // 已经超过目标时间，无需再解码。
        if (frameBitmap != null && ptsUs >= targetUs) {
            // 当前帧就是需要的帧。
            return true;
        }
        // 反复解码直到时间戳追上目标。
        while (true) {
            // 解下一帧。
            if (!decodeNext()) {
                // 源视频结束：调用方据此判断“帧数不足”。
                return false;
            }
            // 时间戳追上目标就可以停下。
            if (ptsUs >= targetUs) {
                // 就绪。
                return true;
            }
        }
    }

    /**
     * 把解码出的 YUV 图像转换成 ARGB 像素，并处理旋转，最终写进复用的 Bitmap。
     */
    private void convertImageToPixels(Image image) {
        // 图像宽（编码宽）。
        int w = image.getWidth();
        // 图像高（编码高）。
        int h = image.getHeight();
        // 三个平面：Y、U、V（YUV_420_888 规范保证顺序）。
        Image.Plane[] planes = image.getPlanes();
        // Y 平面缓冲。
        ByteBuffer yBuf = planes[0].getBuffer();
        // U 平面缓冲。
        ByteBuffer uBuf = planes[1].getBuffer();
        // V 平面缓冲。
        ByteBuffer vBuf = planes[2].getBuffer();
        // Y 平面行跨度（每行字节数，通常 ≥ 宽度，可能有对齐填充）。
        int yRowStride = planes[0].getRowStride();
        // Y 平面像素跨度（通常 1）。
        int yPixStride = planes[0].getPixelStride();
        // U 平面行跨度。
        int uRowStride = planes[1].getRowStride();
        // U 平面像素跨度（半平面格式是 2，平面格式是 1）。
        int uPixStride = planes[1].getPixelStride();
        // V 平面行跨度。
        int vRowStride = planes[2].getRowStride();
        // V 平面像素跨度。
        int vPixStride = planes[2].getPixelStride();
        // 像素总数（编码尺寸）。
        int count = w * h;
        // 像素缓冲不够就重新分配。
        if (pixelBuffer == null || pixelBuffer.length < count) {
            // 新建 ARGB 像素数组。
            pixelBuffer = new int[count];
        }
        // 颜色换算系数（定点 10 位小数，见 buildTables 的注释）。
        int[] tabY = TAB_Y;
        // 红通道的 Cr 系数表。
        int[] tabRV = bt709 ? TAB_RV_709 : TAB_RV_601;
        // 绿通道的 Cb 系数表。
        int[] tabGU = bt709 ? TAB_GU_709 : TAB_GU_601;
        // 绿通道的 Cr 系数表。
        int[] tabGV = bt709 ? TAB_GV_709 : TAB_GV_601;
        // 蓝通道的 Cb 系数表。
        int[] tabBU = bt709 ? TAB_BU_709 : TAB_BU_601;
        // 逐行转换。
        for (int y = 0; y < h; y++) {
            // 该行 Y 数据的起始下标。
            int yBase = y * yRowStride;
            // 该行对应的 U/V 行（4:2:0 每两行共用一行色度）。
            int uvRow = y >> 1;
            // U 行的起始下标。
            int uBase = uvRow * uRowStride;
            // V 行的起始下标。
            int vBase = uvRow * vRowStride;
            // 输出行起始下标。
            int outBase = y * w;
            // 逐列转换。
            for (int x = 0; x < w; x++) {
                // 取 Y（无符号）。
                int yy = yBuf.get(yBase + x * yPixStride) & 0xFF;
                // 取 U（4:2:0 每两列共用一列色度，所以 x>>1）。
                int uu = uBuf.get(uBase + (x >> 1) * uPixStride) & 0xFF;
                // 取 V。
                int vv = vBuf.get(vBase + (x >> 1) * vPixStride) & 0xFF;
                // 亮度基准项（已含 -16 与 1.164 系数）。
                int yTerm = tabY[yy];
                // 红通道：Y + 1.596×(V-128)。
                int r = (yTerm + tabRV[vv]) >> 10;
                // 绿通道：Y - 0.392×(U-128) - 0.813×(V-128)。
                int g = (yTerm + tabGU[uu] + tabGV[vv]) >> 10;
                // 蓝通道：Y + 2.017×(U-128)。
                int b = (yTerm + tabBU[uu]) >> 10;
                // 裁剪红通道到 0~255。
                if (r < 0) {
                    // 下界。
                    r = 0;
                } else if (r > 255) {
                    // 上界。
                    r = 255;
                }
                // 裁剪绿通道。
                if (g < 0) {
                    // 下界。
                    g = 0;
                } else if (g > 255) {
                    // 上界。
                    g = 255;
                }
                // 裁剪蓝通道。
                if (b < 0) {
                    // 下界。
                    b = 0;
                } else if (b > 255) {
                    // 上界。
                    b = 255;
                }
                // 拼成不透明 ARGB 写入像素缓冲。
                pixelBuffer[outBase + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        // 默认显示尺寸等于编码尺寸。
        int dispW = w;
        // 显示高度。
        int dispH = h;
        // 需要旋转时，把像素按角度搬到另一个缓冲（交换宽高）。
        int[] finalPixels = pixelBuffer;
        // 有旋转才处理。
        if (rotation != 0) {
            // 旋转 90/270 时宽高互换。
            boolean swap = (rotation == 90 || rotation == 270);
            // 旋转后的宽。
            dispW = swap ? h : w;
            // 旋转后的高。
            dispH = swap ? w : h;
            // 旋转缓冲不够就重新分配。
            if (rotateBuffer == null || rotateBuffer.length < count) {
                // 新建旋转缓冲。
                rotateBuffer = new int[count];
            }
            // 逐目标像素做逆映射。
            for (int dy = 0; dy < dispH; dy++) {
                // 目标行起始下标。
                int dstBase = dy * dispW;
                // 逐目标列。
                for (int dx = 0; dx < dispW; dx++) {
                    // 逆映射出的源下标。
                    int srcIndex;
                    // 按旋转角选择映射公式。
                    if (rotation == 90) {
                        // 顺时针 90°：源(sx,sy) → 目标(h-1-sy, sx)，逆映射 sx=dy, sy=h-1-dx。
                        srcIndex = dy + (h - 1 - dx) * w;
                    } else if (rotation == 180) {
                        // 180°：直接中心对称。
                        srcIndex = (w - 1 - dx) + (h - 1 - dy) * w;
                    } else {
                        // 顺时针 270°（逆时针 90°）：逆映射 sx=w-1-dy, sy=dx。
                        srcIndex = (w - 1 - dy) + dx * w;
                    }
                    // 写入旋转后的位置。
                    rotateBuffer[dstBase + dx] = pixelBuffer[srcIndex];
                }
            }
            // 后续使用旋转后的像素。
            finalPixels = rotateBuffer;
        }
        // 位图不存在或尺寸变了就重建（复用可大幅减少 GC 抖动）。
        if (frameBitmap == null || frameBitmap.isRecycled()
                || frameBitmap.getWidth() != dispW || frameBitmap.getHeight() != dispH) {
            // 旧位图先回收。
            if (frameBitmap != null && !frameBitmap.isRecycled()) {
                // 释放旧位图。
                frameBitmap.recycle();
            }
            // 新建 ARGB_8888 位图（可写，后面 setPixels 填充）。
            frameBitmap = Bitmap.createBitmap(dispW, dispH, Bitmap.Config.ARGB_8888);
        }
        // 一次性把像素写进位图（比逐点 setPixel 快几十倍）。
        frameBitmap.setPixels(finalPixels, 0, dispW, 0, 0, dispW, dispH);
    }

    /**
     * 重启解码（循环播放用）。
     * 知识点：MediaCodec 的 flush() 在部分芯片上有 bug，最稳妥的做法是彻底关闭再重开，
     * 代价约 100ms，对循环播放完全可以接受。
     */
    public void restart() throws IOException {
        // 先释放旧的解码器/解封装器。
        release();
        // 复位状态标志。
        inputDone = false;
        // 复位结尾标志。
        outputDone = false;
        // 时间戳归零。
        ptsUs = 0L;
        // 重新打开。
        open();
    }

    /**
     * 释放所有本地资源；重复调用是安全的。
     */
    public void release() {
        // 先停解码器。
        if (codec != null) {
            try {
                // stop 会释放内部缓冲；没 start 过会抛异常，忽略即可。
                codec.stop();
            } catch (Exception e) {
                // 记录日志便于排查（不中断流程）。
                Log.w(TAG, "codec.stop 失败：" + e.getMessage());
            }
            try {
                // 释放解码器。
                codec.release();
            } catch (Exception e) {
                // 记录日志。
                Log.w(TAG, "codec.release 失败：" + e.getMessage());
            }
            // 置空引用，避免二次使用。
            codec = null;
        }
        // 再释放解封装器。
        if (extractor != null) {
            try {
                // 释放文件句柄。
                extractor.release();
            } catch (Exception e) {
                // 记录日志。
                Log.w(TAG, "extractor.release 失败：" + e.getMessage());
            }
            // 置空引用。
            extractor = null;
        }
    }
}
