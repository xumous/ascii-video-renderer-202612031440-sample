package xumou.ascii

import java.awt.BorderLayout
import java.awt.Color
import java.awt.Component
import java.awt.Cursor
import java.awt.Dialog
import java.awt.Dimension
import java.awt.Font
import java.awt.Graphics
import java.awt.Graphics2D
import java.awt.Insets
import java.awt.RenderingHints
import java.awt.Window
import java.awt.datatransfer.DataFlavor
import java.awt.event.ActionEvent
import java.awt.event.ActionListener
import java.awt.event.KeyEvent
import java.awt.image.BufferedImage
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import javax.swing.AbstractAction
import javax.swing.BorderFactory
import javax.swing.Box
import javax.swing.BoxLayout
import javax.swing.JButton
import javax.swing.JCheckBox
import javax.swing.JCheckBoxMenuItem
import javax.swing.JComponent
import javax.swing.JDialog
import javax.swing.JFileChooser
import javax.swing.JFrame
import javax.swing.JLabel
import javax.swing.JMenu
import javax.swing.JMenuBar
import javax.swing.JMenuItem
import javax.swing.JOptionPane
import javax.swing.JPanel
import javax.swing.JProgressBar
import javax.swing.JScrollPane
import javax.swing.JSeparator
import javax.swing.JSlider
import javax.swing.JSpinner
import javax.swing.JTextArea
import javax.swing.KeyStroke
import javax.swing.SpinnerNumberModel
import javax.swing.SwingConstants
import javax.swing.SwingUtilities
import javax.swing.Timer
import javax.swing.TransferHandler
import javax.swing.filechooser.FileNameExtensionFilter

/** 画布背景色（接近纯黑但略偏蓝，长时间观看不刺眼）。放在文件级，画布与进度窗口都能用。 */
private val CANVAS_BG: Color = Color(0x060709)

/** 空状态提示文字颜色（中灰蓝，黑底上清晰但不刺眼）。 */
private val HINT_FG: Color = Color(0x6E7682)

/** 状态栏次要文字颜色。 */
private val SUBTLE_FG: Color = Color(0x555555)

/**
 * 徐某 ASCII 视频渲染器主窗口（Kotlin/JVM + Swing 版）。
 *
 * 布局刻意保持系统默认控件样式，与原版 Qt 界面一一对应：
 *   顶部菜单栏 / 中央字符画画布 / 右侧控制面板 / 底部状态栏 / 导出参数对话框。
 *
 * 线程模型：
 *   * 解码线程在 [PlaybackEngine] 里跑，只保留最新一帧；
 *   * Swing 的 javax.swing.Timer 每 15ms 取一次快照，序号变化才渲染重绘（自动丢帧）；
 *   * 导出线程只跑 ffmpeg 管道，进度通过 SwingUtilities.invokeLater 回到 UI 线程。
 *
 * Kotlin 知识点：`class MainWindow : JFrame(标题)` 表示继承 JFrame 并调用它的构造器；
 * Swing 的监听器都是 Java 单方法接口，Kotlin 可以直接用 lambda（SAM 转换）。
 */
class MainWindow : JFrame(XuMouAsciiEngine.styleName() + " - 徐某") {

    /** 播放引擎（解码 + 音频）。 */
    private val player = PlaybackEngine()

    /** 当前字符画（画布直接绘制它）。 */
    private var art: BufferedImage? = null

    /** 当前静态图片源（视频为空）。 */
    private var still: XuMouAsciiEngine.Image32? = null

    /** 当前播放帧网格（“列×行”RGB24），视频才有。 */
    private var videoGrid: ByteArray? = null

    /** 当前播放帧的行数。 */
    private var videoRows: Int = 0

    /** 已渲染的帧序号，用于跳过重复帧。 */
    private var lastSeq: Long = -1L

    /** 当前文件路径。 */
    private var currentPath: String = ""

    /** 当前是否是视频（false = 静态图片）。 */
    private var isVideo: Boolean = false

    /** 暂停位置（秒），继续播放从这里开始。 */
    private var pausePos: Double = 0.0

    /** 导出线程（非 null 表示正在导出）。 */
    private var exportThread: Thread? = null

    /** 导出取消标志（AtomicBoolean 便于跨线程读写）。 */
    private val exportCancel = AtomicBoolean(false)

    /** 字符画画布。 */
    private val canvas = CanvasPanel()

    /** 左侧状态提示。 */
    private val statusTip = JLabel(" ")

    /** 右侧尺寸信息。 */
    private val statusSize = JLabel(" ")

    /** 列数滑块（10~800，默认 300）。 */
    private val columnsSlider = JSlider(10, 800, 300)

    /** 列数数值标签。 */
    private val columnsValue = JLabel("300")

    /** 帧率选择器（1~60，默认 24）。 */
    private val fpsSpinner = JSpinner(SpinnerNumberModel(24, 1, 60, 1))

    /** 音量滑块（0~100，默认 50）。 */
    private val volumeSlider = JSlider(0, 100, 50)

    /** 背景填充复选框。 */
    private val fillBox = JCheckBox("背景颜色填充")

    /** 右侧控制面板（用于菜单里显示/隐藏）。 */
    private val controlPanel = JPanel()

    /** “控制面板”菜单勾选项。 */
    private val panelItem = JCheckBoxMenuItem("控制面板")

    /** 列数变化防抖：拖动滑块时不要每一像素都重启解码器。 */
    private val columnDebounce = Timer(180) { applyColumns() }

    /** 主刷新定时器（15ms ≈ 66Hz，比 60fps 略高即可）。 */
    private val ticker = Timer(15) { onTick() }

    // 初始化块：相当于 Java 构造器里的“建边界 → 建菜单 → 建主体 → 装快捷键 → 开定时器”。
    // Kotlin 会在属性初始化之后执行 init，所以上面所有控件都已就绪。
    init {
        // 关闭窗口时退出 JVM（程序只有一个主窗口）。
        defaultCloseOperation = EXIT_ON_CLOSE
        // 默认窗口大小，与 Python 版一致。
        size = Dimension(1500, 900)
        // 最小尺寸，太小画布就看不见了。
        minimumSize = Dimension(900, 560)
        // 建菜单。
        buildMenu()
        // 建主体布局。
        buildBody()
        // 装快捷键。
        bindShortcuts()
        // 开拖拽支持。
        installDropTarget()
        // 列数防抖定时器：每次 restart 重新计时，只触发一次。
        columnDebounce.isRepeats = false
        // 启动主刷新定时器。
        ticker.start()
        // 初始提示文案。
        setTip("把视频直接拖入窗口即可播放；默认 300 列、24 fps；列数只能拖动滑块调整（10-800）")
        // 相对屏幕居中。
        setLocationRelativeTo(null)
    }

    // ------------------------------------------------------------------
    // 界面构建
    // ------------------------------------------------------------------

    /** 构建菜单栏：文件 / 播放 / 视图 / 帮助。 */
    private fun buildMenu() {
        // 菜单栏。
        val bar = JMenuBar()
        // 文件菜单。
        val fileMenu = JMenu("文件(F)")
        // 打开（视频或图片）。
        fileMenu.add(menuItem("打开视频/图片(O)...", "control O") { openDialog() })
        // 保存当前字符画。
        fileMenu.add(menuItem("保存当前字符画(S)...", "control S") { saveImageDialog() })
        // 导出字符视频。
        fileMenu.add(menuItem("导出字符视频(E)...", "control E") { exportVideo() })
        // 导出 TXT。
        fileMenu.add(menuItem("导出当前为 TXT(T)...", "control T") { exportTextDialog() })
        // 分隔线。
        fileMenu.addSeparator()
        // 退出。
        fileMenu.add(menuItem("退出(Q)", "control Q") { dispose() })
        // 加入菜单栏。
        bar.add(fileMenu)
        // 播放菜单。
        val playMenu = JMenu("播放(P)")
        // 播放/暂停。
        playMenu.add(menuItem("播放 / 暂停(空格)", null) { togglePlay() })
        // 停止。
        playMenu.add(menuItem("停止(T)", null) { stopPlay() })
        // 加入菜单栏。
        bar.add(playMenu)
        // 视图菜单。
        val viewMenu = JMenu("视图(V)")
        // 控制面板默认显示。
        panelItem.isSelected = true
        // 勾选状态变化时切换面板显隐。
        panelItem.addActionListener { controlPanel.isVisible = panelItem.isSelected }
        // 加入视图菜单。
        viewMenu.add(panelItem)
        // 加入菜单栏。
        bar.add(viewMenu)
        // 帮助菜单。
        val helpMenu = JMenu("帮助(H)")
        // 关于。
        helpMenu.add(menuItem("关于(A)...", null) { showAbout() })
        // 加入菜单栏。
        bar.add(helpMenu)
        // 设置到窗口。
        jMenuBar = bar
    }

    /** 生成一个带快捷键与动作的菜单项。 */
    private fun menuItem(text: String, accelerator: String?, action: ActionListener): JMenuItem {
        // 菜单项。
        val item = JMenuItem(text)
        // 绑定动作。
        item.addActionListener(action)
        // 快捷键（可为空）。
        if (accelerator != null) {
            // 转成 KeyStroke 并显示在菜单右侧。
            item.accelerator = KeyStroke.getKeyStroke(accelerator)
        }
        // 返回菜单项。
        return item
    }

    /** 构建主体：中央画布 + 右侧控制面板 + 底部状态栏。 */
    private fun buildBody() {
        // 主容器用 BorderLayout（标准桌面布局）。
        val root = JPanel(BorderLayout())
        // 画布背景黑，字符画在黑底上最清楚。
        canvas.background = CANVAS_BG
        // 画布放中央并自适应缩放。
        root.add(canvas, BorderLayout.CENTER)
        // 控制面板纵向排列。
        controlPanel.layout = BoxLayout(controlPanel, BoxLayout.Y_AXIS)
        // 内边距。
        controlPanel.border = BorderFactory.createEmptyBorder(10, 10, 8, 10)
        // 面板固定宽度 300，和 Python 版一致。
        controlPanel.preferredSize = Dimension(300, 100)
        // 打开视频按钮。
        controlPanel.add(button("打开视频") { openDialog() })
        // 播放/暂停。
        controlPanel.add(button("播放 / 暂停") { togglePlay() })
        // 停止。
        controlPanel.add(button("停止") { stopPlay() })
        // 保存 PNG/JPEG。
        controlPanel.add(button("保存当前字符画 PNG/JPEG") { saveImageDialog() })
        // 导出字符视频。
        controlPanel.add(button("导出字符视频...") { exportVideo() })
        // 导出 TXT。
        controlPanel.add(button("导出当前为 TXT") { exportTextDialog() })
        // 分隔线。
        controlPanel.add(separator())
        // 列数标题。
        controlPanel.add(label("字符列数（10-800，默认 300）："))
        // 滑块行：滑块 + 数值。
        val colRow = JPanel(BorderLayout(6, 0))
        // 大刻度每 100 列一个（只用于内部计算，下面不绘制刻度）。
        columnsSlider.majorTickSpacing = 100
        // 显示数值刻度不美观，关掉。
        columnsSlider.paintTicks = false
        // 数值变化时更新标签并防抖重建管线。
        columnsSlider.addChangeListener { onColumnsChanged() }
        // 滑块放中间。
        colRow.add(columnsSlider, BorderLayout.CENTER)
        // 数值标签靠右固定宽度。
        columnsValue.preferredSize = Dimension(40, 20)
        // 右对齐文字。
        columnsValue.horizontalAlignment = SwingConstants.RIGHT
        // 数值放右侧。
        colRow.add(columnsValue, BorderLayout.EAST)
        // 限制最大高度，避免 BoxLayout 把这一行竖向拉伸成大方块。
        colRow.maximumSize = Dimension(Int.MAX_VALUE, 30)
        // 左对齐，与其它控件对齐。
        colRow.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(colRow)
        // 帧率标题。
        controlPanel.add(label("播放帧率（默认 24，1-60）："))
        // 帧率行。
        val fpsRow = JPanel(BorderLayout(6, 0))
        // 微调器尺寸。
        fpsSpinner.preferredSize = Dimension(80, 24)
        // 变化时重启播放（从当前位置继续）。
        fpsSpinner.addChangeListener { onFpsChanged() }
        // 微调器放左边。
        fpsRow.add(fpsSpinner, BorderLayout.WEST)
        // 单位标签。
        fpsRow.add(label("fps"), BorderLayout.CENTER)
        // 同样限制高度，保证这一行只有微调器那么高。
        fpsRow.maximumSize = Dimension(Int.MAX_VALUE, 30)
        // 左对齐。
        fpsRow.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(fpsRow)
        // 音量标题。
        controlPanel.add(label("音量（默认 50）："))
        // 音量滑块，拖动时实时更新引擎（下次 start 生效）。
        volumeSlider.addChangeListener { player.setVolume(volumeSlider.value) }
        // 限制高度，避免被竖向拉伸得过于松散。
        volumeSlider.maximumSize = Dimension(Int.MAX_VALUE, 40)
        // 左对齐。
        volumeSlider.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(volumeSlider)
        // 背景填充默认开。
        fillBox.isSelected = true
        // 勾选变化后重绘（静态图重渲染，视频下一帧生效）。
        fillBox.addActionListener { rerenderCurrent() }
        // 左对齐。
        fillBox.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(fillBox)
        // 分隔线。
        controlPanel.add(separator())
        // 版本说明（多行，自动换行）。
        val detail = JTextArea(XuMouAsciiEngine.styleDetail())
        // 只读。
        detail.isEditable = false
        // 透明背景，跟面板融为一体。
        detail.isOpaque = false
        // 自动换行。
        detail.lineWrap = true
        // 按单词边界换行（中文按字）。
        detail.wrapStyleWord = true
        // 字体跟界面一致。
        detail.font = JLabel().font
        // 默认前景色（深灰，比纯黑柔和）。
        detail.foreground = Color(0x333333)
        // 包一层滚动面板，内容太长时可滚。
        val sp = JScrollPane(detail)
        // 不要边框，看起来像普通标签。
        sp.border = null
        // 透明。
        sp.isOpaque = false
        // 视口透明。
        sp.viewport.isOpaque = false
        // 限制高度，给下方提示留空间。
        sp.preferredSize = Dimension(280, 300)
        // 最大高度也限制住，避免窗口放大时把提示文字挤没。
        sp.maximumSize = Dimension(Int.MAX_VALUE, 340)
        // 左对齐。
        sp.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(sp)
        // 弹性空白，把提示文字推到最底部。
        controlPanel.add(Box.createVerticalGlue())
        // 提示文字（HTML 自动换行）。
        val tips = JLabel(
                "<html>提示：视频可直接拖入窗口播放；Ctrl+O 打开，空格播放 / 暂停，" +
                        "Ctrl+S 保存 PNG，Ctrl+E 导出字符视频，Ctrl+T 导出 TXT。拖动列数滑块实时重绘，" +
                        "画面自动等比填满窗口。</html>"
        )
        // 浅灰文字。
        tips.foreground = SUBTLE_FG
        // 左对齐。
        tips.alignmentX = Component.LEFT_ALIGNMENT
        // 加入面板。
        controlPanel.add(tips)
        // 面板放右侧。
        root.add(controlPanel, BorderLayout.EAST)
        // 状态栏：左侧提示 + 右侧尺寸 + 署名。
        val status = JPanel(BorderLayout(8, 0))
        // 上边线，视觉上分隔状态栏。
        status.border = BorderFactory.createCompoundBorder(
                BorderFactory.createMatteBorder(1, 0, 0, 0, Color(0xD0D0D0)),
                BorderFactory.createEmptyBorder(3, 8, 3, 8)
        )
        // 左侧提示。
        status.add(statusTip, BorderLayout.CENTER)
        // 右侧容器：尺寸 + 署名。
        val right = JPanel()
        // 横向排列。
        right.layout = BoxLayout(right, BoxLayout.X_AXIS)
        // 透明背景。
        right.isOpaque = false
        // 尺寸文字。
        right.add(statusSize)
        // 间距。
        right.add(Box.createHorizontalStrut(8))
        // 署名“徐某”。
        val author = JLabel("徐某")
        // 加粗一点，突出作者。
        author.font = author.font.deriveFont(Font.BOLD)
        // 加入右侧。
        right.add(author)
        // 右侧放东边。
        status.add(right, BorderLayout.EAST)
        // 状态栏放底部。
        root.add(status, BorderLayout.SOUTH)
        // 设置内容面板。
        contentPane = root
    }

    /** 生成统一风格的按钮（纵向填满、左右留白）。 */
    private fun button(text: String, action: ActionListener): JButton {
        // 创建按钮。
        val b = JButton(text)
        // 绑定动作。
        b.addActionListener(action)
        // 左对齐。
        b.alignmentX = Component.LEFT_ALIGNMENT
        // 水平填满面板宽度，高度固定 32。
        b.maximumSize = Dimension(Int.MAX_VALUE, 32)
        // 用默认外观的内边距，保留系统按钮边框（不要覆盖 border，否则按钮会变成无边框文字）。
        b.margin = Insets(4, 8, 4, 8)
        // 返回按钮。
        return b
    }

    /** 生成一条横向分隔线。 */
    private fun separator(): JComponent {
        // Swing 自带的 Separator。
        val sep: JComponent = JSeparator()
        // 左对齐。
        sep.alignmentX = Component.LEFT_ALIGNMENT
        // 水平填满，高度 12。
        sep.maximumSize = Dimension(Int.MAX_VALUE, 12)
        // 上下留白，视觉分隔更明显。
        sep.border = BorderFactory.createEmptyBorder(6, 0, 6, 0)
        // 返回。
        return sep
    }

    /** 生成一个左对齐的说明标签。 */
    private fun label(text: String): JLabel {
        // 标签。
        val l = JLabel(text)
        // 左对齐。
        l.alignmentX = Component.LEFT_ALIGNMENT
        // 顶部留 6 像素。
        l.border = BorderFactory.createEmptyBorder(6, 0, 0, 0)
        // 返回。
        return l
    }

    /** 安装全局快捷键（Ctrl+O/S/E/T/Q、空格），作用范围是整个窗口。 */
    private fun bindShortcuts() {
        // 打开。
        bindKey(KeyStroke.getKeyStroke("control O"), "xu-open") { openDialog() }
        // 保存字符画。
        bindKey(KeyStroke.getKeyStroke("control S"), "xu-save") { saveImageDialog() }
        // 导出视频。
        bindKey(KeyStroke.getKeyStroke("control E"), "xu-export") { exportVideo() }
        // 导出 TXT。
        bindKey(KeyStroke.getKeyStroke("control T"), "xu-text") { exportTextDialog() }
        // 退出。
        bindKey(KeyStroke.getKeyStroke("control Q"), "xu-quit") { dispose() }
        // 空格：播放 / 暂停（注册在焦点组件之上，避免被按钮抢走）。
        bindKey(KeyStroke.getKeyStroke(KeyEvent.VK_SPACE, 0), "xu-toggle") { togglePlay() }
    }

    /** 把某个按键映射到一个动作上（InputMap + ActionMap 是 Swing 的标准做法）。 */
    private fun bindKey(key: KeyStroke, name: String, action: () -> Unit) {
        // 在窗口级输入映射里注册，任何焦点组件都能触发。
        rootPane.getInputMap(JComponent.WHEN_IN_FOCUSED_WINDOW).put(key, name)
        // 对应动作实现（AbstractAction 是 Swing 的动作基类）。
        rootPane.actionMap.put(
                name,
                object : AbstractAction() {
                    /** 触发时直接执行传入的 lambda。 */
                    override fun actionPerformed(e: ActionEvent?) {
                        // 调用外层函数。
                        action()
                    }
                }
        )
    }

    /** 安装拖拽：把文件拖到窗口任意位置即可打开。 */
    private fun installDropTarget() {
        // TransferHandler 是 Swing 处理拖放的统一入口。
        transferHandler = object : TransferHandler() {
            /** 只接受“文件列表”这种数据（资源管理器拖过来的就是它）。 */
            override fun canImport(support: TransferSupport): Boolean {
                // 判断数据格式是否为 Java 文件列表。
                return support.isDataFlavorSupported(DataFlavor.javaFileListFlavor)
            }

            /** 取出文件并打开第一个。 */
            override fun importData(support: TransferSupport): Boolean {
                // 不支持的数据直接拒绝。
                if (!canImport(support)) {
                    // 交回系统处理。
                    return false
                }
                try {
                    // 取出文件列表（泛型在 Java 侧是 List<File>，这里按 List<*> 安全转换）。
                    val data: Any = support.transferable.getTransferData(DataFlavor.javaFileListFlavor)
                    // 强转成文件列表。
                    @Suppress("UNCHECKED_CAST")
                    val files = data as List<File>
                    // 有文件就打开第一个（多拖也只取第一个，避免误操作）。
                    if (files.isNotEmpty()) {
                        // 打开该文件。
                        openAny(files[0].absolutePath)
                        // 表示已处理。
                        return true
                    }
                } catch (ignored: Exception) {
                    // 拖拽数据异常按未处理返回。
                }
                // 没处理成功。
                return false
            }
        }
        // 画布也要能接拖放（子组件会遮住父组件的 Handler）。
        canvas.transferHandler = transferHandler
    }

    // ------------------------------------------------------------------
    // 打开 / 播放
    // ------------------------------------------------------------------

    /** 按扩展名分派：图片走静态预览，其余按视频播放。 */
    fun openAny(path: String?) {
        // 空路径直接返回。
        if (path == null || path.isEmpty()) {
            // 什么都不做。
            return
        }
        // 默认无扩展名。
        var ext = ""
        // 取最后一个点。
        val dot: Int = path.lastIndexOf('.')
        // 有点才取扩展名（统一小写，便于比较）。
        if (dot >= 0) {
            // 取 ".xxx" 部分。
            ext = path.substring(dot).lowercase(Locale.ROOT)
        }
        // 常见图片扩展名集合。
        if (ext == ".bmp" || ext == ".png" || ext == ".jpg" || ext == ".jpeg" ||
                ext == ".gif" || ext == ".webp" || ext == ".ico"
        ) {
            // 图片走静态预览。
            openImage(path)
        } else {
            // 其它（含视频、未知后缀）都按视频尝试。
            openVideo(path)
        }
    }

    /** 文件对话框：可选择视频或图片。 */
    private fun openDialog() {
        // 文件选择器。
        val chooser = JFileChooser()
        // 标题。
        chooser.dialogTitle = "打开视频或图片"
        // 视频与图片放一个过滤器，避免用户找不到自己的文件。
        chooser.addChoosableFileFilter(
                FileNameExtensionFilter(
                        "视频/图片 (*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v *.mpg *.mpeg *.ts " +
                                "*.bmp *.png *.jpg *.jpeg *.gif *.webp)",
                        "mp4", "avi", "mkv", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts",
                        "bmp", "png", "jpg", "jpeg", "gif", "webp"
                )
        )
        // 允许选所有文件，避免特殊后缀被挡住。
        chooser.isAcceptAllFileFilterUsed = true
        // 弹出（不是“确定”就当作取消）。
        if (chooser.showOpenDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return
        }
        // 打开选中的文件。
        openAny(chooser.selectedFile.absolutePath)
    }

    /** 打开视频：停止旧播放、读媒体信息、从 0 秒开始播放。 */
    fun openVideo(path: String?) {
        // 文件必须存在。
        if (path == null || !File(path).isFile) {
            // 状态栏提示。
            setTip("文件不存在：" + path)
            // 结束。
            return
        }
        // 没有 ffmpeg 先引导用户定位（否则后面只会得到“无法播放”）。
        if (!ensureFfmpeg()) {
            // 定位失败就不继续。
            return
        }
        // 停掉旧播放（静默，不改状态栏文字）。
        stopPlay(true)
        // 记录当前路径（绝对路径，后续 ffmpeg 命令行直接用）。
        currentPath = File(path).absolutePath
        // 标记为视频。
        isVideo = true
        // 清空静态图源。
        still = null
        // 清空画布上的旧图。
        art = null
        // 重置帧序号。
        lastSeq = -1L
        // 打开并探测媒体信息。
        val info: MediaInfo = player.open(
                currentPath, columnsSlider.value, (fpsSpinner.value as Number).toInt(), volumeSlider.value
        )
        // 读不到分辨率说明打不开。
        if (!info.isValid()) {
            // 弹窗告诉用户原因。
            JOptionPane.showMessageDialog(
                    this, "无法播放该视频：" + info.error, "打开视频", JOptionPane.WARNING_MESSAGE
            )
            // 恢复空状态。
            setTip("无法播放该视频")
            // 结束。
            return
        }
        // 标题显示文件名，署名徐某。
        title = File(path).name + " | " + XuMouAsciiEngine.styleName() + " - 徐某"
        // 从 0 秒开始播放。
        if (!player.start(0.0)) {
            // 启动失败提示。
            JOptionPane.showMessageDialog(
                    this, "无法启动 ffmpeg 解码器。请检查 ffmpeg 是否完整。", "打开视频", JOptionPane.WARNING_MESSAGE
            )
            // 结束。
            return
        }
        // 重置暂停位置。
        pausePos = 0.0
        // 状态栏提示。
        setTip(
                "正在播放：" + File(path).name + " · 内置 ffmpeg 解码 · " +
                        (fpsSpinner.value as Number).toInt() + " fps"
        )
    }

    /** 打开静态图片：停止播放，读一帧后渲染。 */
    fun openImage(path: String?) {
        // 文件必须存在。
        if (path == null || !File(path).isFile) {
            // 状态栏提示。
            setTip("文件不存在：" + path)
            // 结束。
            return
        }
        // 停掉播放。
        stopPlay(true)
        // 读图（失败时返回空图，不会抛异常）。
        val img: XuMouAsciiEngine.Image32 = XuMouAsciiEngine.loadImage(path)
        // 读失败提示。
        if (img.isEmpty()) {
            // 状态栏提示无法读取。
            setTip("无法读取图片：" + path)
            // 结束。
            return
        }
        // 记录路径。
        currentPath = File(path).absolutePath
        // 标记为静态图。
        isVideo = false
        // 保存图源（后续改列数/背景填充时直接重渲染，不用重新读盘）。
        still = img
        // 清空视频网格。
        videoGrid = null
        // 标题。
        title = File(path).name + " | " + XuMouAsciiEngine.styleName() + " - 徐某"
        // 渲染一次。
        renderStill()
        // 状态栏提示。
        setTip("静态图片预览：" + File(path).name)
    }

    /** 播放 / 暂停切换：暂停通过“停解码 + 记位置”实现，恢复时从该位置重新解码。 */
    private fun togglePlay() {
        // 没有视频就去打开对话框（和原版行为一致）。
        if (!isVideo || currentPath.isEmpty()) {
            // 打开文件。
            openDialog()
            // 结束。
            return
        }
        // 正在播放就暂停。
        if (player.isPlaying()) {
            // 记录暂停位置（pause 内部会停进程）。
            pausePos = player.pause()
            // 状态栏提示。
            setTip("已暂停：" + File(currentPath).name)
        } else {
            // 不在播放就从暂停位置继续。
            if (player.start(pausePos)) {
                // 提示正在播放。
                setTip("正在播放：" + File(currentPath).name)
            } else {
                // 启动失败提示。
                setTip("无法继续播放")
            }
        }
    }

    /** 停止播放并清空画面（与 Qt 版行为一致）。 */
    private fun stopPlay() {
        // 带提示的停止。
        stopPlay(false)
    }

    /** 停止播放；silent=true 时不改状态栏文字。 */
    private fun stopPlay(silent: Boolean) {
        // 停进程。
        player.stop()
        // 位置归零。
        pausePos = 0.0
        // 清空帧缓存。
        videoGrid = null
        // 行数归零。
        videoRows = 0
        // 清空画面。
        art = null
        // 取消静态图。
        still = null
        // 重置序号。
        lastSeq = -1L
        // 尺寸标签清空。
        statusSize.text = " "
        // 重绘（画空状态提示）。
        canvas.repaint()
        // 非静默时更新提示。
        if (!silent) {
            // 状态栏提示。
            setTip("已停止播放")
        }
    }

    // ------------------------------------------------------------------
    // 参数联动 / 渲染
    // ------------------------------------------------------------------

    /** 列数滑块变化：更新数值标签并防抖重启解码管线。 */
    private fun onColumnsChanged() {
        // 当前列数。
        val cols: Int = columnsSlider.value
        // 更新数值标签。
        columnsValue.text = cols.toString()
        // 防抖：拖动过程中不断重置计时器，停手 180ms 后才真正重建。
        columnDebounce.restart()
    }

    /** 真正应用列数：播放中重启解码器，静态图重新渲染。 */
    private fun applyColumns() {
        // 取列数。
        val cols: Int = columnsSlider.value
        // 视频：需要重启解码进程（缩放发生在 ffmpeg 侧）。
        if (isVideo && currentPath.isNotEmpty()) {
            // 记录当前位置。
            val pos: Double = player.position()
            // 更新引擎列数。
            player.setColumns(cols)
            // 正在播放才重启（暂停状态只需记住列数）。
            if (player.isPlaying()) {
                // 从当前位置继续。
                player.start(pos)
            } else {
                // 暂停状态：旧网格与新的列数不匹配，清掉缓存避免导出错位。
                videoGrid = null
            }
        } else if (still != null) {
            // 静态图直接按新列数重渲染。
            renderStill()
        }
    }

    /** 帧率变化：更新解码帧率并从当前位置重启播放。 */
    private fun onFpsChanged() {
        // 取帧率（SpinnerNumberModel 可能返回 Integer，统一按 Number 取）。
        val fps: Int = try {
            (fpsSpinner.value as Number).toInt()
        } catch (e: Exception) {
            // 取值异常就忽略这次变化。
            return
        }
        // 裁剪到 1~60。
        val safe: Int = Math.max(1, Math.min(60, fps))
        // 与引擎当前值相同则什么都不做。
        if (safe == player.getFps()) {
            // 直接返回。
            return
        }
        // 更新引擎帧率。
        player.setFps(safe)
        // 状态栏提示。
        setTip("字符画帧率：" + safe + " fps")
        // 播放中需要重启才能生效。
        if (player.isPlaying()) {
            // 从当前位置继续。
            player.start(player.position())
        }
    }

    /** 主刷新定时器：取最新帧 → 渲染 → 重绘；无新帧则跳过（自动丢帧）。 */
    private fun onTick() {
        // 没打开视频就无事可做。
        if (!isVideo) {
            // 直接返回，节省 CPU。
            return
        }
        // 取快照（没有新帧时为 null）。
        val snap: PlaybackEngine.Snapshot = player.latest() ?: return
        // 有新帧才渲染。
        if (snap.seq != lastSeq) {
            // 记录序号，避免重复渲染同一帧。
            lastSeq = snap.seq
            // 缓存网格（导出 TXT、重绘都要用）。
            videoGrid = snap.grid
            // 行数由引擎给出（与 ffmpeg 缩放时一致）。
            videoRows = player.getRows()
            // 渲染成字符画。
            renderGridFrame()
        }
    }

    /** 用当前视频帧网格渲染字符画并刷新画布。 */
    private fun renderGridFrame() {
        // 取网格与行数。
        val grid: ByteArray = videoGrid ?: return
        // 行数不合法就返回。
        if (videoRows <= 0) {
            // 无事可做。
            return
        }
        // 当前列数。
        val cols: Int = columnsSlider.value
        // 渲染（每格查表 + 蒙版插值）。
        val out: ByteArray = XuMouAsciiEngine.renderGrid(grid, cols, videoRows, fillBox.isSelected)
        // 渲染失败（尺寸异常）就跳过这一帧。
        if (out.isEmpty()) {
            // 保持上一帧画面。
            return
        }
        // 转成图片（失败返回 null）。
        val img = XuMouAsciiEngine.toBufferedImage(out, cols * XuMouAsciiEngine.CELL_W, videoRows * XuMouAsciiEngine.CELL_H)
                ?: return
        // 保存到画布源。
        art = img
        // 更新尺寸标签。
        updateSizeLabel(cols, videoRows)
        // 重绘画布。
        canvas.repaint()
    }

    /** 用静态图片源按当前列数渲染。 */
    private fun renderStill() {
        // 没有图源就返回。
        val src: XuMouAsciiEngine.Image32 = still ?: return
        // 当前列数。
        val cols: Int = columnsSlider.value
        // 渲染整幅图（内部先重采样到“列×行”）。
        val out: ByteArray = XuMouAsciiEngine.renderImage(
                src.rgb, src.width, src.height, cols,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H, fillBox.isSelected
        )
        // 渲染失败就返回。
        if (out.isEmpty()) {
            // 保持画面。
            return
        }
        // 行数由输出高度反推（渲染器保证 height = rows×8）。
        val rows: Int = out.size / 3 / (cols * XuMouAsciiEngine.CELL_W) / XuMouAsciiEngine.CELL_H
        // 转成图片。
        val img = XuMouAsciiEngine.toBufferedImage(out, cols * XuMouAsciiEngine.CELL_W, rows * XuMouAsciiEngine.CELL_H)
                ?: return
        // 保存到画布源。
        art = img
        // 更新尺寸标签。
        updateSizeLabel(cols, rows)
        // 重绘。
        canvas.repaint()
    }

    /** 按当前参数重绘（背景填充变化时调用）。 */
    private fun rerenderCurrent() {
        // 视频：用缓存的网格重渲染，立即生效。
        if (isVideo && videoGrid != null) {
            // 直接重渲染。
            renderGridFrame()
        } else if (still != null) {
            // 静态图重渲染。
            renderStill()
        }
    }

    /** 刷新状态栏右侧的“列×行 · 字符 4×8 px · 输出 W×H · 徐某”。 */
    private fun updateSizeLabel(cols: Int, rows: Int) {
        // 拼接信息，格式与 SPEC 第 5 节一致。
        statusSize.text = cols.toString() + " 列 × " + rows + " 行 · 字符 " + XuMouAsciiEngine.CELL_W + "×" +
                XuMouAsciiEngine.CELL_H + " px · 输出 " + (cols * XuMouAsciiEngine.CELL_W) + "×" +
                (rows * XuMouAsciiEngine.CELL_H) + " · 徐某"
    }

    /** 更新状态栏左侧提示。 */
    private fun setTip(text: String) {
        // 直接设置文字。
        statusTip.text = text
    }

    // ------------------------------------------------------------------
    // 保存 / 导出
    // ------------------------------------------------------------------

    /** 保存当前字符画为 PNG 或 JPEG。 */
    private fun saveImageDialog() {
        // 取当前画面（null 表示还没渲染过）。
        val img: BufferedImage = art ?: run {
            // 提示用户先打开文件。
            JOptionPane.showMessageDialog(
                    this, "当前还没有可保存的字符画。", "保存字符画", JOptionPane.INFORMATION_MESSAGE
            )
            // 结束。
            return
        }
        // 默认文件名取源文件主名。
        val base: String = baseName()
        // 文件选择器。
        val chooser = JFileChooser()
        // 标题。
        chooser.dialogTitle = "保存字符画"
        // 默认文件名。
        chooser.selectedFile = File(base + ".png")
        // PNG 过滤器。
        chooser.addChoosableFileFilter(FileNameExtensionFilter("PNG 图片 (*.png)", "png"))
        // JPEG 过滤器。
        chooser.addChoosableFileFilter(FileNameExtensionFilter("JPEG 图片 (*.jpg *.jpeg)", "jpg", "jpeg"))
        // 弹出。
        if (chooser.showSaveDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return
        }
        // 取路径。
        var path: String = chooser.selectedFile.absolutePath
        // 没有扩展名时按 PNG 补上。
        if (!path.lowercase(Locale.ROOT).matches(Regex(".*\\.(png|jpg|jpeg)$"))) {
            // 补 .png。
            path = path + ".png"
        }
        // 保存。
        if (XuMouAsciiEngine.saveImage(img, path)) {
            // 成功提示。
            setTip("已保存：" + File(path).name)
        } else {
            // 失败弹窗。
            JOptionPane.showMessageDialog(this, "保存失败：" + path, "保存字符画", JOptionPane.WARNING_MESSAGE)
        }
    }

    /** 把当前画面导出为 TXT 字符画。 */
    private fun exportTextDialog() {
        // 记录当前网格与静态图，便于后面判断用哪条路径。
        val grid: ByteArray? = videoGrid
        // 静态图源。
        val src: XuMouAsciiEngine.Image32? = still
        // 没有画面可导出。
        if (grid == null && src == null) {
            // 提示用户。
            JOptionPane.showMessageDialog(this, "当前还没有可导出的字符画。", "导出 TXT", JOptionPane.INFORMATION_MESSAGE)
            // 结束。
            return
        }
        // 默认文件名。
        val base: String = baseName()
        // 文件选择器。
        val chooser = JFileChooser()
        // 标题。
        chooser.dialogTitle = "导出当前字符画为 TXT"
        // 默认文件名。
        chooser.selectedFile = File(base + ".txt")
        // 文本过滤器。
        chooser.fileFilter = FileNameExtensionFilter("文本文件 (*.txt)", "txt")
        // 弹出。
        if (chooser.showSaveDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消。
            return
        }
        // 取路径。
        var path: String = chooser.selectedFile.absolutePath
        // 没有 .txt 后缀就补上。
        if (!path.lowercase(Locale.ROOT).endsWith(".txt")) {
            // 补后缀。
            path = path + ".txt"
        }
        // 当前列数。
        val cols: Int = columnsSlider.value
        // 生成文本：视频帧已经是网格，必须用网格版本，否则行列会错。
        val text: String = if (grid != null) {
            XuMouAsciiEngine.textOfGrid(grid, cols, videoRows)
        } else {
            XuMouAsciiEngine.textOfImage(
                    src!!.rgb, src.width, src.height, cols, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
            )
        }
        // 生成失败提示。
        if (text.isEmpty()) {
            // 弹窗。
            JOptionPane.showMessageDialog(this, "生成字符文本失败。", "导出 TXT", JOptionPane.WARNING_MESSAGE)
            // 结束。
            return
        }
        try {
            // 用 use 自动关闭流（Kotlin 的 use 等价于 Java 的 try-with-resources）。
            FileOutputStream(path).use { os ->
                // 统一 UTF-8，跨平台打开都不乱码。
                val data: ByteArray = text.toByteArray(StandardCharsets.UTF_8)
                // 写出全部字节。
                os.write(data)
            }
        } catch (e: Exception) {
            // 写失败提示（磁盘满、无权限等）。
            JOptionPane.showMessageDialog(
                    this, "无法写入文件：" + path + "\n" + e.message, "导出 TXT", JOptionPane.WARNING_MESSAGE
            )
            // 结束。
            return
        }
        // 成功提示。
        setTip("已导出 TXT：" + File(path).name)
    }

    /** 导出字符视频：确认参数后在后台线程执行，带进度与取消。 */
    private fun exportVideo() {
        // 正在导出就不重复启动。
        if (exportThread != null) {
            // 状态栏提示。
            setTip("正在导出字符视频，请稍候...")
            // 结束。
            return
        }
        // 必须是视频。
        if (!isVideo || currentPath.isEmpty() || !File(currentPath).isFile) {
            // 提示先打开视频。
            JOptionPane.showMessageDialog(
                    this, "请先打开或拖入一个视频文件，再导出字符视频。", "导出字符视频", JOptionPane.INFORMATION_MESSAGE
            )
            // 结束。
            return
        }
        // 没有 ffmpeg 先引导定位。
        if (!ensureFfmpeg()) {
            // 结束。
            return
        }
        // 复用已探测的媒体信息（没有就再探测一次）。
        var info: MediaInfo = player.getInfo()
        // 信息无效时重新探测。
        if (!info.isValid()) {
            // 重新读一次。
            info = FFmpegTools.probeMedia(currentPath)
        }
        // 还是无效就提示。
        if (!info.isValid()) {
            // 弹窗。
            JOptionPane.showMessageDialog(
                    this, "无法读取视频信息：" + info.error, "导出字符视频", JOptionPane.WARNING_MESSAGE
            )
            // 结束。
            return
        }
        // 弹参数对话框（模态，关闭后才继续）。
        val dialog = ExportDialog(
                this, info, columnsSlider.value, (fpsSpinner.value as Number).toInt(), fillBox.isSelected, currentPath
        )
        // 显示并等待关闭。
        dialog.isVisible = true
        // 取用户配置（null 表示取消）。
        val cfg: VideoExporter.Config = dialog.getConfig() ?: return
        // 导出前暂停播放，避免两个 ffmpeg 抢磁盘/CPU。
        val wasPlaying: Boolean = player.isPlaying()
        // 播放中先记位置再暂停。
        if (wasPlaying) {
            // 记录位置。
            pausePos = player.pause()
        }
        // 新建进度窗口（非模态，导出期间界面仍可重绘）。
        val pd = ProgressDialog(this)
        // 显示。
        pd.isVisible = true
        // 每次导出都先清掉上一次的取消标志。
        exportCancel.set(false)
        // 进度窗口的取消按钮置位。
        pd.onCancel = Runnable {
            // 置位取消标志。
            exportCancel.set(true)
            // 提示正在取消。
            pd.setMessage("正在取消导出...")
        }
        // 捕获取消标志引用，避免 lambda 里拿到被替换的字段。
        val cancelFlag: AtomicBoolean = exportCancel
        // 后台导出线程（daemon，窗口关闭时不会卡住 JVM）。
        val thread = Thread({
            // 保存结果。
            var result: VideoExporter.Result? = null
            // 异常引用。
            var error: Exception? = null
            // 是否被取消。
            var cancelled = false
            try {
                // 真正干活：解码→渲染→编码，内部做完所有完整性校验。
                result = VideoExporter.export(
                        cfg,
                        { cur, total, msg -> SwingUtilities.invokeLater { pd.update(cur, total, msg) } },
                        cancelFlag
                )
            } catch (ce: VideoExporter.CancelledException) {
                // 用户取消。
                cancelled = true
            } catch (e: Exception) {
                // 其它失败（含“导出中断”“时长异常”）。
                error = e
            }
            // 结果交给 UI 线程处理（lambda 里只能用 val 副本）。
            val finalResult: VideoExporter.Result? = result
            // 异常副本。
            val finalError: Exception? = error
            // 是否取消副本。
            val finalCancelled: Boolean = cancelled
            // 切回 UI 线程收尾。
            SwingUtilities.invokeLater {
                // 关闭进度窗口。
                pd.dispose()
                // 清空线程引用，允许再次导出。
                exportThread = null
                // 成功。
                if (finalResult != null) {
                    // 提示文件、编码器、帧数（用真正落盘的路径，同名时会带 _1 序号）。
                    JOptionPane.showMessageDialog(
                            this,
                            "字符视频已导出：\n" + finalResult.target.absolutePath + "\n编码器：" +
                                    finalResult.encoder + "\n共 " + finalResult.frames + " 帧",
                            "导出字符视频", JOptionPane.INFORMATION_MESSAGE
                    )
                    // 状态栏提示。
                    setTip("字符视频导出完成")
                } else if (finalCancelled) {
                    // 取消提示（不留下半成品）。
                    setTip("已取消导出")
                } else {
                    // 失败提示：把真实原因完整展示给用户。
                    JOptionPane.showMessageDialog(
                            this, finalError?.message
                            ?: "导出失败（原因未知）", "导出字符视频", JOptionPane.WARNING_MESSAGE
                    )
                    // 状态栏提示。
                    setTip("字符视频导出失败")
                }
                // 导出结束后恢复播放（如果之前是播放状态）。
                if (wasPlaying && isVideo) {
                    // 从暂停位置继续。
                    player.start(pausePos)
                }
            }
        }, "xu-export")
        // 设为守护线程。
        thread.isDaemon = true
        // 记录线程引用（用于“正在导出”判断）。
        exportThread = thread
        // 启动。
        thread.start()
    }

    /** 当前文件主名（用作默认保存文件名），没有就返回 ascii。 */
    private fun baseName(): String {
        // 没有路径时用默认名。
        if (currentPath.isEmpty()) {
            // 默认名。
            return "ascii"
        }
        // 文件名。
        var name: String = File(currentPath).name
        // 去掉扩展名。
        val dot: Int = name.lastIndexOf('.')
        // 有点且不在开头才截断。
        if (dot > 0) {
            // 截断。
            name = name.substring(0, dot)
        }
        // 空名兜底。
        return if (name.isEmpty()) "ascii" else name
    }

    /** 确保有可用的 ffmpeg：没有就引导用户手动定位。 */
    private fun ensureFfmpeg(): Boolean {
        // 已经找到就直接通过。
        if (FFmpegTools.findFFmpeg().isNotEmpty()) {
            // true 表示可用。
            return true
        }
        // 弹窗询问是否现在定位。
        val choice: Int = JOptionPane.showConfirmDialog(
                this,
                "没有找到 ffmpeg，播放与导出都需要它。\n程序会优先使用与程序同目录的 ffmpeg 文件夹。\n" +
                        "要现在手动定位 ffmpeg.exe 吗？",
                "缺少 ffmpeg", JOptionPane.YES_NO_OPTION, JOptionPane.WARNING_MESSAGE
        )
        // 用户不想定位就直接失败。
        if (choice != JOptionPane.YES_OPTION) {
            // 状态栏提示。
            setTip("缺少 ffmpeg：请把 ffmpeg.exe 放到程序目录的 ffmpeg 文件夹后重试")
            // 返回失败。
            return false
        }
        // 打开文件选择器。
        val chooser = JFileChooser()
        // 标题。
        chooser.dialogTitle = "请选择 ffmpeg.exe"
        // 只显示 exe。
        chooser.fileFilter = FileNameExtensionFilter("ffmpeg 可执行文件 (*.exe)", "exe")
        // 弹出。
        if (chooser.showOpenDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消定位。
            return false
        }
        // 校验并记住路径。
        val ok: Boolean = FFmpegTools.rememberFfmpeg(chooser.selectedFile.absolutePath)
        // 失败提示。
        if (!ok) {
            // 弹窗告诉用户选错了。
            JOptionPane.showMessageDialog(
                    this, "这个文件不是可用的 ffmpeg（`ffmpeg -version` 执行失败）。", "缺少 ffmpeg", JOptionPane.WARNING_MESSAGE
            )
        }
        // 返回校验结果。
        return ok
    }

    /** 关于对话框：版本说明 + 作者署名 + 运行环境。 */
    private fun showAbout() {
        // 运行时版本信息（Java 与 Kotlin 共用 JVM，这里顺带打印 Kotlin 版本便于排查）。
        val runtime = "运行环境：Java " + System.getProperty("java.version") + "（" +
                System.getProperty("java.vendor") + "） / " + System.getProperty("os.name") +
                " / Kotlin " + KotlinVersion.CURRENT
        // 拼装完整文案。
        val text = XuMouAsciiEngine.styleName() + "\n\n作者：徐某\n\n" +
                XuMouAsciiEngine.styleDetail() + "\n\n" + runtime
        // 弹窗显示。
        JOptionPane.showMessageDialog(this, text, "关于", JOptionPane.INFORMATION_MESSAGE)
    }

    /** 供 --ui-snapshot 使用：改列数并重绘。 */
    fun setColumns(columns: Int) {
        // 裁剪到滑块范围。
        val cols: Int = Math.max(XuMouAsciiEngine.MIN_COLUMNS, Math.min(XuMouAsciiEngine.MAX_COLUMNS, columns))
        // 更新滑块（会触发变化监听，但防抖 180ms 后才会真正应用）。
        columnsSlider.value = cols
        // 立即应用，避免截图时还没重绘。
        applyColumns()
        // 立即重绘一次。
        rerenderCurrent()
    }

    // ------------------------------------------------------------------
    // 内部类
    // ------------------------------------------------------------------

    /** 字符画画布：黑底、等比最大填充、空状态提示。 */
    private inner class CanvasPanel : JPanel() {
        // 构造时设置光标与背景色。
        init {
            // 鼠标移到画布上时显示手型，提示可以拖放。
            cursor = Cursor.getPredefinedCursor(Cursor.HAND_CURSOR)
            // 背景色（黑底）。
            background = CANVAS_BG
        }

        /** 绘制：黑底 + 等比居中的字符画；没有画面时显示提示文字。 */
        override fun paintComponent(g: Graphics) {
            // 先让父类画背景（保持外观一致）。
            super.paintComponent(g)
            // 转 Graphics2D 才能设置插值等渲染提示。
            val g2: Graphics2D = g.create() as Graphics2D
            try {
                // 透明/纯黑底统一填充，保证不同系统主题下都是黑底。
                g2.color = CANVAS_BG
                // 填满整个画布。
                g2.fillRect(0, 0, width, height)
                // 取当前字符画。
                val img: BufferedImage? = art
                // 没有画面就画空状态提示。
                if (img == null) {
                    // 提示文字颜色。
                    g2.color = HINT_FG
                    // 用界面默认字体再放大一点，易读。
                    g2.font = font.deriveFont(Font.PLAIN, 15f)
                    // 第一行提示。
                    val line1 = "请打开一个视频文件"
                    // 第二行提示拖入。
                    val line2 = "可直接把视频拖入窗口，或菜单“文件→打开视频/图片”"
                    // 取字体度量用于居中。
                    val fm = g2.fontMetrics
                    // 画布中心 x。
                    val cx: Int = width / 2
                    // 画布中心 y。
                    val cy: Int = height / 2
                    // 第一行居中（宽度换算成左起点）。
                    g2.drawString(line1, cx - fm.stringWidth(line1) / 2, cy - 4)
                    // 第二行居中。
                    g2.drawString(line2, cx - fm.stringWidth(line2) / 2, cy + 18)
                    // 画完提示就结束。
                    return
                }
                // 打开双线性插值，缩放后字符笔画不发虚。
                g2.setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BILINEAR)
                // 打开高质量渲染（文字/线条更平滑）。
                g2.setRenderingHint(RenderingHints.KEY_RENDERING, RenderingHints.VALUE_RENDER_QUALITY)
                // 画布可用宽高（至少 1，防止除零）。
                val cw: Int = Math.max(1, width)
                // 可用高度。
                val ch: Int = Math.max(1, height)
                // 等比缩放系数：取宽、高比例的较小值，保证整幅图都能看到。
                val scale: Double = Math.min(cw / img.width.toDouble(), ch / img.height.toDouble())
                // 目标宽（至少 1 像素）。
                val w: Int = Math.max(1, Math.round(img.width * scale).toInt())
                // 目标高。
                val h: Int = Math.max(1, Math.round(img.height * scale).toInt())
                // 居中绘制。
                g2.drawImage(img, (cw - w) / 2, (ch - h) / 2, w, h, null)
            } finally {
                // 释放画笔。
                g2.dispose()
            }
        }
    }

    /** 导出进度对话框：进度条 + 提示文字 + 取消按钮。 */
    private class ProgressDialog(owner: Window) : JDialog(owner, "导出字符视频", Dialog.ModalityType.MODELESS) {

        /** 进度条。 */
        private val bar = JProgressBar()

        /** 主提示文字。 */
        private val message = JLabel("正在准备导出字符视频...")

        /** 详细文字（已渲染帧数）。 */
        private val detail = JLabel(" ")

        /** 取消回调，由主窗口注入（默认空实现，避免空指针）。 */
        var onCancel: Runnable = Runnable { }

        // 构造界面。
        init {
            // 竖向布局。
            val root = JPanel()
            // 用 BoxLayout 纵向堆叠。
            root.layout = BoxLayout(root, BoxLayout.Y_AXIS)
            // 内边距。
            root.border = BorderFactory.createEmptyBorder(14, 14, 12, 14)
            // 提示文字左对齐。
            message.alignmentX = Component.LEFT_ALIGNMENT
            // 加入。
            root.add(message)
            // 上下留白。
            root.add(Box.createVerticalStrut(8))
            // 进度条先转不确定模式（还不知道总帧数）。
            bar.isIndeterminate = true
            // 左对齐。
            bar.alignmentX = Component.LEFT_ALIGNMENT
            // 填满宽度。
            bar.maximumSize = Dimension(Int.MAX_VALUE, 22)
            // 加入。
            root.add(bar)
            // 留白。
            root.add(Box.createVerticalStrut(6))
            // 详细文字用小号灰字。
            detail.foreground = SUBTLE_FG
            // 左对齐。
            detail.alignmentX = Component.LEFT_ALIGNMENT
            // 加入。
            root.add(detail)
            // 留白。
            root.add(Box.createVerticalStrut(10))
            // 取消按钮。
            val cancel = JButton("取消")
            // 居中。
            cancel.alignmentX = Component.CENTER_ALIGNMENT
            // 点击后回调（由主窗口置取消标志）。
            cancel.addActionListener { onCancel.run() }
            // 加入。
            root.add(cancel)
            // 设置内容面板。
            contentPane = root
            // 固定大小。
            size = Dimension(460, 190)
            // 相对父窗口居中。
            setLocationRelativeTo(owner)
            // 禁止直接关闭（必须点取消，避免用户以为已停止）。
            defaultCloseOperation = DO_NOTHING_ON_CLOSE
            // 禁止调整大小。
            isResizable = false
        }

        /** 更新进度；total<=0 时保持不确定模式。 */
        fun update(current: Long, total: Long, text: String) {
            // 有总数就用确定模式，进度更直观。
            if (total > 0) {
                // 关闭不确定动画。
                bar.isIndeterminate = false
                // 最大值（限制在 Int 范围内，帧数超过 21 亿才会溢出，实际不可能）。
                bar.maximum = Math.min(Int.MAX_VALUE.toLong(), total).toInt()
                // 当前值不超过最大值。
                bar.value = Math.min(Int.MAX_VALUE.toLong(), current).toInt()
            } else {
                // 总数未知时用不确定动画。
                bar.isIndeterminate = true
            }
            // 主提示。
            message.text = text
            // 详细进度。
            detail.text = "已渲染 " + current + " / " + (if (total > 0) total.toString() else "?") + " 帧"
        }

        /** 改主提示文字（取消时用）。 */
        fun setMessage(text: String) {
            // 直接设置。
            message.text = text
        }
    }
}
