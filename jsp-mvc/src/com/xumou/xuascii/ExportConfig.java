package com.xumou.xuascii;

import java.io.Serializable;

/**
 * 导出参数 JavaBean：与原版 {@code AsciiExportConfig} 字段一一对应。
 *
 * <p>为什么用 Bean 而不是方法参数列表：导出有 9 个参数，长参数列表既难读又容易传错位置；
 * 用 Bean 后 Servlet 可以从 request 参数逐个 setXxx，JSP 也能用 EL 回填表单默认值。</p>
 *
 * <p>署名：徐某。</p>
 */
public class ExportConfig implements Serializable {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 20261202L;

    /**
     * 输入媒体绝对路径（已经过白名单校验）。
     */
    private String inputPath = "";
    /**
     * 期望的输出文件名（只用文件名部分，目录固定为 output/）。
     */
    private String outputName = "";
    /**
     * 字符列数，默认 300，范围 10~800。
     */
    private int columns = 300;
    /**
     * 输出帧率，默认 24，范围 1~60。
     */
    private int fps = 24;
    /**
     * 编码器偏好：auto / cpu / nvenc / qsv / amf。
     */
    private String encoder = "auto";
    /**
     * 编码格式：true=HEVC(H.265)，false=H.264。
     */
    private boolean hevc = false;
    /**
     * 质量档位：0=高 1=中 2=低（对应 CRF 20/26/30 或 18/23/28）。
     */
    private int quality = 1;
    /**
     * 是否用同色暗光补齐字符格底色（原版“背景颜色填充”）。
     */
    private boolean fillBackground = true;
    /**
     * 封装格式：true=MKV，false=MP4。
     */
    private boolean matroska = false;
    /**
     * 是否保留原视频音轨（源文件没有音轨时自动忽略）。
     */
    private boolean includeAudio = true;

    /**
     * 无参构造：JSP/反射需要。
     */
    public ExportConfig() {
        // 默认值已由字段初始化给出。
    }

    /**
     * 输入路径。
     */
    public String getInputPath() {
        // 返回字段。
        return inputPath;
    }

    /**
     * 设置输入路径。
     */
    public void setInputPath(String inputPath) {
        // null 归一成空串，避免后续 NPE。
        this.inputPath = inputPath == null ? "" : inputPath;
    }

    /**
     * 输出文件名（不含目录）。
     */
    public String getOutputName() {
        // 返回字段。
        return outputName;
    }

    /**
     * 设置输出文件名。
     */
    public void setOutputName(String outputName) {
        // null 归一成空串；真正落盘前还会经过 PathGuard.sanitizeFileName。
        this.outputName = outputName == null ? "" : outputName;
    }

    /**
     * 列数。
     */
    public int getColumns() {
        // 返回字段。
        return columns;
    }

    /**
     * 设置列数：钳制到 10~800，避免非法值传到 ffmpeg。
     */
    public void setColumns(int columns) {
        // 用引擎的统一钳制函数，保持与渲染端一致。
        this.columns = XuMouAsciiEngine.clampColumns(columns);
    }

    /**
     * 帧率。
     */
    public int getFps() {
        // 返回字段。
        return fps;
    }

    /**
     * 设置帧率：钳制到 1~60（与原版滑块一致）。
     */
    public void setFps(int fps) {
        // 先取上限再取下限。
        this.fps = Math.max(1, Math.min(60, fps));
    }

    /**
     * 编码器偏好。
     */
    public String getEncoder() {
        // 返回字段。
        return encoder;
    }

    /**
     * 设置编码器偏好：只接受白名单值，其它一律当 auto。
     */
    public void setEncoder(String encoder) {
        // 归一化。
        String e = encoder == null ? "auto" : encoder.trim().toLowerCase();
        // 仅允许五种取值。
        if (!"cpu".equals(e) && !"nvenc".equals(e) && !"qsv".equals(e) && !"amf".equals(e)) {
            // 非法值退回 auto（自动探测显卡，失败回退 CPU）。
            e = "auto";
        }
        // 赋值。
        this.encoder = e;
    }

    /**
     * 是否 HEVC。
     */
    public boolean isHevc() {
        // 返回字段。
        return hevc;
    }

    /**
     * 设置是否 HEVC。
     */
    public void setHevc(boolean hevc) {
        // 赋值。
        this.hevc = hevc;
    }

    /**
     * 质量档位。
     */
    public int getQuality() {
        // 返回字段。
        return quality;
    }

    /**
     * 设置质量档位：钳制到 0~2。
     */
    public void setQuality(int quality) {
        // 防止前端传入 7 之类的越界值。
        this.quality = Math.max(0, Math.min(2, quality));
    }

    /**
     * 是否背景填充。
     */
    public boolean isFillBackground() {
        // 返回字段。
        return fillBackground;
    }

    /**
     * 设置是否背景填充。
     */
    public void setFillBackground(boolean fillBackground) {
        // 赋值。
        this.fillBackground = fillBackground;
    }

    /**
     * 是否 MKV 封装。
     */
    public boolean isMatroska() {
        // 返回字段。
        return matroska;
    }

    /**
     * 设置是否 MKV 封装。
     */
    public void setMatroska(boolean matroska) {
        // 赋值。
        this.matroska = matroska;
    }

    /**
     * 是否保留音频。
     */
    public boolean isIncludeAudio() {
        // 返回字段。
        return includeAudio;
    }

    /**
     * 设置是否保留音频。
     */
    public void setIncludeAudio(boolean includeAudio) {
        // 赋值。
        this.includeAudio = includeAudio;
    }

    /**
     * 封装扩展名（不含点）。
     */
    public String getExtension() {
        // MKV 或 MP4。
        return matroska ? "mkv" : "mp4";
    }

    /**
     * 编码格式名称，页面展示用。
     */
    public String getCodecName() {
        // HEVC 用 H.265，否则 H.264。
        return hevc ? "H.265/HEVC" : "H.264/AVC";
    }

    /**
     * 质量档位名称，页面展示用。
     */
    public String getQualityName() {
        // 0 高、1 中、2 低，越界时按中处理。
        return new String[]{"高", "中", "低"}[Math.max(0, Math.min(2, quality))];
    }

    /**
     * 把 Bean 转成一行可读摘要，写入导出日志与状态栏。
     */
    public String summary() {
        // 拼接所有关键参数，便于事后排查“用了什么参数导出的”。
        return "列数=" + columns + " fps=" + fps + " 编码=" + getCodecName() + " 编码器=" + encoder
                + " 质量=" + getQualityName() + " 封装=" + getExtension().toUpperCase()
                + " 音频=" + (includeAudio ? "保留" : "丢弃") + " 填充=" + (fillBackground ? "开" : "关");
    }
}
