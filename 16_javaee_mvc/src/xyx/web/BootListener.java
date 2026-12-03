// 徐某 ASCII 视频工坊 · JavaEE 版启动监听器
// 作用：Tomcat 启动完成后自动打开浏览器，让单文件 exe 双击即用。
package xyx.web;

import java.awt.Desktop;
import java.net.URI;

import jakarta.servlet.*;

/**
 * 启动监听。
 */
public class BootListener implements ServletContextListener {
    @Override
    public void contextInitialized(ServletContextEvent e) { // 启动
        String port = System.getProperty("xyx.port", "18766"); // 端口
        String url = "http://127.0.0.1:" + port + "/"; // 地址
        new Thread(() -> { // 后台等待
            try {
                Thread.sleep(2500);
            } catch (InterruptedException ex) {
                return;
            } // 等 Tomcat 就绪
            try { // 打开浏览器
                if (Desktop.isDesktopSupported() && Desktop.getDesktop().isSupported(Desktop.Action.BROWSE)) // 支持
                    Desktop.getDesktop().browse(new URI(url)); // 打开
            } catch (Exception ex) { /* 无桌面环境时忽略 */ }
        }, "xyx-open").start(); // 启动
    }

    @Override
    public void contextDestroyed(ServletContextEvent e) {
    } // 关闭无需处理
}
