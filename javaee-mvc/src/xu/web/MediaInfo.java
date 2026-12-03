package xu.web;

/**
 * 媒体信息（对应 Python 版 xu_ffmpeg.MediaInfo）。
 * <p>
 * 只保留本程序真正用到的字段：分辨率决定字符行数，时长决定“期望帧数”，
 * hasAudio 决定导出时要不要带音轨。duration = 0 表示时长未知（例如流式输入）。
 */
public final class MediaInfo {

    /**
     * 视频宽度（像素），0 表示读取失败。
     */
    public int width = 0;

    /**
     * 视频高度（像素），0 表示读取失败。
     */
    public int height = 0;

    /**
     * 时长（秒），0 表示未知。
     */
    public double duration = 0.0;

    /**
     * 是否包含音频流。
     */
    public boolean hasAudio = false;

    /**
     * 读取失败时的原因，空串表示成功。
     */
    public String error = "";

    /**
     * 默认构造：全部字段用初始值，调用方按需赋值。
     */
    public MediaInfo() {
    }

    /**
     * 是否成功读到分辨率（唯一可靠的“可用”判据）。
     */
    public boolean isValid() {
        // 宽高都大于 0 才算有效，和 Python 版的判断保持一致。
        return width > 0 && height > 0;
    }

    /**
     * 便于日志打印的简短描述（首页状态栏也会显示类似信息）。
     */
    @Override
    public String toString() {
        // 固定格式输出，便于 curl 验证时肉眼比对。
        return "video " + width + "x" + height
                + " duration=" + String.format(java.util.Locale.ROOT, "%.3f", duration)
                + " audio=" + (hasAudio ? 1 : 0);
    }
}
