// 徐某 ASCII 视频工坊 · Java 入口（Swing 桌面版 + 命令行批处理）
// 支持 --probe / --render / --export-text / --export-video，与其它语言版本参数一致，便于自动测试。

import java.awt.*; // AWT
import java.io.*; // 文件
import java.nio.charset.StandardCharsets; // UTF-8
import java.nio.file.*; // 路径
import java.util.*; // 集合
import javax.imageio.ImageIO; // 保存 PNG
import javax.swing.*; // Swing

/**
 * 程序入口。
 */
public final class Main { // 入口类
    public static void main(String[] args) { // 主函数（徐某）
        if (args.length > 0 && args[0].startsWith("--")) {
            System.exit(cli(args));
            return;
        } // 命令行
        try {
            UIManager.setLookAndFeel(UIManager.getSystemLookAndFeelClassName());
        } catch (Exception e) { /* 用默认外观 */ } // 外观
        UIManager.put("Panel.background", new Color(20, 24, 29)); // 深色
        UIManager.put("OptionPane.background", new Color(20, 24, 29)); // 深色
        UIManager.put("OptionPane.messageForeground", new Color(220, 220, 220)); // 文字
        SwingUtilities.invokeLater(() -> { // UI 线程
            MainFrame f = new MainFrame(); // 主窗口
            f.setVisible(true); // 显示
            if (args.length > 0 && new File(args[0]).isFile()) f.openPath(args[0]); // 打开命令行文件
        });
    }

    static int cli(String[] a) { // 命令行
        try { // 统一异常
            if (a[0].equals("--probe") && a.length >= 2) { // 探测
                XuEngine.MediaInfo info = XuEngine.probe(a[1]); // 读取
                if (info.width <= 0) {
                    System.err.println("probe failed: " + info.error);
                    return 5;
                } // 失败
                System.out.printf(Locale.ROOT, "video %dx%d duration=%.3f audio=%d%n", info.width, info.height, info.duration, info.hasAudio ? 1 : 0); // 输出
                return 0; // 成功
            }
            if ((a[0].equals("--render") || a[0].equals("--export-text")) && a.length >= 3) { // 图片
                int cols = a.length >= 4 ? Integer.parseInt(a[3]) : 300; // 列数
                XuEngine.MediaInfo info = XuEngine.probe(a[1]); // 尺寸
                int w = info.width > 0 ? info.width : 1920, h = info.height > 0 ? info.height : 1080; // 兜底
                int rows = XuEngine.cellRows(w, h, cols); // 行数
                byte[] rgb = XuEngine.decodeFrame(a[1], cols, rows, 0); // 解码
                if (a[0].equals("--render")) {
                    XuEngine.savePng(XuEngine.render(rgb, cols, rows, true), a[2]);
                    System.out.println("rendered " + a[2] + " " + cols * 4 + "x" + rows * 8);
                } // 保存 PNG
                else {
                    Files.writeString(Paths.get(a[2]), XuEngine.textArt(rgb, cols, rows), StandardCharsets.UTF_8);
                    System.out.println("exported " + a[2]);
                } // 保存 TXT
                return 0; // 成功
            }
            if (a[0].equals("--export-video") && a.length >= 3) { // 视频
                XuEngine.Config cfg = new XuEngine.Config(); // 配置
                cfg.input = a[1];
                cfg.output = a[2]; // 输入输出
                cfg.columns = a.length >= 4 ? Integer.parseInt(a[3]) : 300; // 列
                cfg.fps = a.length >= 5 ? Integer.parseInt(a[4]) : 24; // 帧率
                cfg.encoder = a.length >= 6 ? a[5] : "auto"; // 编码器
                cfg.hevc = a.length >= 7 && a[6].equalsIgnoreCase("hevc"); // HEVC
                cfg.quality = a.length >= 8 ? Integer.parseInt(a[7]) : 1; // 质量
                cfg.fill = a.length >= 9 ? !a[8].equals("0") : true; // 背景
                cfg.mkv = a.length >= 10 && a[9].equalsIgnoreCase("mkv"); // 封装
                cfg.audio = !(a.length >= 11 && a[10].equals("0")); // 音频
                cfg.ffmpeg = XuEngine.findFfmpeg(); // 工具
                Object[] r = XuEngine.export(cfg, (cur, total, msg) -> System.out.print("\r" + msg + "   "), new java.util.concurrent.atomic.AtomicBoolean(false)); // 导出
                System.out.println(); // 换行
                System.out.println(r[1]); // 结果
                return (Boolean) r[0] ? 0 : 4; // 退出码
            }
            System.out.println("用法：--probe 文件 | --render 图片 输出 [列数] | --export-text 图片 输出 [列数] | --export-video 输入 输出 [列数 帧率 编码器 hevc 质量 背景 mkv 音频]"); // 帮助
            return 1; // 参数错误
        } catch (Exception e) {
            System.err.println(e.getMessage());
            return 3;
        } // 异常
    }
}
