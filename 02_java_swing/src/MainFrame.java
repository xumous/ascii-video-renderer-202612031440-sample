// 徐某 ASCII 视频工坊 · Java Swing 主窗口与导出对话框
// 功能：打开/拖入视频或图片、播放（含声音）、实时调列数/帧率/音量/背景、
//       导出字符视频（长视频不断尾）、导出当前帧 PNG/TXT。

import java.awt.*; // AWT
import java.awt.datatransfer.DataFlavor; // 拖放
import java.awt.dnd.*; // 拖放
import java.awt.event.*; // 事件
import java.awt.image.BufferedImage; // 位图
import java.io.File; // 文件
import java.nio.charset.StandardCharsets; // 编码
import java.nio.file.Files; // 文件
import java.nio.file.Path; // 路径
import java.util.List; // 集合
import java.util.concurrent.atomic.AtomicBoolean; // 取消
import java.util.concurrent.atomic.AtomicInteger; // 会话号
import java.util.concurrent.atomic.AtomicReference; // 帧引用
import javax.imageio.ImageIO; // 保存
import javax.swing.*; // Swing
import javax.swing.border.EmptyBorder; // 边距

/**
 * 主窗口。
 */
public class MainFrame extends JFrame { // 继承 JFrame
    static final Color BG = new Color(16, 18, 22), PANEL = new Color(20, 24, 29), ACCENT = new Color(46, 230, 168), MUTED = new Color(136, 148, 162); // 配色
    final Canvas canvas = new Canvas(); // 画布
    final JLabel status = new JLabel("等待打开文件"); // 状态
    final JLabel timeLabel = new JLabel("00:00 / 00:00"); // 时间
    final JSlider cols = new JSlider(10, 800, 300); // 列数
    final JSpinner fps = new JSpinner(new SpinnerNumberModel(24, 1, 60, 1)); // 帧率
    final JSlider volume = new JSlider(0, 100, 80); // 音量
    final JCheckBox fill = new JCheckBox("填充字符格背景", true); // 背景
    final JComboBox<String> encoder = new JComboBox<>(new String[]{"auto", "nvenc", "qsv", "amf", "cpu"}); // 编码器
    final JComboBox<String> quality = new JComboBox<>(new String[]{"高质量", "标准", "小体积"}); // 质量
    final JCheckBox mkv = new JCheckBox("MKV 封装"), hevc = new JCheckBox("HEVC"), audio = new JCheckBox("保留音频", true); // 开关
    final JSlider seek = new JSlider(0, 1000, 0); // 进度
    final JLabel colsVal = new JLabel("300"), fpsVal = new JLabel("24"); // 数值
    final AtomicInteger token = new AtomicInteger(); // 会话
    final AtomicReference<BufferedImage> pending = new AtomicReference<>(); // 待显示
    XuEngine.MediaInfo info = new XuEngine.MediaInfo(); // 元信息
    String path = ""; // 当前文件
    boolean isVideo, playing; // 状态
    double pos, base;
    long t0; // 位置与计时
    Process decoder, audioProc; // 进程
    Thread reader; // 读帧线程
    volatile byte[] lastRgb; // 最近网格
    int lastCols, lastRows; // 最近尺寸
    Timer uiTimer, debounce; // 定时器

    public MainFrame() { // 构造
        super("徐某 ASCII 视频工坊 v1.0"); // 标题
        setDefaultCloseOperation(EXIT_ON_CLOSE); // 关闭退出
        setSize(1280, 800); // 尺寸
        setMinimumSize(new Dimension(1000, 640)); // 最小
        getContentPane().setBackground(BG); // 背景
        setLayout(new BorderLayout()); // 布局
        buildMenu(); // 菜单
        add(buildToolbar(), BorderLayout.NORTH); // 工具条
        add(canvas, BorderLayout.CENTER); // 画布
        add(buildSidebar(), BorderLayout.EAST); // 右侧
        add(buildSouth(), BorderLayout.SOUTH); // 底部
        enableDrop(); // 拖放

        uiTimer = new Timer(40, e -> swapFrame()); // 换帧
        uiTimer.start(); // 启动
        debounce = new Timer(160, e -> {
            debounce.stop();
            applyColumns();
        }); // 防抖
        debounce.setRepeats(false); // 单次
        new Timer(200, e -> {
            if (playing) {
                pos = position();
                if (info.duration > 0) seek.setValue((int) Math.min(1000, pos / info.duration * 1000));
                updateTime();
            }
        }).start(); // 进度刷新
    }

    static JMenuItem item(String text, ActionListener l) {
        JMenuItem i = new JMenuItem(text);
        i.addActionListener(l);
        return i;
    } // 菜单项

    static JButton btn(String text, ActionListener l) { // 按钮
        JButton b = new JButton(text); // 创建
        b.setFocusPainted(false); // 无焦点框
        b.setBackground(new Color(32, 40, 48)); // 背景
        b.setForeground(new Color(220, 220, 220)); // 文字
        b.addActionListener(l); // 事件
        return b; // 返回
    }

    static void styleSlider(JSlider s) {
        s.setBackground(PANEL);
        s.setForeground(new Color(220, 220, 220));
        s.setMaximumSize(new Dimension(270, 40));
    } // 滑块样式

    static JPanel row(String text, JLabel value) { // 标签行
        JPanel p = new JPanel(new BorderLayout()); // 布局
        p.setBackground(PANEL); // 背景
        p.setMaximumSize(new Dimension(270, 24)); // 高
        JLabel l = new JLabel(text);
        l.setForeground(MUTED); // 标签
        value.setForeground(ACCENT); // 数值色
        p.add(l, BorderLayout.WEST);
        p.add(value, BorderLayout.EAST); // 添加
        return p; // 返回
    }

    static JPanel group(String title) { // 分组
        JPanel p = new JPanel(); // 容器
        p.setLayout(new BoxLayout(p, BoxLayout.Y_AXIS)); // 纵向
        p.setBackground(PANEL); // 背景
        p.setBorder(BorderFactory.createTitledBorder(BorderFactory.createLineBorder(new Color(40, 50, 60)), title, 0, 0, null, ACCENT)); // 边框标题
        p.setAlignmentX(LEFT_ALIGNMENT); // 对齐
        p.setMaximumSize(new Dimension(290, 400)); // 最大
        return p; // 返回
    }

    static JCheckBox check(JCheckBox c, ActionListener l) {
        c.setBackground(PANEL);
        c.setForeground(new Color(220, 220, 220));
        if (l != null) c.addActionListener(l);
        return c;
    } // 复选框

    static String fmt(double s) {
        int v = Math.max(0, (int) s);
        return String.format("%02d:%02d", v / 60, v % 60);
    } // 格式

    void buildMenu() { // 菜单
        JMenuBar bar = new JMenuBar(); // 菜单栏
        bar.setBackground(PANEL); // 背景
        JMenu file = new JMenu("文件"); // 文件
        file.add(item("打开…", e -> openDialog())); // 打开
        file.add(item("导出字符视频…", e -> exportDialog())); // 导出
        file.add(item("导出当前帧 PNG…", e -> savePng())); // PNG
        file.add(item("导出当前帧 TXT…", e -> saveTxt())); // TXT
        file.addSeparator(); // 分隔
        file.add(item("退出", e -> dispose())); // 退出
        JMenu play = new JMenu("播放"); // 播放
        play.add(item("播放 / 暂停", e -> togglePlay())); // 切换
        play.add(item("停止", e -> stop())); // 停止
        JMenu help = new JMenu("帮助"); // 帮助
        help.add(item("关于", e -> about())); // 关于
        bar.add(file);
        bar.add(play);
        bar.add(help); // 加入
        setJMenuBar(bar); // 设置
    }

    JPanel buildToolbar() { // 工具条
        JPanel p = new JPanel(new FlowLayout(FlowLayout.LEFT, 6, 6)); // 流式
        p.setBackground(PANEL); // 背景
        p.add(btn("打开", e -> openDialog())); // 打开
        p.add(btn("播放/暂停", e -> togglePlay())); // 播放
        p.add(btn("停止", e -> stop())); // 停止
        p.add(btn("导出视频", e -> exportDialog())); // 导出
        p.add(btn("导出PNG", e -> savePng())); // PNG
        p.add(btn("导出TXT", e -> saveTxt())); // TXT
        JLabel tip = new JLabel("把视频拖入窗口即可播放 · 默认 300 列 / 24 fps"); // 提示
        tip.setForeground(MUTED); // 颜色
        p.add(tip); // 添加
        return p; // 返回
    }

    JPanel buildSidebar() { // 右侧面板
        JPanel p = new JPanel(); // 容器
        p.setLayout(new BoxLayout(p, BoxLayout.Y_AXIS)); // 纵向
        p.setBackground(PANEL); // 背景
        p.setBorder(new EmptyBorder(8, 8, 8, 8)); // 边距
        p.setPreferredSize(new Dimension(306, 0)); // 宽

        JPanel g1 = group("字符设置"); // 第一组
        g1.add(row("字符列数", colsVal)); // 标题
        styleSlider(cols); // 滑块样式
        cols.addChangeListener(e -> {
            colsVal.setText(String.valueOf(cols.getValue()));
            debounce.restart();
        }); // 防抖
        g1.add(cols); // 添加
        g1.add(row("刷新帧率", fpsVal)); // 帧率
        fps.setMaximumSize(new Dimension(90, 28)); // 大小
        fps.addChangeListener(e -> {
            fpsVal.setText(String.valueOf(fps.getValue()));
            if (playing) startPlay(position());
        }); // 立即生效
        g1.add(fps); // 添加
        g1.add(check(fill, e -> redrawLast())); // 背景
        p.add(g1); // 添加

        JPanel g2 = group("导出设置"); // 第二组
        encoder.setMaximumSize(new Dimension(270, 30)); // 大小
        quality.setSelectedIndex(1); // 默认标准
        quality.setMaximumSize(new Dimension(270, 30)); // 大小
        g2.add(encoder);
        g2.add(quality); // 添加
        g2.add(check(mkv, null));
        g2.add(check(hevc, null));
        g2.add(check(audio, null)); // 开关
        p.add(g2); // 添加
        JLabel note = new JLabel("<html>长视频导出：音频自动补长，结束时校验帧数；帧数不足会明确报错，不再假报完成；同名输出自动改名，绝不覆盖旧文件。</html>"); // 说明
        note.setForeground(MUTED); // 颜色
        note.setAlignmentX(LEFT_ALIGNMENT); // 对齐
        p.add(note); // 添加
        p.add(Box.createVerticalGlue()); // 占位
        return p; // 返回
    }

    JPanel buildSouth() { // 底部
        JPanel wrap = new JPanel(new BorderLayout()); // 外层
        wrap.setBackground(PANEL); // 背景
        JPanel t = new JPanel(new BorderLayout(8, 0)); // 控制
        t.setBackground(PANEL); // 背景
        t.setBorder(new EmptyBorder(6, 10, 6, 10)); // 边距
        seek.setBackground(PANEL); // 背景
        seek.addChangeListener(e -> {
            if (!seek.getValueIsAdjusting()) jumpTo(seek.getValue() / 1000.0 * info.duration);
        }); // 松开跳转
        t.add(seek, BorderLayout.CENTER); // 进度
        JPanel right = new JPanel(new FlowLayout(FlowLayout.RIGHT, 8, 0)); // 右侧
        right.setBackground(PANEL); // 背景
        JLabel vol = new JLabel("音量");
        vol.setForeground(MUTED); // 标签
        volume.setPreferredSize(new Dimension(110, 26));
        volume.setBackground(PANEL); // 音量
        volume.addChangeListener(e -> {
            if (playing) restartAudio(position());
        }); // 立即生效
        timeLabel.setForeground(MUTED); // 时间色
        right.add(vol);
        right.add(volume);
        right.add(timeLabel); // 添加
        t.add(right, BorderLayout.EAST); // 右
        wrap.add(t, BorderLayout.CENTER); // 加入
        JPanel st = new JPanel(new BorderLayout()); // 状态
        st.setBackground(new Color(14, 17, 20)); // 背景
        status.setForeground(MUTED);
        status.setBorder(new EmptyBorder(4, 10, 4, 10)); // 状态
        JLabel sign = new JLabel("徐某 · 249050433");
        sign.setForeground(Color.DARK_GRAY);
        sign.setBorder(new EmptyBorder(4, 10, 4, 14)); // 署名
        st.add(status, BorderLayout.WEST);
        st.add(sign, BorderLayout.EAST); // 添加
        wrap.add(st, BorderLayout.SOUTH); // 加入
        return wrap; // 返回
    }

    void enableDrop() { // 拖放
        new DropTarget(this, new DropTargetAdapter() { // 监听
            public void drop(DropTargetDropEvent e) { // 放下
                try { // 解析
                    e.acceptDrop(DnDConstants.ACTION_COPY); // 接受
                    @SuppressWarnings("unchecked") List<File> files = (List<File>) e.getTransferable().getTransferData(DataFlavor.javaFileListFlavor); // 文件
                    if (!files.isEmpty()) openPath(files.get(0).getAbsolutePath()); // 打开
                } catch (Exception ex) { /* 忽略 */ }
            }
        });
    }

    void setStatus(String s) {
        status.setText(s);
    } // 状态

    void updateTime() {
        timeLabel.setText(fmt(pos) + " / " + fmt(info.duration));
    } // 时间

    double position() {
        return playing ? Math.min(info.duration > 0 ? info.duration : 1e9, base + (System.currentTimeMillis() - t0) / 1000.0) : pos;
    } // 位置

    void openDialog() { // 打开
        JFileChooser c = new JFileChooser(); // 选择器
        c.setFileFilter(new javax.swing.filechooser.FileNameExtensionFilter("视频/图片", "mp4", "mkv", "avi", "mov", "webm", "flv", "ts", "m4v", "gif", "png", "jpg", "jpeg", "bmp", "webp")); // 过滤
        if (c.showOpenDialog(this) == JFileChooser.APPROVE_OPTION)
            openPath(c.getSelectedFile().getAbsolutePath()); // 打开
    }

    void openPath(String p) { // 打开媒体
        try { // 捕获
            if (!new File(p).isFile()) {
                JOptionPane.showMessageDialog(this, "文件不存在：" + p);
                return;
            } // 校验
            stop(); // 先停
            path = p; // 记录
            String low = p.toLowerCase(); // 小写
            isVideo = !(low.endsWith(".png") || low.endsWith(".jpg") || low.endsWith(".jpeg") || low.endsWith(".bmp") || low.endsWith(".gif") || low.endsWith(".webp")); // 类型
            setTitle(new File(p).getName() + " - 徐某 ASCII 视频工坊 v1.0"); // 标题
            info = XuEngine.probe(p); // 探测
            if (!isVideo) info.duration = 0; // 图片
            if (info.width <= 0) {
                JOptionPane.showMessageDialog(this, info.error, "无法打开", JOptionPane.ERROR_MESSAGE);
                return;
            } // 失败
            seek.setValue(0);
            pos = 0;
            base = 0;
            updateTime(); // 归零
            if (isVideo) {
                startPlay(0);
                setStatus("正在播放 " + new File(p).getName() + " · " + info.width + "x" + info.height + " · " + cols.getValue() + " 列");
            } // 视频
            else {
                showGrid(XuEngine.decodeFrame(p, cols.getValue(), XuEngine.cellRows(info.width, info.height, cols.getValue()), 0));
                setStatus("静态图片：" + new File(p).getName());
            } // 图片
        } catch (Exception e) {
            JOptionPane.showMessageDialog(this, e.getMessage(), "打开失败", JOptionPane.ERROR_MESSAGE);
        } // 失败
    }

    int videoRows() {
        return XuEngine.cellRows(info.width, info.height, cols.getValue());
    } // 行数

    void startPlay(double start) { // 播放
        killProcs(); // 清旧
        int tk = token.incrementAndGet(); // 新会话
        playing = true;
        base = start;
        t0 = System.currentTimeMillis();
        pos = start; // 状态
        String ff = XuEngine.findFfmpeg(); // ffmpeg
        if (ff.isEmpty()) {
            JOptionPane.showMessageDialog(this, "未找到 ffmpeg");
            playing = false;
            return;
        } // 无工具
        int c = cols.getValue(), r = videoRows(), f = (int) fps.getValue(); // 参数
        java.util.ArrayList<String> args = new java.util.ArrayList<>(java.util.Arrays.asList("-hide_banner", "-nostdin", "-v", "error")); // 基础
        if (start > 0) {
            args.add("-ss");
            args.add(String.format(java.util.Locale.ROOT, "%.3f", start));
        } // 跳转
        args.addAll(java.util.Arrays.asList("-i", path, "-map", "0:v:0", "-an", "-vf", "scale=" + c + ":" + r + ":flags=bilinear,fps=" + f, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")); // 解码
        try {
            ProcessBuilder pb = new ProcessBuilder(args);
            pb.command().add(0, ff);
            pb.redirectError(ProcessBuilder.Redirect.DISCARD);
            decoder = pb.start();
        } catch (Exception e) {
            JOptionPane.showMessageDialog(this, e.getMessage());
            playing = false;
            return;
        } // 启动
        startAudio(start); // 音频
        int frameBytes = c * r * 3; // 帧大小
        reader = new Thread(() -> readFrames(tk, frameBytes, c, r));
        reader.setDaemon(true);
        reader.start(); // 读取
    }

    void readFrames(int tk, int frameBytes, int c, int r) { // 读帧
        Process p = decoder;
        if (p == null) return; // 进程
        byte[] buf = new byte[frameBytes]; // 缓冲
        try { // 读取
            java.io.InputStream in = p.getInputStream(); // 输入
            while (token.get() == tk) { // 会话有效
                int got = 0; // 已读
                while (got < frameBytes) {
                    int n = in.read(buf, got, frameBytes - got);
                    if (n <= 0) break;
                    got += n;
                } // 读满
                if (got < frameBytes) break; // 结束
                lastRgb = buf.clone();
                lastCols = c;
                lastRows = r; // 记住
                pending.set(XuEngine.render(lastRgb, c, r, fill.isSelected())); // 渲染
            }
        } catch (Exception e) { /* 中断 */ }
        if (token.get() == tk) SwingUtilities.invokeLater(() -> {
            playing = false;
            setStatus("播放结束");
            killProcs();
        }); // 结束
    }

    void startAudio(double start) { // 音频
        if (volume.getValue() <= 0) return; // 静音
        String fp = XuEngine.findTool("ffplay");
        if (fp.isEmpty()) return; // 没有则静音
        java.util.ArrayList<String> args = new java.util.ArrayList<>(java.util.Arrays.asList("-hide_banner", "-v", "error", "-nodisp", "-autoexit", "-volume", String.valueOf(volume.getValue()))); // 基础
        if (start > 0) {
            args.add("-ss");
            args.add(String.format(java.util.Locale.ROOT, "%.3f", start));
        } // 跳转
        args.add(path); // 文件
        try {
            ProcessBuilder pb = new ProcessBuilder(args);
            pb.command().add(0, fp);
            pb.redirectError(ProcessBuilder.Redirect.DISCARD);
            pb.redirectOutput(ProcessBuilder.Redirect.DISCARD);
            audioProc = pb.start();
        } catch (Exception e) {
            audioProc = null;
        } // 启动
    }

    void restartAudio(double start) {
        if (audioProc != null) audioProc.destroyForcibly();
        audioProc = null;
        if (playing) startAudio(start);
    } // 重启

    void swapFrame() {
        BufferedImage b = pending.getAndSet(null);
        if (b != null) canvas.setImage(b);
    } // 换帧

    void showGrid(byte[] rgb) {
        lastRgb = rgb;
        lastCols = cols.getValue();
        lastRows = XuEngine.cellRows(info.width, info.height, lastCols);
        canvas.setImage(XuEngine.render(rgb, lastCols, lastRows, fill.isSelected()));
    } // 显示

    void redrawLast() {
        if (lastRgb != null) canvas.setImage(XuEngine.render(lastRgb, lastCols, lastRows, fill.isSelected()));
    } // 重绘

    void applyColumns() {
        if (path.isEmpty()) return;
        if (playing) {
            startPlay(position());
            return;
        }
        try {
            showGrid(XuEngine.decodeFrame(path, cols.getValue(), videoRows(), isVideo ? pos : 0));
        } catch (Exception e) { /* 忽略 */ }
    } // 应用列数

    void togglePlay() {
        if (!isVideo || path.isEmpty()) return;
        if (playing) {
            pos = position();
            playing = false;
            token.incrementAndGet();
            killProcs();
            setStatus("已暂停于 " + String.format("%.1f", pos) + "s");
        } else {
            startPlay(pos);
            setStatus("正在播放");
        }
    } // 切换

    void stop() {
        playing = false;
        token.incrementAndGet();
        killProcs();
        pos = 0;
        base = 0;
        seek.setValue(0);
        updateTime();
        setStatus("已停止");
    } // 停止

    void killProcs() {
        if (decoder != null) decoder.destroyForcibly();
        if (audioProc != null) audioProc.destroyForcibly();
        decoder = null;
        audioProc = null;
    } // 结束进程

    void jumpTo(double t) {
        if (path.isEmpty() || !isVideo) return;
        pos = t;
        if (playing) startPlay(t);
        else try {
            showGrid(XuEngine.decodeFrame(path, cols.getValue(), videoRows(), t));
        } catch (Exception e) { /* 忽略 */ }
        updateTime();
    } // 跳转

    void savePng() { // 保存 PNG
        BufferedImage img = canvas.getImage();
        if (img == null) {
            JOptionPane.showMessageDialog(this, "请先打开视频或图片");
            return;
        } // 校验
        JFileChooser c = new JFileChooser();
        c.setSelectedFile(new File("xyx-ascii.png")); // 选择
        if (c.showSaveDialog(this) == JFileChooser.APPROVE_OPTION) try {
            XuEngine.savePng(img, c.getSelectedFile().getAbsolutePath());
            setStatus("已保存：" + c.getSelectedFile());
        } catch (Exception e) {
            JOptionPane.showMessageDialog(this, e.getMessage(), "保存失败", JOptionPane.ERROR_MESSAGE);
        } // 保存
    }

    void saveTxt() { // 保存 TXT
        if (lastRgb == null) {
            JOptionPane.showMessageDialog(this, "请先打开视频或图片");
            return;
        } // 校验
        JFileChooser c = new JFileChooser();
        c.setSelectedFile(new File("xyx-ascii.txt")); // 选择
        if (c.showSaveDialog(this) == JFileChooser.APPROVE_OPTION) try {
            Files.writeString(c.getSelectedFile().toPath(), XuEngine.textArt(lastRgb, lastCols, lastRows), StandardCharsets.UTF_8);
            setStatus("已导出文本：" + c.getSelectedFile());
        } catch (Exception e) {
            JOptionPane.showMessageDialog(this, e.getMessage(), "保存失败", JOptionPane.ERROR_MESSAGE);
        } // 写
    }

    void exportDialog() {
        if (!isVideo || path.isEmpty()) {
            JOptionPane.showMessageDialog(this, "请先打开一个视频文件");
            return;
        }
        new ExportDialog(this, path, cols.getValue(), (int) fps.getValue(), fill.isSelected()).setVisible(true);
    } // 导出

    void about() {
        JOptionPane.showMessageDialog(this, "徐某 ASCII 视频工坊 v1.0\n\n把视频/图片实时转成彩色字符画，并用 FFmpeg 导出字符视频。\n\n特点：\n· 4x8 字符格 + 48 级抗锯齿梯度，画面比例不变\n· GPU 编码自动探测，失败回退 CPU\n· 长视频导出修复：音频补帧、帧数校验、绝不覆盖同名文件\n\n署名：徐某 · 249050433", "关于", JOptionPane.INFORMATION_MESSAGE);
    } // 关于

    /**
     * 自绘画布：等比缩放、黑底、最近邻。
     */
    static class Canvas extends JPanel { // 画布
        private BufferedImage img; // 图像

        Canvas() {
            setBackground(Color.BLACK);
        } // 构造

        BufferedImage getImage() {
            return img;
        } // 获取

        void setImage(BufferedImage b) {
            img = b;
            repaint();
        } // 设置

        @Override
        protected void paintComponent(Graphics g) { // 绘制
            super.paintComponent(g); // 背景
            if (img == null) return; // 无图
            double s = Math.min(getWidth() / (double) img.getWidth(), getHeight() / (double) img.getHeight()); // 比例
            int w = Math.max(1, (int) (img.getWidth() * s)), h = Math.max(1, (int) (img.getHeight() * s)); // 尺寸
            int x = (getWidth() - w) / 2, y = (getHeight() - h) / 2; // 居中
            ((Graphics2D) g).setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_NEAREST_NEIGHBOR); // 像素感
            g.drawImage(img, x, y, w, h, null); // 绘制
        }
    }
}

/**
 * 导出对话框。
 */
class ExportDialog extends JDialog { // 对话框
    final XuEngine.Config cfg = new XuEngine.Config(); // 配置
    final JProgressBar bar = new JProgressBar(0, 100); // 进度
    final JLabel msg = new JLabel("准备导出"); // 文本
    final AtomicBoolean cancel = new AtomicBoolean(false); // 取消
    String result = ""; // 结果

    ExportDialog(JFrame owner, String input, int cols, int fps, boolean fill) { // 构造
        super(owner, "导出字符视频", true); // 模态
        setSize(480, 430);
        setLocationRelativeTo(owner); // 尺寸
        getContentPane().setBackground(new Color(20, 24, 29)); // 背景
        setLayout(new BorderLayout(10, 10)); // 布局
        JPanel form = new JPanel(new GridLayout(0, 2, 8, 8)); // 表单
        form.setBackground(new Color(20, 24, 29));
        form.setBorder(new EmptyBorder(12, 12, 0, 12)); // 样式
        JSpinner sc = new JSpinner(new SpinnerNumberModel(cols, 10, 800, 1)); // 列
        JSpinner sf = new JSpinner(new SpinnerNumberModel(fps, 1, 60, 1)); // 帧率
        JComboBox<String> enc = new JComboBox<>(new String[]{"auto", "nvenc", "qsv", "amf", "cpu"}); // 编码
        JComboBox<String> q = new JComboBox<>(new String[]{"高质量", "标准", "小体积"});
        q.setSelectedIndex(1); // 质量
        JTextField out = new JTextField(new File(input).getParent() + File.separator + stripExt(new File(input).getName()) + "_ascii.mp4"); // 输出
        JCheckBox mkv = new JCheckBox("MKV"), hevc = new JCheckBox("HEVC"), audio = new JCheckBox("保留音频", true), fl = new JCheckBox("填充背景", fill); // 开关
        form.add(label("字符列数"));
        form.add(sc); // 添加
        form.add(label("帧率"));
        form.add(sf); // 添加
        form.add(label("编码器"));
        form.add(enc); // 添加
        form.add(label("质量"));
        form.add(q); // 添加
        form.add(label("输出文件"));
        form.add(out); // 添加
        JPanel opts = new JPanel(new FlowLayout(FlowLayout.LEFT, 6, 0));
        opts.setBackground(new Color(20, 24, 29)); // 开关
        for (JCheckBox c : new JCheckBox[]{mkv, hevc, audio, fl}) {
            c.setBackground(new Color(20, 24, 29));
            c.setForeground(new Color(220, 220, 220));
            opts.add(c);
        } // 样式
        form.add(label("选项"));
        form.add(opts); // 添加
        add(form, BorderLayout.NORTH); // 加入
        bar.setStringPainted(false); // 文本
        msg.setForeground(new Color(136, 148, 162)); // 颜色
        JPanel center = new JPanel(new BorderLayout(4, 4));
        center.setBackground(new Color(20, 24, 29));
        center.setBorder(new EmptyBorder(0, 12, 0, 12)); // 中间
        center.add(bar, BorderLayout.NORTH);
        center.add(msg, BorderLayout.CENTER); // 添加
        add(center, BorderLayout.CENTER); // 加入
        JPanel btns = new JPanel(new FlowLayout(FlowLayout.RIGHT));
        btns.setBackground(new Color(20, 24, 29)); // 按钮
        JButton start = new JButton("开始导出"), close = new JButton("关闭"); // 按钮
        start.setBackground(new Color(46, 230, 168));
        start.setForeground(Color.BLACK); // 主色
        btns.add(close);
        btns.add(start);
        add(btns, BorderLayout.SOUTH); // 添加
        close.addActionListener(e -> {
            cancel.set(true);
            dispose();
        }); // 关闭
        start.addActionListener(e -> { // 开始
            start.setEnabled(false); // 防重复
            cfg.input = input;
            cfg.output = out.getText();
            cfg.columns = (int) sc.getValue();
            cfg.fps = (int) sf.getValue(); // 参数
            cfg.encoder = (String) enc.getSelectedItem();
            cfg.quality = q.getSelectedIndex(); // 参数
            cfg.mkv = mkv.isSelected();
            cfg.hevc = hevc.isSelected();
            cfg.audio = audio.isSelected();
            cfg.fill = fl.isSelected(); // 开关
            cfg.ffmpeg = XuEngine.findFfmpeg(); // 工具
            new SwingWorker<Object[], Void>() { // 后台
                protected Object[] doInBackground() {
                    return XuEngine.export(cfg, (a, b, c) -> SwingUtilities.invokeLater(() -> {
                        bar.setValue(b > 0 ? (int) Math.min(100, a * 100.0 / b) : 0);
                        msg.setText(c);
                    }), cancel);
                } // 执行

                protected void done() { // 完成
                    try { // 取结果
                        Object[] r = get();
                        boolean ok = (Boolean) r[0];
                        String text = (String) r[1]; // 结果
                        bar.setValue(ok ? 100 : 0);
                        msg.setText(text);
                        start.setEnabled(true); // 界面
                        if (ok) {
                            result = text;
                            JOptionPane.showMessageDialog(ExportDialog.this, text, "导出完成", JOptionPane.INFORMATION_MESSAGE);
                            dispose();
                        } // 成功
                        else
                            JOptionPane.showMessageDialog(ExportDialog.this, text, "导出失败", JOptionPane.ERROR_MESSAGE); // 失败
                    } catch (Exception ex) {
                        JOptionPane.showMessageDialog(ExportDialog.this, ex.getMessage(), "导出失败", JOptionPane.ERROR_MESSAGE);
                        start.setEnabled(true);
                    } // 异常
                }
            }.execute(); // 启动
        });
    }

    static JLabel label(String s) {
        JLabel l = new JLabel(s);
        l.setForeground(new Color(136, 148, 162));
        return l;
    } // 标签

    static String stripExt(String n) {
        int i = n.lastIndexOf('.');
        return i > 0 ? n.substring(0, i) : n;
    } // 去扩展
}
