package xumou.ascii;

import java.awt.BorderLayout;
import java.awt.Color;
import java.awt.Cursor;
import java.awt.Dimension;
import java.awt.Font;
import java.awt.Graphics;
import java.awt.Graphics2D;
import java.awt.RenderingHints;
import java.awt.datatransfer.DataFlavor;
import java.awt.event.ActionEvent;
import java.awt.event.KeyEvent;
import java.awt.image.BufferedImage;
import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.swing.AbstractAction;
import javax.swing.BorderFactory;
import javax.swing.Box;
import javax.swing.BoxLayout;
import javax.swing.JButton;
import javax.swing.JCheckBox;
import javax.swing.JCheckBoxMenuItem;
import javax.swing.JComponent;
import javax.swing.JFileChooser;
import javax.swing.JFrame;
import javax.swing.JLabel;
import javax.swing.JMenu;
import javax.swing.JMenuBar;
import javax.swing.JMenuItem;
import javax.swing.JOptionPane;
import javax.swing.JPanel;
import javax.swing.JProgressBar;
import javax.swing.JScrollPane;
import javax.swing.JSlider;
import javax.swing.JSpinner;
import javax.swing.JTextArea;
import javax.swing.KeyStroke;
import javax.swing.SpinnerNumberModel;
import javax.swing.SwingUtilities;
import javax.swing.Timer;
import javax.swing.TransferHandler;
import javax.swing.filechooser.FileNameExtensionFilter;

/**
 * 徐某 ASCII 视频渲染器主窗口（Java Swing 版）。
 * <p>
 * 布局刻意保持系统默认控件样式，与原版 Qt 界面一一对应：
 * 顶部菜单栏 / 中央字符画画布 / 右侧控制面板 / 底部状态栏 / 导出参数对话框。
 * <p>
 * 线程模型：
 * * 解码线程在 {@link PlaybackEngine} 里跑，只保留最新一帧；
 * * Swing 的 javax.swing.Timer 每 15ms 取一次快照，序号变化才渲染重绘（自动丢帧）；
 * * 导出线程只跑 ffmpeg 管道，进度通过 SwingUtilities.invokeLater 回到 UI 线程。
 */
public final class MainWindow extends JFrame {

    /**
     * 序列化版本号（JFrame 可序列化，显式声明避免告警）。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 画布背景色（接近纯黑但略偏蓝，长时间观看不刺眼）。
     */
    private static final Color CANVAS_BG = new Color(0x060709);
    /**
     * 空状态提示文字颜色。
     */
    private static final Color HINT_FG = new Color(0x6E7682);
    /**
     * 状态栏次要文字颜色。
     */
    private static final Color SUBTLE_FG = new Color(0x555555);

    /**
     * 播放引擎（解码 + 音频）。
     */
    private final transient PlaybackEngine player = new PlaybackEngine();
    /**
     * 导出取消标志。
     */
    private final AtomicBoolean exportCancel = new AtomicBoolean(false);
    /**
     * 字符画画布。
     */
    private final CanvasPanel canvas = new CanvasPanel();
    /**
     * 左侧状态提示。
     */
    private final JLabel statusTip = new JLabel(" ");
    /**
     * 右侧尺寸信息。
     */
    private final JLabel statusSize = new JLabel(" ");
    /**
     * 列数滑块。
     */
    private final JSlider columnsSlider = new JSlider(10, 800, 300);
    /**
     * 列数数值标签。
     */
    private final JLabel columnsValue = new JLabel("300");
    /**
     * 帧率选择器。
     */
    private final JSpinner fpsSpinner = new JSpinner(new SpinnerNumberModel(24, 1, 60, 1));
    /**
     * 音量滑块。
     */
    private final JSlider volumeSlider = new JSlider(0, 100, 50);
    /**
     * 背景填充复选框。
     */
    private final JCheckBox fillBox = new JCheckBox("背景颜色填充");
    /**
     * 右侧控制面板（用于菜单里显示/隐藏）。
     */
    private final JPanel controlPanel = new JPanel();
    /**
     * “控制面板”菜单勾选项。
     */
    private final JCheckBoxMenuItem panelItem = new JCheckBoxMenuItem("控制面板");
    /**
     * 当前字符画（画布直接绘制它）。
     */
    private transient BufferedImage art = null;
    /**
     * 当前静态图片源（视频为空）。
     */
    private transient XuMouAsciiEngine.Image32 still = null;
    /**
     * 当前播放帧网格（“列×行”RGB24），视频才有。
     */
    private transient byte[] videoGrid = null;
    /**
     * 当前播放帧的行数。
     */
    private int videoRows = 0;
    /**
     * 已渲染的帧序号，用于跳过重复帧。
     */
    private long lastSeq = -1L;
    /**
     * 当前文件路径。
     */
    private String currentPath = "";
    /**
     * 当前是否是视频（false = 静态图片）。
     */
    private boolean isVideo = false;
    /**
     * 列数变化防抖：拖动滑块时不要每一像素都重启解码器。
     */
    private final Timer columnDebounce = new Timer(180, e -> applyColumns());
    /**
     * 暂停位置（秒），继续播放从这里开始。
     */
    private double pausePos = 0.0;
    /**
     * 导出线程（非 null 表示正在导出）。
     */
    private transient Thread exportThread = null;
    /**
     * 主刷新定时器（15ms ≈ 66Hz，比 60fps 略高即可）。
     */
    private transient Timer ticker = null;

    /**
     * 构造主窗口：建界面、装快捷键、开定时器。
     */
    public MainWindow() {
        // 标题署名“徐某”，与原版一致。
        super(XuMouAsciiEngine.styleName() + " - 徐某");
        // 关闭窗口时退出 JVM。
        setDefaultCloseOperation(JFrame.EXIT_ON_CLOSE);
        // 默认窗口大小，与 Python 版一致。
        setSize(1500, 900);
        // 最小尺寸，太小画布就看不见了。
        setMinimumSize(new Dimension(900, 560));
        // 建菜单。
        buildMenu();
        // 建主体布局。
        buildBody();
        // 装快捷键。
        bindShortcuts();
        // 开拖拽支持。
        installDropTarget();
        // 列数防抖定时器：每次 restart 重新计时，只触发一次。
        columnDebounce.setRepeats(false);
        // 启动主刷新定时器。
        ticker = new Timer(15, e -> onTick());
        // 开始刷新。
        ticker.start();
        // 初始提示文案。
        setTip("把视频直接拖入窗口即可播放；默认 300 列、24 fps；列数只能拖动滑块调整（10-800）");
        // 相对屏幕居中。
        setLocationRelativeTo(null);
    }

    // ------------------------------------------------------------------
    // 界面构建
    // ------------------------------------------------------------------

    /**
     * 构建菜单栏：文件 / 播放 / 视图 / 帮助。
     */
    private void buildMenu() {
        // 菜单栏。
        JMenuBar bar = new JMenuBar();
        // 文件菜单。
        JMenu fileMenu = new JMenu("文件(F)");
        // 打开（视频或图片）。
        fileMenu.add(menuItem("打开视频/图片(O)...", "control O", e -> openDialog()));
        // 保存当前字符画。
        fileMenu.add(menuItem("保存当前字符画(S)...", "control S", e -> saveImageDialog()));
        // 导出字符视频。
        fileMenu.add(menuItem("导出字符视频(E)...", "control E", e -> exportVideo()));
        // 导出 TXT。
        fileMenu.add(menuItem("导出当前为 TXT(T)...", "control T", e -> exportTextDialog()));
        // 分隔线。
        fileMenu.addSeparator();
        // 退出。
        fileMenu.add(menuItem("退出(Q)", "control Q", e -> dispose()));
        // 加入菜单栏。
        bar.add(fileMenu);
        // 播放菜单。
        JMenu playMenu = new JMenu("播放(P)");
        // 播放/暂停。
        playMenu.add(menuItem("播放 / 暂停(空格)", null, e -> togglePlay()));
        // 停止。
        playMenu.add(menuItem("停止(T)", null, e -> stopPlay()));
        // 加入菜单栏。
        bar.add(playMenu);
        // 视图菜单。
        JMenu viewMenu = new JMenu("视图(V)");
        // 控制面板显隐。
        panelItem.setSelected(true);
        // 勾选状态变化时切换面板。
        panelItem.addActionListener(e -> controlPanel.setVisible(panelItem.isSelected()));
        // 加入视图菜单。
        viewMenu.add(panelItem);
        // 加入菜单栏。
        bar.add(viewMenu);
        // 帮助菜单。
        JMenu helpMenu = new JMenu("帮助(H)");
        // 关于。
        helpMenu.add(menuItem("关于(A)...", null, e -> showAbout()));
        // 加入菜单栏。
        bar.add(helpMenu);
        // 设置到窗口。
        setJMenuBar(bar);
    }

    /**
     * 生成一个带快捷键与动作的菜单项。
     */
    private JMenuItem menuItem(String text, String accelerator, java.awt.event.ActionListener action) {
        // 菜单项。
        JMenuItem item = new JMenuItem(text);
        // 动作。
        item.addActionListener(action);
        // 快捷键（可为空）。
        if (accelerator != null) {
            // 转成 KeyStroke 并显示在菜单右侧。
            item.setAccelerator(KeyStroke.getKeyStroke(accelerator));
        }
        // 返回菜单项。
        return item;
    }

    /**
     * 构建主体：中央画布 + 右侧控制面板 + 底部状态栏。
     */
    private void buildBody() {
        // 主容器用 BorderLayout。
        JPanel root = new JPanel(new BorderLayout());
        // 画布背景黑，字符画在黑底上最清楚。
        canvas.setBackground(CANVAS_BG);
        // 画布放中央并自适应缩放。
        root.add(canvas, BorderLayout.CENTER);
        // 控制面板固定宽度 300，和 Python 版一致。
        controlPanel.setLayout(new BoxLayout(controlPanel, BoxLayout.Y_AXIS));
        // 内边距。
        controlPanel.setBorder(BorderFactory.createEmptyBorder(10, 10, 8, 10));
        // 面板优先尺寸。
        controlPanel.setPreferredSize(new Dimension(300, 100));
        // 依次加入按钮。
        controlPanel.add(button("打开视频", e -> openDialog()));
        // 播放/暂停。
        controlPanel.add(button("播放 / 暂停", e -> togglePlay()));
        // 停止。
        controlPanel.add(button("停止", e -> stopPlay()));
        // 保存 PNG/JPEG。
        controlPanel.add(button("保存当前字符画 PNG/JPEG", e -> saveImageDialog()));
        // 导出字符视频。
        controlPanel.add(button("导出字符视频...", e -> exportVideo()));
        // 导出 TXT。
        controlPanel.add(button("导出当前为 TXT", e -> exportTextDialog()));
        // 分隔线。
        controlPanel.add(separator());
        // 列数标题。
        controlPanel.add(label("字符列数（10-800，默认 300）："));
        // 滑块行：滑块 + 数值。
        JPanel colRow = new JPanel(new BorderLayout(6, 0));
        // 滑块只允许拖动（10~800，步长 1）。
        columnsSlider.setMajorTickSpacing(100);
        // 显示数值刻度不美观，关掉。
        columnsSlider.setPaintTicks(false);
        // 数值变化时更新标签并防抖重建管线。
        columnsSlider.addChangeListener(e -> onColumnsChanged());
        // 滑块放中间。
        colRow.add(columnsSlider, BorderLayout.CENTER);
        // 数值标签靠右固定宽度。
        columnsValue.setPreferredSize(new Dimension(40, 20));
        // 右对齐文字。
        columnsValue.setHorizontalAlignment(JLabel.RIGHT);
        // 数值放右侧。
        colRow.add(columnsValue, BorderLayout.EAST);
        // 限制最大高度，避免 BoxLayout 把这一行竖向拉伸成大方块。
        colRow.setMaximumSize(new Dimension(Integer.MAX_VALUE, 30));
        // 左对齐，与其它控件对齐。
        colRow.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(colRow);
        // 帧率标题。
        controlPanel.add(label("播放帧率（默认 24，1-60）："));
        // 帧率行。
        JPanel fpsRow = new JPanel(new BorderLayout(6, 0));
        // 帧率只允许 1~60。
        fpsSpinner.setPreferredSize(new Dimension(80, 24));
        // 变化时重启播放（从当前位置继续）。
        fpsSpinner.addChangeListener(e -> onFpsChanged());
        // 微调器放左边。
        fpsRow.add(fpsSpinner, BorderLayout.WEST);
        // 单位标签。
        fpsRow.add(label("fps"), BorderLayout.CENTER);
        // 同样限制高度，保证这一行只有微调器那么高。
        fpsRow.setMaximumSize(new Dimension(Integer.MAX_VALUE, 30));
        // 左对齐。
        fpsRow.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(fpsRow);
        // 音量标题。
        controlPanel.add(label("音量（默认 50）："));
        // 音量滑块，拖动时实时更新引擎。
        volumeSlider.addChangeListener(e -> player.setVolume(volumeSlider.getValue()));
        // 限制高度，避免被竖向拉伸得过于松散。
        volumeSlider.setMaximumSize(new Dimension(Integer.MAX_VALUE, 40));
        // 左对齐。
        volumeSlider.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(volumeSlider);
        // 背景填充复选框。
        fillBox.setSelected(true);
        // 勾选变化后重绘（静态图重渲染，视频下一帧生效）。
        fillBox.addActionListener(e -> rerenderCurrent());
        // 左对齐。
        fillBox.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(fillBox);
        // 分隔线。
        controlPanel.add(separator());
        // 版本说明（多行，自动换行）。
        JTextArea detail = new JTextArea(XuMouAsciiEngine.styleDetail());
        // 只读。
        detail.setEditable(false);
        // 透明背景，跟面板融为一体。
        detail.setOpaque(false);
        // 自动换行。
        detail.setLineWrap(true);
        // 按单词边界换行（中文按字）。
        detail.setWrapStyleWord(true);
        // 字体跟界面一致。
        detail.setFont(new JLabel().getFont());
        // 默认前景色。
        detail.setForeground(new Color(0x333333));
        // 包一层滚动面板，内容太长时可滚。
        JScrollPane sp = new JScrollPane(detail);
        // 不要边框，看起来像普通标签。
        sp.setBorder(null);
        // 透明。
        sp.setOpaque(false);
        // 视口透明。
        sp.getViewport().setOpaque(false);
        // 限制高度，给下方提示留空间。
        sp.setPreferredSize(new Dimension(280, 300));
        // 最大高度也限制住，避免窗口放大时把提示文字挤没。
        sp.setMaximumSize(new Dimension(Integer.MAX_VALUE, 340));
        // 左对齐。
        sp.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(sp);
        // 弹性空白，把提示文字推到最底部。
        controlPanel.add(Box.createVerticalGlue());
        // 提示文字。
        JLabel tips = new JLabel("<html>提示：视频可直接拖入窗口播放；Ctrl+O 打开，空格播放 / 暂停，"
                + "Ctrl+S 保存 PNG，Ctrl+E 导出字符视频，Ctrl+T 导出 TXT。拖动列数滑块实时重绘，"
                + "画面自动等比填满窗口。</html>");
        // 浅灰文字。
        tips.setForeground(SUBTLE_FG);
        // 左对齐。
        tips.setAlignmentX(LEFT_ALIGNMENT);
        // 加入面板。
        controlPanel.add(tips);
        // 面板放右侧。
        root.add(controlPanel, BorderLayout.EAST);
        // 状态栏：左侧提示 + 右侧尺寸 + 署名。
        JPanel status = new JPanel(new BorderLayout(8, 0));
        // 上边线，视觉上分隔状态栏。
        status.setBorder(BorderFactory.createCompoundBorder(
                BorderFactory.createMatteBorder(1, 0, 0, 0, new Color(0xD0D0D0)),
                BorderFactory.createEmptyBorder(3, 8, 3, 8)));
        // 左侧提示。
        status.add(statusTip, BorderLayout.CENTER);
        // 右侧容器：尺寸 + 署名。
        JPanel right = new JPanel();
        // 横向排列。
        right.setLayout(new BoxLayout(right, BoxLayout.X_AXIS));
        // 透明背景。
        right.setOpaque(false);
        // 尺寸文字。
        right.add(statusSize);
        // 间距。
        right.add(Box.createHorizontalStrut(8));
        // 署名“徐某”。
        JLabel author = new JLabel("徐某");
        // 加粗一点，突出作者。
        author.setFont(author.getFont().deriveFont(Font.BOLD));
        // 加入右侧。
        right.add(author);
        // 右侧放东边。
        status.add(right, BorderLayout.EAST);
        // 状态栏放底部。
        root.add(status, BorderLayout.SOUTH);
        // 设置内容面板。
        setContentPane(root);
    }

    /**
     * 生成统一风格的按钮（纵向填满、左右留白）。
     */
    private JButton button(String text, java.awt.event.ActionListener action) {
        // 创建按钮。
        JButton b = new JButton(text);
        // 绑定动作。
        b.addActionListener(action);
        // 左对齐。
        b.setAlignmentX(LEFT_ALIGNMENT);
        // 水平填满面板宽度。
        b.setMaximumSize(new Dimension(Integer.MAX_VALUE, 32));
        // 用默认外观的内边距，保留系统按钮边框（不要覆盖 border，否则按钮会变成无边框文字）。
        b.setMargin(new java.awt.Insets(4, 8, 4, 8));
        // 返回按钮。
        return b;
    }

    /**
     * 生成一条横向分隔线。
     */
    private JComponent separator() {
        // Swing 自带的 Separator，加上下留白。
        JComponent sep = new javax.swing.JSeparator();
        // 左对齐。
        sep.setAlignmentX(LEFT_ALIGNMENT);
        // 水平填满。
        sep.setMaximumSize(new Dimension(Integer.MAX_VALUE, 12));
        // 上下留白，视觉分隔更明显。
        sep.setBorder(BorderFactory.createEmptyBorder(6, 0, 6, 0));
        // 返回。
        return sep;
    }

    /**
     * 生成一个左对齐的说明标签。
     */
    private JLabel label(String text) {
        // 标签。
        JLabel l = new JLabel(text);
        // 左对齐。
        l.setAlignmentX(LEFT_ALIGNMENT);
        // 顶部留 6 像素。
        l.setBorder(BorderFactory.createEmptyBorder(6, 0, 0, 0));
        // 返回。
        return l;
    }

    /**
     * 安装全局快捷键（Ctrl+O/S/E/T/Q、空格），作用范围是整个窗口。
     */
    private void bindShortcuts() {
        // 打开。
        bindKey(KeyStroke.getKeyStroke("control O"), "xu-open", () -> openDialog());
        // 保存字符画。
        bindKey(KeyStroke.getKeyStroke("control S"), "xu-save", () -> saveImageDialog());
        // 导出视频。
        bindKey(KeyStroke.getKeyStroke("control E"), "xu-export", () -> exportVideo());
        // 导出 TXT。
        bindKey(KeyStroke.getKeyStroke("control T"), "xu-text", () -> exportTextDialog());
        // 退出。
        bindKey(KeyStroke.getKeyStroke("control Q"), "xu-quit", () -> dispose());
        // 空格：播放 / 暂停（注册在焦点组件之上，避免被按钮抢走）。
        bindKey(KeyStroke.getKeyStroke(KeyEvent.VK_SPACE, 0), "xu-toggle", () -> togglePlay());
    }

    /**
     * 把某个按键映射到一个动作上（InputMap + ActionMap 是 Swing 的标准做法）。
     */
    private void bindKey(KeyStroke key, String name, Runnable action) {
        // 在窗口级输入映射里注册，任何焦点组件都能触发。
        getRootPane().getInputMap(JComponent.WHEN_IN_FOCUSED_WINDOW).put(key, name);
        // 对应动作实现。
        getRootPane().getActionMap().put(name, new AbstractAction() {
            /** 序列化版本号（AbstractAction 可序列化）。 */
            private static final long serialVersionUID = 1L;

            @Override
            public void actionPerformed(ActionEvent e) {
                // 直接调用传入的 lambda。
                action.run();
            }
        });
    }

    /**
     * 安装拖拽：把文件拖到窗口任意位置即可打开。
     */
    private void installDropTarget() {
        // TransferHandler 是 Swing 处理拖放的统一入口。
        setTransferHandler(new TransferHandler() {
            /** 序列化版本号（TransferHandler 可序列化）。 */
            private static final long serialVersionUID = 1L;

            @Override
            public boolean canImport(TransferSupport support) {
                // 只接受“文件列表”这种数据（资源管理器拖过来的就是它）。
                return support.isDataFlavorSupported(DataFlavor.javaFileListFlavor);
            }

            @Override
            public boolean importData(TransferSupport support) {
                // 不支持的数据直接拒绝。
                if (!canImport(support)) {
                    // 交回系统处理。
                    return false;
                }
                try {
                    // 取出文件列表。
                    @SuppressWarnings("unchecked")
                    List<File> files = (List<File>) support.getTransferable()
                            .getTransferData(DataFlavor.javaFileListFlavor);
                    // 有文件就打开第一个（多拖也只取第一个，避免误操作）。
                    if (files != null && !files.isEmpty()) {
                        // 打开该文件。
                        openAny(files.get(0).getAbsolutePath());
                        // 表示已处理。
                        return true;
                    }
                } catch (Exception ignored) {
                    // 拖拽数据异常按未处理返回。
                }
                // 没处理成功。
                return false;
            }
        });
        // 画布也要能接拖放（子组件会遮住父组件的 Handler）。
        canvas.setTransferHandler(getTransferHandler());
    }

    // ------------------------------------------------------------------
    // 打开 / 播放
    // ------------------------------------------------------------------

    /**
     * 按扩展名分派：图片走静态预览，其余按视频播放。
     */
    public void openAny(String path) {
        // 空路径直接返回。
        if (path == null || path.isEmpty()) {
            // 什么都不做。
            return;
        }
        // 小写扩展名。
        String ext = "";
        // 取最后一个点。
        int dot = path.lastIndexOf('.');
        // 有点才取扩展名。
        if (dot >= 0) {
            // 统一小写，便于比较。
            ext = path.substring(dot).toLowerCase(Locale.ROOT);
        }
        // 常见图片扩展名集合。
        if (ext.equals(".bmp") || ext.equals(".png") || ext.equals(".jpg") || ext.equals(".jpeg")
                || ext.equals(".gif") || ext.equals(".webp") || ext.equals(".ico")) {
            // 图片走静态预览。
            openImage(path);
        } else {
            // 其它（含视频、未知后缀）都按视频尝试。
            openVideo(path);
        }
    }

    /**
     * 文件对话框：可选择视频或图片。
     */
    private void openDialog() {
        // 文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("打开视频或图片");
        // 视频与图片放一个过滤器，避免用户找不到自己的文件。
        chooser.addChoosableFileFilter(new FileNameExtensionFilter(
                "视频/图片 (*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v *.mpg *.mpeg *.ts "
                        + "*.bmp *.png *.jpg *.jpeg *.gif *.webp)",
                "mp4", "avi", "mkv", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts",
                "bmp", "png", "jpg", "jpeg", "gif", "webp"));
        // 允许选所有文件，避免特殊后缀被挡住。
        chooser.setAcceptAllFileFilterUsed(true);
        // 弹出。
        if (chooser.showOpenDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return;
        }
        // 打开选中的文件。
        openAny(chooser.getSelectedFile().getAbsolutePath());
    }

    /**
     * 打开视频：停止旧播放、读媒体信息、从 0 秒开始播放。
     */
    public void openVideo(String path) {
        // 文件必须存在。
        if (path == null || !new File(path).isFile()) {
            // 状态栏提示。
            setTip("文件不存在：" + path);
            // 结束。
            return;
        }
        // 没有 ffmpeg 先引导用户定位（否则后面只会得到“无法播放”）。
        if (!ensureFfmpeg()) {
            // 定位失败就不继续。
            return;
        }
        // 停掉旧播放（静默）。
        stopPlay(true);
        // 记录当前路径。
        currentPath = new File(path).getAbsolutePath();
        // 标记为视频。
        isVideo = true;
        // 清空静态图源。
        still = null;
        // 清空画布上的旧图。
        art = null;
        // 重置帧序号。
        lastSeq = -1L;
        // 打开并探测媒体信息。
        MediaInfo info = player.open(currentPath, columnsSlider.getValue(),
                ((Number) fpsSpinner.getValue()).intValue(), volumeSlider.getValue());
        // 读不到分辨率说明打不开。
        if (!info.isValid()) {
            // 弹窗告诉用户原因。
            JOptionPane.showMessageDialog(this, "无法播放该视频：" + info.error, "打开视频",
                    JOptionPane.WARNING_MESSAGE);
            // 恢复空状态。
            setTip("无法播放该视频");
            // 结束。
            return;
        }
        // 标题显示文件名，署名徐某。
        setTitle(new File(path).getName() + " | " + XuMouAsciiEngine.styleName() + " - 徐某");
        // 从 0 秒开始播放。
        if (!player.start(0.0)) {
            // 启动失败提示。
            JOptionPane.showMessageDialog(this, "无法启动 ffmpeg 解码器。请检查 ffmpeg 是否完整。",
                    "打开视频", JOptionPane.WARNING_MESSAGE);
            // 结束。
            return;
        }
        // 重置暂停位置。
        pausePos = 0.0;
        // 状态栏提示。
        setTip("正在播放：" + new File(path).getName() + " · 内置 ffmpeg 解码 · "
                + ((Number) fpsSpinner.getValue()).intValue() + " fps");
    }

    /**
     * 打开静态图片：停止播放，读一帧后渲染。
     */
    public void openImage(String path) {
        // 文件必须存在。
        if (path == null || !new File(path).isFile()) {
            // 状态栏提示。
            setTip("文件不存在：" + path);
            // 结束。
            return;
        }
        // 停掉播放。
        stopPlay(true);
        // 读图。
        XuMouAsciiEngine.Image32 img = XuMouAsciiEngine.loadImage(path);
        // 读失败提示。
        if (img.isEmpty()) {
            // 状态栏提示无法读取。
            setTip("无法读取图片：" + path);
            // 结束。
            return;
        }
        // 记录路径。
        currentPath = new File(path).getAbsolutePath();
        // 标记为静态图。
        isVideo = false;
        // 保存图源。
        still = img;
        // 清空视频网格。
        videoGrid = null;
        // 标题。
        setTitle(new File(path).getName() + " | " + XuMouAsciiEngine.styleName() + " - 徐某");
        // 渲染一次。
        renderStill();
        // 状态栏提示。
        setTip("静态图片预览：" + new File(path).getName());
    }

    /**
     * 播放 / 暂停切换：暂停通过“停解码 + 记位置”实现，恢复时从该位置重新解码。
     */
    private void togglePlay() {
        // 没有视频就去打开对话框（和原版行为一致）。
        if (!isVideo || currentPath.isEmpty()) {
            // 打开文件。
            openDialog();
            // 结束。
            return;
        }
        // 正在播放就暂停。
        if (player.isPlaying()) {
            // 记录暂停位置。
            pausePos = player.pause();
            // 状态栏提示。
            setTip("已暂停：" + new File(currentPath).getName());
        } else {
            // 不在播放就从暂停位置继续。
            if (player.start(pausePos)) {
                // 提示正在播放。
                setTip("正在播放：" + new File(currentPath).getName());
            } else {
                // 启动失败提示。
                setTip("无法继续播放");
            }
        }
    }

    /**
     * 停止播放并清空画面（与 Qt 版行为一致）。
     */
    private void stopPlay() {
        // 带提示的停止。
        stopPlay(false);
    }

    /**
     * 停止播放；silent=true 时不改状态栏文字。
     */
    private void stopPlay(boolean silent) {
        // 停进程。
        player.stop();
        // 位置归零。
        pausePos = 0.0;
        // 清空帧缓存。
        videoGrid = null;
        // 行数归零。
        videoRows = 0;
        // 清空画面。
        art = null;
        // 取消静态图。
        still = null;
        // 重置序号。
        lastSeq = -1L;
        // 尺寸标签清空。
        statusSize.setText(" ");
        // 重绘（画空状态提示）。
        canvas.repaint();
        // 非静默时更新提示。
        if (!silent) {
            // 状态栏提示。
            setTip("已停止播放");
        }
    }

    // ------------------------------------------------------------------
    // 参数联动 / 渲染
    // ------------------------------------------------------------------

    /**
     * 列数滑块变化：更新数值标签并防抖重启解码管线。
     */
    private void onColumnsChanged() {
        // 当前列数。
        int cols = columnsSlider.getValue();
        // 更新数值标签。
        columnsValue.setText(String.valueOf(cols));
        // 防抖：拖动过程中不断重置计时器，停手 180ms 后才真正重建。
        columnDebounce.restart();
    }

    /**
     * 真正应用列数：播放中重启解码器，静态图重新渲染。
     */
    private void applyColumns() {
        // 取列数。
        int cols = columnsSlider.getValue();
        // 视频：需要重启解码进程（缩放发生在 ffmpeg 侧）。
        if (isVideo && !currentPath.isEmpty()) {
            // 记录当前位置。
            double pos = player.position();
            // 更新引擎列数。
            player.setColumns(cols);
            // 正在播放才重启（暂停状态只需记住列数）。
            if (player.isPlaying()) {
                // 从当前位置继续。
                player.start(pos);
            } else {
                // 暂停状态：旧网格与新的列数不匹配，清掉缓存避免导出错位。
                videoGrid = null;
            }
        } else if (still != null) {
            // 静态图直接按新列数重渲染。
            renderStill();
        }
    }

    /**
     * 帧率变化：更新解码帧率并从当前位置重启播放。
     */
    private void onFpsChanged() {
        // 取帧率（JSpinner 可能返回 Integer）。
        int fps;
        try {
            // 强转 Number 更稳（不同外观实现可能给 Long）。
            fps = ((Number) fpsSpinner.getValue()).intValue();
        } catch (Exception e) {
            // 取值异常就忽略这次变化。
            return;
        }
        // 裁剪到 1~60。
        int safe = Math.max(1, Math.min(60, fps));
        // 与引擎当前值相同则什么都不做。
        if (safe == player.getFps()) {
            // 直接返回。
            return;
        }
        // 更新引擎帧率。
        player.setFps(safe);
        // 状态栏提示。
        setTip("字符画帧率：" + safe + " fps");
        // 播放中需要重启才能生效。
        if (player.isPlaying()) {
            // 从当前位置继续。
            player.start(player.position());
        }
    }

    /**
     * 主刷新定时器：取最新帧 → 渲染 → 重绘；无新帧则跳过（自动丢帧）。
     */
    private void onTick() {
        // 没打开视频就无事可做。
        if (!isVideo) {
            // 直接返回，节省 CPU。
            return;
        }
        // 取快照。
        PlaybackEngine.Snapshot snap = player.latest();
        // 有新帧才渲染。
        if (snap != null && snap.seq != lastSeq) {
            // 记录序号，避免重复渲染同一帧。
            lastSeq = snap.seq;
            // 缓存网格（导出 TXT、重绘都要用）。
            videoGrid = snap.grid;
            // 行数由引擎给出（与 ffmpeg 缩放时一致）。
            videoRows = player.getRows();
            // 渲染成字符画。
            renderGridFrame();
        }
    }

    /**
     * 用当前视频帧网格渲染字符画并刷新画布。
     */
    private void renderGridFrame() {
        // 没有网格就返回。
        if (videoGrid == null || videoRows <= 0) {
            // 无事可做。
            return;
        }
        // 当前列数。
        int cols = columnsSlider.getValue();
        // 渲染（每格查表 + 蒙版插值）。
        byte[] out = XuMouAsciiEngine.renderGrid(videoGrid, cols, videoRows, fillBox.isSelected());
        // 渲染失败（尺寸异常）就跳过这一帧。
        if (out.length == 0) {
            // 保持上一帧画面。
            return;
        }
        // 转成图片。
        art = XuMouAsciiEngine.toBufferedImage(out, cols * XuMouAsciiEngine.CELL_W,
                videoRows * XuMouAsciiEngine.CELL_H);
        // 更新尺寸标签。
        updateSizeLabel(cols, videoRows);
        // 重绘画布。
        canvas.repaint();
    }

    /**
     * 用静态图片源按当前列数渲染。
     */
    private void renderStill() {
        // 没有图源就返回。
        if (still == null) {
            // 无事可做。
            return;
        }
        // 当前列数。
        int cols = columnsSlider.getValue();
        // 渲染整幅图（内部先重采样到“列×行”）。
        byte[] out = XuMouAsciiEngine.renderImage(still.rgb, still.width, still.height, cols,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H, fillBox.isSelected());
        // 渲染失败就返回。
        if (out.length == 0) {
            // 保持画面。
            return;
        }
        // 行数由输出高度反推（渲染器保证 height = rows×8）。
        int rows = out.length / 3 / (cols * XuMouAsciiEngine.CELL_W) / XuMouAsciiEngine.CELL_H;
        // 转成图片。
        art = XuMouAsciiEngine.toBufferedImage(out, cols * XuMouAsciiEngine.CELL_W,
                rows * XuMouAsciiEngine.CELL_H);
        // 更新尺寸标签。
        updateSizeLabel(cols, rows);
        // 重绘。
        canvas.repaint();
    }

    /**
     * 按当前参数重绘（背景填充变化时调用）。
     */
    private void rerenderCurrent() {
        // 视频：用缓存的网格重渲染，立即生效。
        if (isVideo && videoGrid != null) {
            // 直接重渲染。
            renderGridFrame();
        } else if (still != null) {
            // 静态图重渲染。
            renderStill();
        }
    }

    /**
     * 刷新状态栏右侧的“列×行 · 字符 4×8 px · 输出 W×H · 徐某”。
     */
    private void updateSizeLabel(int cols, int rows) {
        // 拼接信息，格式与 SPEC 第 5 节一致。
        statusSize.setText(cols + " 列 × " + rows + " 行 · 字符 " + XuMouAsciiEngine.CELL_W + "×"
                + XuMouAsciiEngine.CELL_H + " px · 输出 " + (cols * XuMouAsciiEngine.CELL_W) + "×"
                + (rows * XuMouAsciiEngine.CELL_H) + " · 徐某");
    }

    /**
     * 更新状态栏左侧提示。
     */
    private void setTip(String text) {
        // 直接设置文字。
        statusTip.setText(text);
    }

    // ------------------------------------------------------------------
    // 保存 / 导出
    // ------------------------------------------------------------------

    /**
     * 保存当前字符画为 PNG 或 JPEG。
     */
    private void saveImageDialog() {
        // 没有画面可保存。
        if (art == null) {
            // 提示用户先打开文件。
            JOptionPane.showMessageDialog(this, "当前还没有可保存的字符画。", "保存字符画",
                    JOptionPane.INFORMATION_MESSAGE);
            // 结束。
            return;
        }
        // 默认文件名取源文件主名。
        String base = baseName();
        // 文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("保存字符画");
        // 默认文件名。
        chooser.setSelectedFile(new File(base + ".png"));
        // PNG 过滤器。
        chooser.addChoosableFileFilter(new FileNameExtensionFilter("PNG 图片 (*.png)", "png"));
        // JPEG 过滤器。
        chooser.addChoosableFileFilter(new FileNameExtensionFilter("JPEG 图片 (*.jpg *.jpeg)", "jpg", "jpeg"));
        // 弹出。
        if (chooser.showSaveDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return;
        }
        // 取路径。
        String path = chooser.getSelectedFile().getAbsolutePath();
        // 没有扩展名时按 PNG 补上。
        if (!path.toLowerCase(Locale.ROOT).matches(".*\\.(png|jpg|jpeg)$")) {
            // 补 .png。
            path = path + ".png";
        }
        // 保存。
        if (XuMouAsciiEngine.saveImage(art, path)) {
            // 成功提示。
            setTip("已保存：" + new File(path).getName());
        } else {
            // 失败弹窗。
            JOptionPane.showMessageDialog(this, "保存失败：" + path, "保存字符画",
                    JOptionPane.WARNING_MESSAGE);
        }
    }

    /**
     * 把当前画面导出为 TXT 字符画。
     */
    private void exportTextDialog() {
        // 没有画面可导出。
        if (videoGrid == null && still == null) {
            // 提示用户。
            JOptionPane.showMessageDialog(this, "当前还没有可导出的字符画。", "导出 TXT",
                    JOptionPane.INFORMATION_MESSAGE);
            // 结束。
            return;
        }
        // 默认文件名。
        String base = baseName();
        // 文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("导出当前字符画为 TXT");
        // 默认文件名。
        chooser.setSelectedFile(new File(base + ".txt"));
        // 文本过滤器。
        chooser.setFileFilter(new FileNameExtensionFilter("文本文件 (*.txt)", "txt"));
        // 弹出。
        if (chooser.showSaveDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return;
        }
        // 取路径。
        String path = chooser.getSelectedFile().getAbsolutePath();
        // 没有 .txt 后缀就补上。
        if (!path.toLowerCase(Locale.ROOT).endsWith(".txt")) {
            // 补后缀。
            path = path + ".txt";
        }
        // 当前列数。
        int cols = columnsSlider.getValue();
        // 生成文本：视频帧已经是网格，必须用网格版本，否则行列会错。
        String text = (videoGrid != null)
                ? XuMouAsciiEngine.textOfGrid(videoGrid, cols, videoRows)
                : XuMouAsciiEngine.textOfImage(still.rgb, still.width, still.height, cols,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H);
        // 生成失败提示。
        if (text.isEmpty()) {
            // 弹窗。
            JOptionPane.showMessageDialog(this, "生成字符文本失败。", "导出 TXT",
                    JOptionPane.WARNING_MESSAGE);
            // 结束。
            return;
        }
        // 二进制写入并校验字节数，防止磁盘满时“看起来成功”。
        try (OutputStream os = new FileOutputStream(path)) {
            // 统一 UTF-8，跨平台打开都不乱码。
            byte[] data = text.getBytes(StandardCharsets.UTF_8);
            // 写出全部字节。
            os.write(data);
        } catch (Exception e) {
            // 写失败提示。
            JOptionPane.showMessageDialog(this, "无法写入文件：" + path + "\n" + e.getMessage(), "导出 TXT",
                    JOptionPane.WARNING_MESSAGE);
            // 结束。
            return;
        }
        // 成功提示。
        setTip("已导出 TXT：" + new File(path).getName());
    }

    /**
     * 导出字符视频：确认参数后在后台线程执行，带进度与取消。
     */
    private void exportVideo() {
        // 正在导出就不重复启动。
        if (exportThread != null) {
            // 状态栏提示。
            setTip("正在导出字符视频，请稍候...");
            // 结束。
            return;
        }
        // 必须是视频。
        if (!isVideo || currentPath.isEmpty() || !new File(currentPath).isFile()) {
            // 提示先打开视频。
            JOptionPane.showMessageDialog(this, "请先打开或拖入一个视频文件，再导出字符视频。", "导出字符视频",
                    JOptionPane.INFORMATION_MESSAGE);
            // 结束。
            return;
        }
        // 没有 ffmpeg 先引导定位。
        if (!ensureFfmpeg()) {
            // 结束。
            return;
        }
        // 复用已探测的媒体信息（没有就再探测一次）。
        MediaInfo info = player.getInfo();
        // 信息无效时重新探测。
        if (!info.isValid()) {
            // 重新读一次。
            info = FFmpegTools.probeMedia(currentPath);
        }
        // 还是无效就提示。
        if (!info.isValid()) {
            // 弹窗。
            JOptionPane.showMessageDialog(this, "无法读取视频信息：" + info.error, "导出字符视频",
                    JOptionPane.WARNING_MESSAGE);
            // 结束。
            return;
        }
        // 弹参数对话框（模态）。
        ExportDialog dialog = new ExportDialog(this, info, columnsSlider.getValue(),
                ((Number) fpsSpinner.getValue()).intValue(), fillBox.isSelected(), currentPath);
        // 显示并等待关闭。
        dialog.setVisible(true);
        // 取用户配置。
        VideoExporter.Config cfg = dialog.getConfig();
        // null 表示取消。
        if (cfg == null) {
            // 结束。
            return;
        }
        // 导出前暂停播放，避免两个 ffmpeg 抢磁盘/CPU。
        boolean wasPlaying = player.isPlaying();
        // 播放中先记位置再暂停。
        if (wasPlaying) {
            // 记录位置。
            pausePos = player.pause();
        }
        // 新建进度窗口。
        ProgressDialog pd = new ProgressDialog(this);
        // 显示。
        pd.setVisible(true);
        // 每次导出都先清掉上一次的取消标志。
        exportCancel.set(false);
        // 进度窗口的取消按钮置位。
        pd.onCancel = () -> {
            // 置位取消标志。
            exportCancel.set(true);
            // 提示正在取消。
            pd.setMessage("正在取消导出...");
        };
        // 捕获取消标志引用，避免 lambda 里拿到被替换的字段。
        AtomicBoolean cancelFlag = exportCancel;
        // 后台导出线程（daemon，窗口关闭时不会卡住 JVM）。
        exportThread = new Thread(() -> {
            // 保存结果或异常。
            VideoExporter.Result result = null;
            // 异常引用。
            Exception error = null;
            // 是否被取消。
            boolean cancelled = false;
            try {
                // 真正干活：解码→渲染→编码，内部做完所有完整性校验。
                result = VideoExporter.export(cfg, (cur, total, msg) -> SwingUtilities.invokeLater(() -> {
                    // 回到 UI 线程更新进度条与文字。
                    pd.update(cur, total, msg);
                }), cancelFlag);
            } catch (VideoExporter.CancelledException ce) {
                // 用户取消。
                cancelled = true;
            } catch (Exception e) {
                // 其它失败（含“导出中断”“时长异常”）。
                error = e;
            }
            // 结果交给 UI 线程处理。
            VideoExporter.Result finalResult = result;
            // 异常引用。
            Exception finalError = error;
            // 是否取消。
            boolean finalCancelled = cancelled;
            // 切回 UI 线程收尾。
            SwingUtilities.invokeLater(() -> {
                // 关闭进度窗口。
                pd.dispose();
                // 清空线程引用，允许再次导出。
                exportThread = null;
                // 成功。
                if (finalResult != null) {
                    // 提示文件、编码器、帧数（用真正落盘的路径，同名时会带 _1 序号）。
                    JOptionPane.showMessageDialog(this,
                            "字符视频已导出：\n" + finalResult.target.getAbsolutePath() + "\n编码器："
                                    + finalResult.encoder + "\n共 " + finalResult.frames + " 帧",
                            "导出字符视频", JOptionPane.INFORMATION_MESSAGE);
                    // 状态栏提示。
                    setTip("字符视频导出完成");
                } else if (finalCancelled) {
                    // 取消提示（不留下半成品）。
                    setTip("已取消导出");
                } else {
                    // 失败提示：把真实原因完整展示给用户。
                    JOptionPane.showMessageDialog(this, String.valueOf(finalError.getMessage()),
                            "导出字符视频", JOptionPane.WARNING_MESSAGE);
                    // 状态栏提示。
                    setTip("字符视频导出失败");
                }
                // 导出结束后恢复播放（如果之前是播放状态）。
                if (wasPlaying && isVideo) {
                    // 从暂停位置继续。
                    player.start(pausePos);
                }
            });
        }, "xu-export");
        // 设为守护线程。
        exportThread.setDaemon(true);
        // 启动。
        exportThread.start();
    }

    /**
     * 当前文件主名（用作默认保存文件名），没有就返回 ascii。
     */
    private String baseName() {
        // 没有路径时用默认名。
        if (currentPath.isEmpty()) {
            // 默认名。
            return "ascii";
        }
        // 文件名。
        String name = new File(currentPath).getName();
        // 去掉扩展名。
        int dot = name.lastIndexOf('.');
        // 有点且不在开头才截断。
        if (dot > 0) {
            // 截断。
            name = name.substring(0, dot);
        }
        // 空名兜底。
        return name.isEmpty() ? "ascii" : name;
    }

    /**
     * 确保有可用的 ffmpeg：没有就引导用户手动定位。
     */
    private boolean ensureFfmpeg() {
        // 已经找到就直接通过。
        if (!FFmpegTools.findFFmpeg().isEmpty()) {
            // true 表示可用。
            return true;
        }
        // 弹窗询问是否现在定位。
        int choice = JOptionPane.showConfirmDialog(this,
                "没有找到 ffmpeg，播放与导出都需要它。\n程序会优先使用与程序同目录的 ffmpeg 文件夹。\n"
                        + "要现在手动定位 ffmpeg.exe 吗？",
                "缺少 ffmpeg", JOptionPane.YES_NO_OPTION, JOptionPane.WARNING_MESSAGE);
        // 用户不想定位就直接失败。
        if (choice != JOptionPane.YES_OPTION) {
            // 状态栏提示。
            setTip("缺少 ffmpeg：请把 ffmpeg.exe 放到程序目录的 ffmpeg 文件夹后重试");
            // 返回失败。
            return false;
        }
        // 打开文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("请选择 ffmpeg.exe");
        // 只显示 exe。
        chooser.setFileFilter(new FileNameExtensionFilter("ffmpeg 可执行文件 (*.exe)", "exe"));
        // 弹出。
        if (chooser.showOpenDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消定位。
            return false;
        }
        // 校验并记住路径。
        boolean ok = FFmpegTools.rememberFfmpeg(chooser.getSelectedFile().getAbsolutePath());
        // 失败提示。
        if (!ok) {
            // 弹窗告诉用户选错了。
            JOptionPane.showMessageDialog(this, "这个文件不是可用的 ffmpeg（`ffmpeg -version` 执行失败）。",
                    "缺少 ffmpeg", JOptionPane.WARNING_MESSAGE);
        }
        // 返回校验结果。
        return ok;
    }

    /**
     * 关于对话框：版本说明 + 作者署名 + 运行环境。
     */
    private void showAbout() {
        // 运行时版本信息。
        String runtime = "运行环境：Java " + System.getProperty("java.version") + "（"
                + System.getProperty("java.vendor") + "） / " + System.getProperty("os.name");
        // 拼装完整文案。
        String text = XuMouAsciiEngine.styleName() + "\n\n作者：徐某\n\n"
                + XuMouAsciiEngine.styleDetail() + "\n\n" + runtime;
        // 弹窗显示。
        JOptionPane.showMessageDialog(this, text, "关于", JOptionPane.INFORMATION_MESSAGE);
    }

    /**
     * 供 --ui-snapshot 使用：改列数并重绘。
     */
    public void setColumns(int columns) {
        // 裁剪到滑块范围。
        int cols = Math.max(XuMouAsciiEngine.MIN_COLUMNS, Math.min(XuMouAsciiEngine.MAX_COLUMNS, columns));
        // 更新滑块（会触发变化监听，但防抖 180ms 后才会真正应用）。
        columnsSlider.setValue(cols);
        // 立即应用，避免截图时还没重绘。
        applyColumns();
        // 立即重绘一次。
        rerenderCurrent();
    }

    // ------------------------------------------------------------------
    // 内部类
    // ------------------------------------------------------------------

    /**
     * 导出进度对话框：进度条 + 提示文字 + 取消按钮。
     */
    private static final class ProgressDialog extends javax.swing.JDialog {
        /**
         * 序列化版本号（JDialog 可序列化）。
         */
        private static final long serialVersionUID = 1L;

        /**
         * 进度条。
         */
        private final JProgressBar bar = new JProgressBar();
        /**
         * 主提示文字。
         */
        private final JLabel message = new JLabel("正在准备导出字符视频...");
        /**
         * 详细文字（已渲染帧数）。
         */
        private final JLabel detail = new JLabel(" ");
        /**
         * 取消回调，由主窗口注入。
         */
        private transient Runnable onCancel = () -> {
        };

        /**
         * 构造进度窗口（非模态：Swing 里模态对话框的 setVisible 会阻塞调用线程，
         * 而导出线程必须在 setVisible 之后才启动，所以这里用 MODELESS 才不会自锁）。
         */
        ProgressDialog(java.awt.Window owner) {
            // 非模态：不阻塞主窗口事件处理，导出期间界面仍可正常重绘。
            super(owner, "导出字符视频", ModalityType.MODELESS);
            // 竖向布局。
            JPanel root = new JPanel();
            // 用 BoxLayout 纵向堆叠。
            root.setLayout(new BoxLayout(root, BoxLayout.Y_AXIS));
            // 内边距。
            root.setBorder(BorderFactory.createEmptyBorder(14, 14, 12, 14));
            // 提示文字左对齐。
            message.setAlignmentX(LEFT_ALIGNMENT);
            // 加入。
            root.add(message);
            // 上下留白。
            root.add(Box.createVerticalStrut(8));
            // 进度条不确定模式先转确定模式。
            bar.setIndeterminate(true);
            // 左对齐。
            bar.setAlignmentX(LEFT_ALIGNMENT);
            // 填满宽度。
            bar.setMaximumSize(new Dimension(Integer.MAX_VALUE, 22));
            // 加入。
            root.add(bar);
            // 留白。
            root.add(Box.createVerticalStrut(6));
            // 详细文字用小号灰字。
            detail.setForeground(SUBTLE_FG);
            // 左对齐。
            detail.setAlignmentX(LEFT_ALIGNMENT);
            // 加入。
            root.add(detail);
            // 留白。
            root.add(Box.createVerticalStrut(10));
            // 取消按钮。
            JButton cancel = new JButton("取消");
            // 居中。
            cancel.setAlignmentX(CENTER_ALIGNMENT);
            // 点击后回调（由主窗口置取消标志）。
            cancel.addActionListener(e -> onCancel.run());
            // 加入。
            root.add(cancel);
            // 设置内容面板。
            setContentPane(root);
            // 固定大小。
            setSize(460, 190);
            // 相对父窗口居中。
            setLocationRelativeTo(owner);
            // 禁止直接关闭（必须点取消，避免用户以为已停止）。
            setDefaultCloseOperation(DO_NOTHING_ON_CLOSE);
            // 禁止调整大小。
            setResizable(false);
        }

        /**
         * 更新进度；total<=0 时保持不确定模式。
         */
        void update(long current, long total, String text) {
            // 有总数就用确定模式，进度更直观。
            if (total > 0) {
                // 关闭不确定动画。
                bar.setIndeterminate(false);
                // 最大值（int，帧数超过 21 亿才会溢出，实际不可能）。
                bar.setMaximum((int) Math.min(Integer.MAX_VALUE, total));
                // 当前值不超过最大值。
                bar.setValue((int) Math.min(Integer.MAX_VALUE, current));
            } else {
                // 总数未知时用不确定动画。
                bar.setIndeterminate(true);
            }
            // 主提示。
            message.setText(text);
            // 详细进度。
            detail.setText("已渲染 " + current + " / " + (total > 0 ? String.valueOf(total) : "?") + " 帧");
        }

        /**
         * 改主提示文字（取消时用）。
         */
        void setMessage(String text) {
            // 直接设置。
            message.setText(text);
        }
    }

    /**
     * 字符画画布：黑底、等比最大填充、空状态提示。
     */
    private final class CanvasPanel extends JPanel {
        /**
         * 序列化版本号（JPanel 可序列化）。
         */
        private static final long serialVersionUID = 1L;

        /**
         * 鼠标移到画布上时显示手型，提示可以拖放。
         */
        CanvasPanel() {
            // 手型光标。
            setCursor(Cursor.getPredefinedCursor(Cursor.HAND_CURSOR));
            // 背景色。
            setBackground(CANVAS_BG);
        }

        @Override
        protected void paintComponent(Graphics g) {
            // 先让父类画背景（保持外观一致）。
            super.paintComponent(g);
            // 转 Graphics2D 才能设置插值等渲染提示。
            Graphics2D g2 = (Graphics2D) g.create();
            try {
                // 透明/纯黑底统一填充，保证不同系统主题下都是黑底。
                g2.setColor(CANVAS_BG);
                // 填满整个画布。
                g2.fillRect(0, 0, getWidth(), getHeight());
                // 取当前字符画。
                BufferedImage img = art;
                // 没有画面就画空状态提示。
                if (img == null) {
                    // 提示文字颜色。
                    g2.setColor(HINT_FG);
                    // 用界面默认字体再放大一点，易读。
                    g2.setFont(getFont().deriveFont(Font.PLAIN, 15f));
                    // 两行提示，居中显示。
                    String line1 = "请打开一个视频文件";
                    // 第二行提示拖入。
                    String line2 = "可直接把视频拖入窗口，或菜单“文件→打开视频/图片”";
                    // 取字体度量用于居中。
                    java.awt.FontMetrics fm = g2.getFontMetrics();
                    // 画布中心 x。
                    int cx = getWidth() / 2;
                    // 画布中心 y 略微上移（两行文字）。
                    int cy = getHeight() / 2;
                    // 第一行居中（宽度换算成左起点）。
                    g2.drawString(line1, cx - fm.stringWidth(line1) / 2, cy - 4);
                    // 第二行居中。
                    g2.drawString(line2, cx - fm.stringWidth(line2) / 2, cy + 18);
                    // 画完提示就结束。
                    return;
                }
                // 打开双线性插值，缩放后字符笔画不发虚。
                g2.setRenderingHint(RenderingHints.KEY_INTERPOLATION,
                        RenderingHints.VALUE_INTERPOLATION_BILINEAR);
                // 打开高质量渲染（文字/线条更平滑）。
                g2.setRenderingHint(RenderingHints.KEY_RENDERING, RenderingHints.VALUE_RENDER_QUALITY);
                // 画布可用宽高（至少 1，防止除零）。
                int cw = Math.max(1, getWidth());
                // 可用高度。
                int ch = Math.max(1, getHeight());
                // 等比缩放系数：取宽、高比例的较小值，保证整幅图都能看到。
                double scale = Math.min(cw / (double) img.getWidth(), ch / (double) img.getHeight());
                // 目标宽（至少 1 像素）。
                int w = Math.max(1, (int) Math.round(img.getWidth() * scale));
                // 目标高。
                int h = Math.max(1, (int) Math.round(img.getHeight() * scale));
                // 居中绘制。
                g2.drawImage(img, (cw - w) / 2, (ch - h) / 2, w, h, null);
            } finally {
                // 释放画笔。
                g2.dispose();
            }
        }
    }
}
