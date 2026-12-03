package com.xumou.xuascii.web;

import javax.servlet.ServletContextEvent;
import javax.servlet.ServletContextListener;

import com.xumou.xuascii.Config;
import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.XuMouAtlas;

/**
 * 应用生命周期监听器：Web 应用启动时初始化配置、预解码图集、打印 ffmpeg 状态。
 *
 * <p>为什么需要它：{@link Config} 要知道“项目根目录在哪”，而这件事只有在
 * ServletContext 可用之后才能可靠推断（{@code getRealPath("/")}）。
 * 放在 Listener 里做一次，之后所有 Servlet 直接 {@code Config.get()} 即可。</p>
 *
 * <p>知识点：{@code ServletContextListener} 是 Servlet 规范提供的应用级钩子，
 * 早于任何 Servlet/Filter 的第一次调用。</p>
 *
 * <p>署名：徐某。</p>
 */
public class AppContextListener implements ServletContextListener {

    /**
     * 应用启动：初始化配置与图集。
     */
    @Override
    public void contextInitialized(ServletContextEvent sce) {
        // 取 Web 应用根真实路径（WAR 未解压时可能为 null，Config 内部有兜底）。
        String webRoot = null;
        // getRealPath 可能抛异常（打包部署），这里兜住。
        try {
            // "/" 表示应用根。
            webRoot = sce.getServletContext().getRealPath("/");
        } catch (Exception ignored) {
            // 拿不到就保持 null。
        }
        // 初始化配置（四级路径解析 + 建目录 + 白名单）。
        Config.init(webRoot, getClass().getClassLoader());
        // 预解码图集：把 3391 字节 blob 变成数组，顺便校验长度，启动阶段就能发现问题。
        int glyphs = XuMouAtlas.get().order().length;
        // 打印启动信息到容器日志，便于运维确认部署正确。
        sce.getServletContext().log("徐某 ASCII 网页版启动：项目根=" + Config.get().getProjectRoot().getAbsolutePath());
        // 打印输出目录。
        sce.getServletContext().log("输出目录=" + Config.get().getOutputDir().getAbsolutePath());
        // 打印图集字符数（必须是 95）。
        sce.getServletContext().log("图集加载完成：字符数=" + glyphs);
        // 打印 ffmpeg 状态（缺失时也能在日志里一眼看到）。
        sce.getServletContext().log("ffmpeg 状态：" + FfmpegTools.ffmpegStatus());
    }

    /**
     * 应用关闭：目前没有需要释放的资源（线程池是守护线程，随 JVM 退出）。
     */
    @Override
    public void contextDestroyed(ServletContextEvent sce) {
        // 记录一条日志，便于确认是正常关闭。
        sce.getServletContext().log("徐某 ASCII 网页版已关闭");
    }
}
