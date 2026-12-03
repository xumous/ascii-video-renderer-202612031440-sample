package com.xumou.xuascii;

import java.io.Serializable;

/**
 * 媒体信息 JavaBean：视频/图片的宽高、时长、是否有音轨、错误说明。
 *
 * <p>为什么要一个 Bean：探测结果要在 Servlet（控制器）、JSP（视图）和 DAO 之间传递，
 * 用简单属性 + getter/setter 最符合 JSP/EL 的取值习惯（EL 里写作 {@code ${info.width}}）。</p>
 *
 * <p>知识点：JSP 规范要求可被 EL 访问的属性必须有公开的 getter，字段名不必与属性名相同。</p>
 *
 * <p>署名：徐某。</p>
 */
public class MediaInfo implements Serializable {

    /**
     * 序列化版本号：Bean 可能被放进 Session 或集群，固定 UID 避免不兼容。
     */
    private static final long serialVersionUID = 20261202L;

    /**
     * 视频宽度（像素）；旋转 90/270 度时已经交换过，保证与显示方向一致。
     */
    private int width;
    /**
     * 视频高度（像素）。
     */
    private int height;
    /**
     * 时长（秒）；0 表示未知（例如流式输入或静态图片）。
     */
    private double duration;
    /**
     * 是否含音轨：决定导出时要不要保留音频。
     */
    private boolean hasAudio;
    /**
     * 错误说明；空串表示探测成功。
     */
    private String error = "";

    /**
     * 无参构造：JSP/EL 与框架反射创建实例时需要。
     */
    public MediaInfo() {
        // 字段已有默认值，这里无需赋值。
    }

    /**
     * 便捷构造：只读场景直接给全字段，避免一堆 setter 调用。
     */
    public MediaInfo(int width, int height, double duration, boolean hasAudio, String error) {
        // 直接赋值（属性对外只读性由使用方约定）。
        this.width = width;
        // 高度赋值。
        this.height = height;
        // 时长赋值。
        this.duration = duration;
        // 音轨标志赋值。
        this.hasAudio = hasAudio;
        // 错误说明；传 null 时归一成空串，避免 JSP 输出 "null"。
        this.error = error == null ? "" : error;
    }

    /**
     * 取宽度。
     */
    public int getWidth() {
        // 返回字段值。
        return width;
    }

    /**
     * 设置宽度。
     */
    public void setWidth(int width) {
        // 赋值，调用方负责合法性（负值会在使用时被判为无效）。
        this.width = width;
    }

    /**
     * 取高度。
     */
    public int getHeight() {
        // 返回字段值。
        return height;
    }

    /**
     * 设置高度。
     */
    public void setHeight(int height) {
        // 赋值。
        this.height = height;
    }

    /**
     * 取时长（秒）。
     */
    public double getDuration() {
        // 返回字段值。
        return duration;
    }

    /**
     * 设置时长（秒）。
     */
    public void setDuration(double duration) {
        // 负时长没有意义，归零处理。
        this.duration = duration < 0 ? 0 : duration;
    }

    /**
     * 是否有音轨；EL 里写 {@code ${info.hasAudio}} 会调用本方法。
     */
    public boolean isHasAudio() {
        // 返回布尔字段。
        return hasAudio;
    }

    /**
     * 设置音轨标志。
     */
    public void setHasAudio(boolean hasAudio) {
        // 赋值。
        this.hasAudio = hasAudio;
    }

    /**
     * 兼容 isAudio() 写法的别名，方便 JSP 里用 ${info.audio}。
     */
    public boolean isAudio() {
        // 同一个字段的别名，纯粹为了视图可读性。
        return hasAudio;
    }

    /**
     * 取错误说明。
     */
    public String getError() {
        // 返回字段（构造时已保证非 null）。
        return error;
    }

    /**
     * 设置错误说明；null 归一成空串。
     */
    public void setError(String error) {
        // 三元表达式避免 JSP 输出 null。
        this.error = error == null ? "" : error;
    }

    /**
     * 是否探测成功：宽度和高度都大于 0 且没有错误说明。
     */
    public boolean isValid() {
        // 三个条件同时满足才算有效。
        return width > 0 && height > 0 && (error == null || error.isEmpty());
    }

    /**
     * 时长格式化（mm:ss），用于页面展示，避免直接显示一长串小数。
     */
    public String getDurationText() {
        // 未知时长直接给出提示。
        if (duration <= 0) {
            return "未知";
        }
        // 总秒数取整。
        long total = (long) Math.rint(duration);
        // 分钟数与秒数。
        long min = total / 60;
        long sec = total % 60;
        // 手动补零，保证 04:07 这种格式。
        return (min < 10 ? "0" : "") + min + ":" + (sec < 10 ? "0" : "") + sec;
    }

    /**
     * 按列数计算字符行数，视图里显示“列×行”用。
     */
    public int rowsFor(int columns) {
        // 委托给引擎的统一公式，避免两处实现不一致。
        return XuMouAsciiEngine.rowCount(width, height, XuMouAsciiEngine.clampColumns(columns));
    }

    /**
     * 输出“1920×1080”这样的可读字符串。
     */
    public String getSizeText() {
        // 无效时给出占位文字。
        if (width <= 0 || height <= 0) {
            return "未知";
        }
        // 用 multiplication sign 让界面更清爽。
        return width + "×" + height;
    }
}
