package com.xumou.ascii;

import android.graphics.Bitmap;
import android.media.MediaMetadataRetriever;
import android.util.Log;

/**
 * 徐某 ASCII 字符视频 · 逐帧取帧器。
 *
 * <p>为什么不用 Qt 的 QVideoSink 导出：QVideoSink 只能“播到哪取到哪”，
 * 无法精确定位到任意时间点；而导出必须按 1/fps 的固定步长取帧，否则
 * 输出视频的时间轴会和源视频对不上（表现为忽快忽慢）。
 *
 * <p>这里用 {@link MediaMetadataRetriever#getScaledFrameAtTime}：
 * <ul>
 *   <li>{@code OPTION_CLOSEST} 会解码到目标时间点附近最接近的帧，精度最高；</li>
 *   <li>{@code getScaledFrameAtTime(w, h)} 直接返回缩放好的位图，
 *       省掉“取 4K 大图 → C++ 再缩放”的内存峰值（手机上很容易 OOM）。</li>
 * </ul>
 */
public final class XuFrameGrabber {
    /**
     * logcat 标签。
     */
    private static final String TAG = "XuMouAscii";

    /**
     * 元数据取帧器；构造失败时为 null。
     */
    private MediaMetadataRetriever mRetriever;
    /**
     * 构造/初始化失败原因；null 表示正常。
     */
    private String mError;

    /**
     * 构造并绑定数据源。
     *
     * @param path 真实文件路径
     */
    public XuFrameGrabber(String path) {
        try {
            // 创建取帧器。
            mRetriever = new MediaMetadataRetriever();
            // 绑定数据源；失败会抛 IllegalArgumentException。
            mRetriever.setDataSource(path);
        } catch (Throwable t) {
            // 记录错误文本，供 C++ 侧读取 error() 后提示用户。
            mError = "打开视频失败：" + t;
            Log.w(TAG, mError);
            // 释放半初始化资源。
            close();
        }
    }

    /**
     * 错误信息。
     *
     * @return null 表示正常；否则为失败原因（C++ 用 GetMethodID 读取这个字段）
     */
    public String error() {
        return mError;
    }

    /**
     * 取指定时间点的帧并缩放到目标尺寸。
     *
     * @param timeUs 时间戳（微秒）
     * @param width  目标宽（对应“列数”）
     * @param height 目标高（对应“行数”）
     * @return 长度为 width*height 的 ARGB 像素数组；取不到帧返回 null
     */
    public int[] grab(long timeUs, int width, int height) {
        // 未成功初始化或尺寸非法时直接返回 null。
        if (mRetriever == null || width <= 0 || height <= 0) {
            return null;
        }
        // 位图对象，finally 里回收。
        Bitmap bitmap = null;
        try {
            // OPTION_CLOSEST：精确到时间点（慢一些，但导出必须准）。
            bitmap = mRetriever.getScaledFrameAtTime(timeUs,
                    MediaMetadataRetriever.OPTION_CLOSEST, width, height);
            // 超出视频末尾时会返回 null。
            if (bitmap == null) {
                return null;
            }
            // 目标像素数组（ARGB_8888）。
            int[] pixels = new int[width * height];
            // 一次性把位图拷进数组，跨 JNI 只需一次数组搬运。
            bitmap.getPixels(pixels, 0, width, 0, 0, width, height);
            // 返回给 C++。
            return pixels;
        } catch (Throwable t) {
            // 解码失败（文件损坏/解码器被占用）按“取不到帧”处理，上层会判导出中断。
            Log.w(TAG, "取帧失败 @" + timeUs + "us: " + t);
            return null;
        } finally {
            // 回收位图，避免每帧泄漏几 MB 的 Native 内存。
            if (bitmap != null) {
                bitmap.recycle();
            }
        }
    }

    /**
     * 释放底层 Native 资源（可重复调用）。
     */
    public void close() {
        // 只有真正创建过才需要释放。
        if (mRetriever != null) {
            try {
                // release 会释放硬件解码器实例。
                mRetriever.release();
            } catch (Throwable ignored) {
                // 释放失败忽略，不能让它打断上层流程。
            }
            // 置空防止重复释放。
            mRetriever = null;
        }
    }
}
