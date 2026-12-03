package xumou.ascii

import java.util.Locale

/**
 * 媒体信息（Kotlin 版，对应 Python 版 xu_ffmpeg.MediaInfo 与 Java 版 MediaInfo）。
 *
 * 只保留本程序真正用到的字段：分辨率决定字符行数，时长决定“期望帧数”，
 * hasAudio 决定导出时要不要带音轨。duration = 0 表示时长未知（例如流式输入）。
 *
 * 知识点：Kotlin 的 `var` 属性会自动生成 getter/setter，比 Java 的 public 字段更规范，
 * 但从 Java 视角看就是标准 Bean，Swing 与命令行走的都是同一份对象。
 */
class MediaInfo {

    /** 视频宽度（像素），0 表示读取失败。 */
    var width: Int = 0

    /** 视频高度（像素），0 表示读取失败。 */
    var height: Int = 0

    /** 时长（秒），0 表示未知。 */
    var duration: Double = 0.0

    /** 是否包含音频流。 */
    var hasAudio: Boolean = false

    /** 读取失败时的原因，空串表示成功。 */
    var error: String = ""

    /** 是否成功读到分辨率（唯一可靠的“可用”判据）。 */
    fun isValid(): Boolean {
        // 宽高都大于 0 才算有效；用 && 短路，避免后面无意义比较。
        return width > 0 && height > 0
    }

    /** 便于日志 / 状态栏 / `--probe` 打印的简短描述。 */
    override fun toString(): String {
        // Locale.ROOT 保证小数点用 "."，不会因为系统区域设置变成逗号而让脚本解析失败。
        val seconds = String.format(Locale.ROOT, "%.3f", duration)
        // hasAudio 用 1/0 表示，与 Python 版打印格式完全一致，便于跨版本对比输出。
        val audio = if (hasAudio) 1 else 0
        // 拼出 "video 宽x高 duration=秒 audio=0/1" 这一行固定格式。
        return "video " + width + "x" + height + " duration=" + seconds + " audio=" + audio
    }
}
