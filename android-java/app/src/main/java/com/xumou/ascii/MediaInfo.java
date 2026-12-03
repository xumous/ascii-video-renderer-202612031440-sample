package com.xumou.ascii;

import android.content.Context;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.net.Uri;

import java.io.IOException;

/**
 * 徐某字符视频播放/导出器 —— 媒体信息（时长、尺寸、旋转角、音轨/视频轨编码）。
 * <p>
 * 知识点：
 * 1. 用 MediaMetadataRetriever 而不是 MediaExtractor 读这些信息：它能顺手处理“旋转角”
 * 与“时长”这类容器层元数据（手机拍的视频基本都带 90° 旋转）。
 * 2. 旋转 90/270 时，显示尺寸要把宽高互换，否则字符画会算错行数、比例失真。
 * 3. 这类对象只在打开文件时构造一次，随播放/导出线程共享，所以字段全部是 final（不可变，天然线程安全）。
 */
public final class MediaInfo {

    /**
     * 媒体总时长（微秒）；0 表示容器里没有写时长（少数流式文件）。
     */
    public final long durationUs;
    /**
     * 显示宽度（像素，已按旋转角校正，即用户实际看到的宽）。
     */
    public final int width;
    /**
     * 显示高度（像素，已按旋转角校正）。
     */
    public final int height;
    /**
     * 编码宽度（旋转前，字符画渲染不用它，排查问题时有用）。
     */
    public final int rawWidth;
    /**
     * 编码高度（旋转前）。
     */
    public final int rawHeight;
    /**
     * 旋转角度：0/90/180/270，来自容器元数据。
     */
    public final int rotation;
    /**
     * 是否带音频轨（决定导出时是否复制音轨、播放时是否开 AudioTrack）。
     */
    public final boolean hasAudio;
    /**
     * 视频编码 MIME，例如 video/avc、video/hevc。
     */
    public final String videoMime;
    /**
     * 音频编码 MIME，例如 audio/mp4a-latm；没有音轨时为 null。
     */
    public final String audioMime;

    /**
     * 构造器私有：只能通过 probe() 生成，保证字段之间的一致性（比如宽高已校正旋转）。
     */
    private MediaInfo(long durationUs, int width, int height, int rawWidth, int rawHeight,
                      int rotation, boolean hasAudio, String videoMime, String audioMime) {
        // 保存时长。
        this.durationUs = durationUs;
        // 保存显示宽度。
        this.width = width;
        // 保存显示高度。
        this.height = height;
        // 保存编码宽度。
        this.rawWidth = rawWidth;
        // 保存编码高度。
        this.rawHeight = rawHeight;
        // 保存旋转角。
        this.rotation = rotation;
        // 保存“是否有音轨”。
        this.hasAudio = hasAudio;
        // 保存视频编码。
        this.videoMime = videoMime;
        // 保存音频编码。
        this.audioMime = audioMime;
    }

    /**
     * 读取媒体信息。
     *
     * @param ctx 上下文（ContentResolver 需要）
     * @param uri 通过 SAF 选择得到的 content:// 或 file:// 地址
     * @return 媒体信息；无法读取时抛 IOException，由界面统一提示
     */
    public static MediaInfo probe(Context ctx, Uri uri) throws IOException {
        // 元数据读取器：能处理旋转角、时长等容器级信息。
        MediaMetadataRetriever mmr = new MediaMetadataRetriever();
        try {
            // 用 ContentResolver 打开，兼容 content:// 与 file:// 两种来源。
            mmr.setDataSource(ctx, uri);
            // 时长（毫秒），读不到时返回 null，用 0 兜底。
            long durationMs = parseLong(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION));
            // 编码宽度，读不到用 0 兜底（后面会用 MediaExtractor 再补一次）。
            int rawW = (int) parseLong(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH));
            // 编码高度。
            int rawH = (int) parseLong(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT));
            // 旋转角：0/90/180/270，缺失时按 0 处理。
            int rotation = (int) parseLong(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION));
            // 把任意角度规整到 0/90/180/270（个别文件会给出 360 或 -90）。
            rotation = ((rotation % 360) + 360) % 360;
            // 旋转 90 或 270 时，显示宽高要互换。
            boolean swap = (rotation == 90 || rotation == 270);
            // 显示宽度。
            int dispW = swap ? rawH : rawW;
            // 显示高度。
            int dispH = swap ? rawW : rawH;
            // 有没有音轨：元数据里 HAS_AUDIO 为 yes 才算有。
            boolean hasAudio = "yes".equalsIgnoreCase(
                    mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO));
            // 创建 MediaExtractor 进一步拿编码 MIME，并兜底宽高（有些容器元数据不全）。
            MediaExtractor ex = new MediaExtractor();
            try {
                // 打开同一份数据。
                ex.setDataSource(ctx, uri, null);
                // 最终的视频 MIME。
                String vMime = null;
                // 最终的音频 MIME。
                String aMime = null;
                // 遍历所有轨道，挑出第一条视频轨与第一条音频轨。
                for (int i = 0; i < ex.getTrackCount(); i++) {
                    // 该轨道的格式信息。
                    MediaFormat f = ex.getTrackFormat(i);
                    // 轨道 MIME。
                    String mime = f.getString(MediaFormat.KEY_MIME);
                    // MIME 为空说明该轨损坏，跳过。
                    if (mime == null) {
                        continue;
                    }
                    // 视频轨：记录 MIME，并在宽高缺失时用轨道信息补。
                    if (mime.startsWith("video/") && vMime == null) {
                        // 记录视频编码。
                        vMime = mime;
                        // 轨道宽度（旋转前）。
                        if (rawW <= 0 && f.containsKey(MediaFormat.KEY_WIDTH)) {
                            // 用轨道宽度兜底。
                            rawW = f.getInteger(MediaFormat.KEY_WIDTH);
                        }
                        // 轨道高度（旋转前）。
                        if (rawH <= 0 && f.containsKey(MediaFormat.KEY_HEIGHT)) {
                            // 用轨道高度兜底。
                            rawH = f.getInteger(MediaFormat.KEY_HEIGHT);
                        }
                        // 有些容器把旋转写在轨道格式的 "rotation-degrees" 里。
                        if (f.containsKey("rotation-degrees")) {
                            // 读取轨道旋转角。
                            int r2 = f.getInteger("rotation-degrees");
                            // 规整到 0~359。
                            r2 = ((r2 % 360) + 360) % 360;
                            // 轨道值优先（容器元数据可能缺失）。
                            if (r2 == 90 || r2 == 180 || r2 == 270) {
                                // 覆盖旋转角。
                                rotation = r2;
                            }
                        }
                    } else if (mime.startsWith("audio/") && aMime == null) {
                        // 记录音频编码。
                        aMime = mime;
                    }
                }
                // 兜底再算一次是否交换宽高（旋转角可能刚被轨道信息更新）。
                swap = (rotation == 90 || rotation == 270);
                // 重新计算显示宽度。
                dispW = swap ? rawH : rawW;
                // 重新计算显示高度。
                dispH = swap ? rawW : rawH;
                // 有音频轨就认为有声音（比元数据更可靠）。
                if (aMime != null) {
                    // 覆盖“是否有音轨”。
                    hasAudio = true;
                }
                // 既没读到视频轨也没读到宽高，说明不是可播放的视频文件。
                if (vMime == null && (dispW <= 0 || dispH <= 0)) {
                    // 抛出可读的错误，界面会提示“无法读取该视频”。
                    throw new IOException("无法识别视频轨（可能不是视频文件）");
                }
                // 时长兜底：有些容器只给轨道时长（微秒）。
                if (durationMs <= 0) {
                    // 重新遍历一次找视频轨时长。
                    for (int i = 0; i < ex.getTrackCount(); i++) {
                        // 轨道格式。
                        MediaFormat f = ex.getTrackFormat(i);
                        // 只关心视频轨。
                        String mime = f.getString(MediaFormat.KEY_MIME);
                        // 视频轨且带时长就用它。
                        if (mime != null && mime.startsWith("video/") && f.containsKey(MediaFormat.KEY_DURATION)) {
                            // 微秒 → 毫秒。
                            durationMs = f.getLong(MediaFormat.KEY_DURATION) / 1000L;
                            // 找到就退出循环。
                            break;
                        }
                    }
                }
                // 组装不可变对象返回。
                return new MediaInfo(durationMs * 1000L, dispW, dispH, rawW, rawH, rotation,
                        hasAudio, vMime, aMime);
            } finally {
                // 无论成功失败都要释放 extractor 的本地资源。
                ex.release();
            }
        } catch (IOException e) {
            // 原样上抛，界面按“无法读取”处理。
            throw e;
        } catch (Exception e) {
            // 其它异常（SecurityException、IllegalArgumentException 等）统一包成 IOException。
            throw new IOException("读取媒体信息失败：" + e.getMessage(), e);
        } finally {
            // 元数据读取器必须释放，否则会泄漏文件描述符。
            try {
                // 释放内部解码器与文件句柄。
                mmr.release();
            } catch (Exception ignored) {
                // 释放失败不影响主流程，忽略。
            }
        }
    }

    /**
     * 把元数据里的字符串解析成 long；null 或格式错误一律返回 0。
     */
    private static long parseLong(String s) {
        // 空值直接返回 0，避免 NumberFormatException。
        if (s == null || s.isEmpty()) {
            // 0 表示“未提供”。
            return 0L;
        }
        try {
            // 正常解析。
            return Long.parseLong(s.trim());
        } catch (NumberFormatException e) {
            // 解析失败按未提供处理。
            return 0L;
        }
    }

    /**
     * 时长（秒），状态栏与进度计算用。
     */
    public double durationSeconds() {
        // 微秒转秒，保留小数。
        return durationUs / 1000000.0;
    }

    /**
     * 是否为竖屏视频（旋转后高大于宽）。
     */
    public boolean isPortrait() {
        // 直接比较校正后的宽高。
        return height > width;
    }
}
