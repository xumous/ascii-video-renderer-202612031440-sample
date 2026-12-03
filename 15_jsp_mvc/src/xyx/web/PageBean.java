// 徐某 ASCII 视频工坊 · JSP 版页面 Bean（MVC 的 Model）
// 页面通过 <jsp:useBean> 取得应用信息与媒体信息，避免在 JSP 中写 Java 代码。
package xyx.web;

import java.io.File;

import xyx.core.XuEngine;

/**
 * 页面模型。
 */
public class PageBean {
    private String title = "徐某 ASCII 视频工坊 · JSP 版"; // 标题
    private String sign = "徐某 · 249050433"; // 署名
    private String version = "1.0"; // 版本
    private String path = ""; // 媒体路径
    private int width, height; // 尺寸
    private double duration; // 时长
    private boolean audio; // 音频
    private String error = ""; // 错误

    public String getTitle() {
        return title;
    } // 标题

    public String getSign() {
        return sign;
    } // 署名

    public String getVersion() {
        return version;
    } // 版本

    public String getPath() {
        return path;
    } // 路径

    public void setPath(String p) { // 设置路径并探测
        path = p == null ? "" : p; // 记录
        if (path.isEmpty()) return; // 空
        try { // 探测
            XuEngine.MediaInfo i = XuEngine.probe(path); // 读取
            width = i.width;
            height = i.height;
            duration = i.duration;
            audio = i.hasAudio;
            error = i.error; // 复制
        } catch (Throwable e) {
            error = String.valueOf(e.getMessage());
        } // 失败
    }

    public int getWidth() {
        return width;
    } // 宽

    public int getHeight() {
        return height;
    } // 高

    public double getDuration() {
        return duration;
    } // 时长

    public boolean isAudio() {
        return audio;
    } // 音频

    public String getError() {
        return error;
    } // 错误

    public String getBaseName() {
        return path.isEmpty() ? "" : new File(path).getName();
    } // 文件名

    public String getFfmpeg() {
        return XuEngine.findFfmpeg();
    } // 工具状态
}
