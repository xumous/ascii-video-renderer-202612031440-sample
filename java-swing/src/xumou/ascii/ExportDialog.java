package xumou.ascii;

import java.awt.BorderLayout;
import java.awt.Dimension;
import java.awt.GridBagConstraints;
import java.awt.GridBagLayout;
import java.awt.Insets;
import java.awt.Window;
import java.io.File;
import java.util.Locale;

import javax.swing.BorderFactory;
import javax.swing.Box;
import javax.swing.BoxLayout;
import javax.swing.JButton;
import javax.swing.JCheckBox;
import javax.swing.JComboBox;
import javax.swing.JDialog;
import javax.swing.JFileChooser;
import javax.swing.JLabel;
import javax.swing.JOptionPane;
import javax.swing.JPanel;
import javax.swing.JSpinner;
import javax.swing.JTextField;
import javax.swing.SpinnerNumberModel;
import javax.swing.filechooser.FileNameExtensionFilter;

/**
 * 导出字符视频参数对话框（对应原版 ExportDialog / Python 版 XuMouExportDialog）。
 * <p>
 * 字段固定为：输出路径、编码 H.264/HEVC、封装 MP4/MKV、帧率、列数、质量三档、
 * GPU 加速选择、保留音频、背景填充，外加“源/输出信息”和“ffmpeg 状态 + 定位按钮”。
 * 对话框是模态的：导出过程中不能改参数，避免参数与任务不一致。
 */
public final class ExportDialog extends JDialog {

    /**
     * 序列化版本号（JDialog 可序列化，显式声明避免告警）。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 媒体信息（源分辨率、时长、是否有音轨）。
     */
    private final transient MediaInfo media;
    /**
     * 源视频绝对路径。
     */
    private final String sourcePath;
    /**
     * 输出路径输入框。
     */
    private final JTextField outputField = new JTextField(34);
    /**
     * 编码格式下拉框。
     */
    private final JComboBox<String> codecBox =
            new JComboBox<>(new String[]{"H.264（兼容性最好）", "HEVC / H.265（体积更小）"});
    /**
     * 封装格式下拉框。
     */
    private final JComboBox<String> containerBox = new JComboBox<>(new String[]{"MP4", "MKV"});
    /**
     * 质量三档下拉框。
     */
    private final JComboBox<String> qualityBox = new JComboBox<>(new String[]{"高质量", "标准", "小体积"});
    /**
     * GPU 加速偏好下拉框。
     */
    private final JComboBox<String> encoderBox = new JComboBox<>(new String[]{
            "自动（GPU 优先，失败回退 CPU）", "仅 CPU（libx264 / libx265）",
            "NVIDIA NVENC（失败回退 CPU）", "Intel Quick Sync（失败回退 CPU）",
            "AMD AMF（失败回退 CPU）"});
    /**
     * 帧率选择器（1~120，默认跟主界面一致）。
     */
    private final JSpinner fpsSpinner = new JSpinner(new SpinnerNumberModel(24, 1, 120, 1));
    /**
     * 列数选择器（10~800）。
     */
    private final JSpinner columnsSpinner = new JSpinner(new SpinnerNumberModel(300, 10, 800, 1));
    /**
     * 保留音频复选框。
     */
    private final JCheckBox audioBox = new JCheckBox("保留原视频声音（原视频无音频时自动忽略）");
    /**
     * 背景填充复选框。
     */
    private final JCheckBox fillBox = new JCheckBox("背景颜色填充");
    /**
     * 源/输出信息标签（列数、帧率变化时实时刷新）。
     */
    private final JLabel infoLabel = new JLabel(" ");
    /**
     * ffmpeg 状态标签（找不到时显示红色提示）。
     */
    private final JLabel ffmpegLabel = new JLabel(" ");
    /**
     * 用户确认后的导出配置；null 表示取消。
     */
    private transient VideoExporter.Config result = null;

    /**
     * 构造对话框（模态、不可调整大小，和原版一致）。
     */
    public ExportDialog(Window owner, MediaInfo info, int defaultColumns, int defaultFps,
                        boolean fill, String source) {
        // 调用 JDialog 的模态构造器，阻塞主窗口。
        super(owner, "导出字符视频", ModalityType.APPLICATION_MODAL);
        // 保存媒体信息。
        this.media = info;
        // 保存源路径。
        this.sourcePath = source;
        // 默认输出名：源文件同目录 + _ascii.mp4（真正保存时还会自动加序号防覆盖）。
        String base = source;
        // 去掉扩展名。
        int dot = base.lastIndexOf('.');
        // 有点才截断。
        if (dot > 0) {
            // 只保留主名。
            base = base.substring(0, dot);
        }
        // 默认输出路径。
        outputField.setText(base + "_ascii.mp4");
        // 默认帧率裁剪到 1~120（主界面是 1~60，这里放宽以兼容原版行为）。
        fpsSpinner.setValue(Math.max(1, Math.min(120, defaultFps)));
        // 默认列数裁剪到 10~800。
        columnsSpinner.setValue(Math.max(10, Math.min(800, defaultColumns)));
        // 背景填充跟主界面保持一致。
        fillBox.setSelected(fill);
        // 源视频有音轨才默认勾选保留音频。
        audioBox.setSelected(info.hasAudio);
        // 没有音轨时禁选，避免给用户“勾了也没用”的困惑。
        audioBox.setEnabled(info.hasAudio);
        // 构建界面。
        buildUi();
        // 参数变化时刷新信息区。
        fpsSpinner.addChangeListener(e -> updateInfo());
        // 列数变化也要刷新。
        columnsSpinner.addChangeListener(e -> updateInfo());
        // 编码格式变化要刷新（HEVC 时提示体积）。
        codecBox.addActionListener(e -> updateInfo());
        // 封装格式变化要刷新（MKV 时长提示不同）。
        containerBox.addActionListener(e -> updateInfo());
        // 首次刷新。
        updateInfo();
        // 自适应尺寸并居中。
        pack();
        // 固定大小，保持表单整齐。
        setResizable(false);
        // 相对父窗口居中。
        setLocationRelativeTo(owner);
    }

    /**
     * 搭建表单界面。
     */
    private void buildUi() {
        // 主面板：上下结构（表单 + 按钮）。
        JPanel root = new JPanel(new BorderLayout(0, 8));
        // 四周留白，视觉不贴边。
        root.setBorder(BorderFactory.createEmptyBorder(12, 12, 10, 12));
        // 表单用 GridBagLayout，标签右对齐、控件左对齐。
        JPanel form = new JPanel(new GridBagLayout());
        // 行计数器。
        int row = 0;
        // 输出路径行：标签 + 输入框 + 浏览按钮。
        row = addRow(form, row, "输出文件：", outputField);
        // 浏览按钮放在输入框右侧。
        JButton browse = new JButton("浏览...");
        // 点击后弹保存对话框。
        browse.addActionListener(e -> browseOutput());
        // 把按钮加到同一行（约束复用最后一行）。
        GridBagConstraints bc = new GridBagConstraints();
        // 放在第 2 列（0 标签、1 输入框、2 按钮）。
        bc.gridx = 2;
        // 同一行。
        bc.gridy = row - 1;
        // 左侧留 6 像素间距。
        bc.insets = new Insets(0, 6, 0, 0);
        // 靠左对齐。
        bc.anchor = GridBagConstraints.WEST;
        // 加入表单。
        form.add(browse, bc);
        // 编码格式行。
        row = addRow(form, row, "视频编码：", codecBox);
        // 封装格式行。
        row = addRow(form, row, "封装格式：", containerBox);
        // 帧率行。
        row = addRow(form, row, "输出帧率：", fpsSpinner);
        // 列数行。
        row = addRow(form, row, "字符列数：", columnsSpinner);
        // 质量行。
        row = addRow(form, row, "视频质量：", qualityBox);
        // GPU 加速行。
        row = addRow(form, row, "GPU 加速：", encoderBox);
        // 音频复选框单独占一行（跨两列）。
        row = addRow(form, row, "", audioBox);
        // 背景填充复选框。
        row = addRow(form, row, "", fillBox);
        // 信息区跨两列。
        GridBagConstraints ic = new GridBagConstraints();
        // 从第 0 列开始。
        ic.gridx = 0;
        // 当前行。
        ic.gridy = row;
        // 跨 3 列。
        ic.gridwidth = 3;
        // 横向填满。
        ic.fill = GridBagConstraints.HORIZONTAL;
        // 上下留白。
        ic.insets = new Insets(8, 0, 2, 0);
        // 靠左。
        ic.anchor = GridBagConstraints.WEST;
        // 加入信息标签。
        form.add(infoLabel, ic);
        // 行号推进。
        row++;
        // ffmpeg 状态：找不到时给红字提示。
        GridBagConstraints fc = new GridBagConstraints();
        // 列位置。
        fc.gridx = 0;
        // 行位置。
        fc.gridy = row;
        // 跨 3 列。
        fc.gridwidth = 3;
        // 横向填满。
        fc.fill = GridBagConstraints.HORIZONTAL;
        // 底部留白。
        fc.insets = new Insets(0, 0, 6, 0);
        // 靠左。
        fc.anchor = GridBagConstraints.WEST;
        // 长文本换行宽度。
        ffmpegLabel.setPreferredSize(new Dimension(560, 32));
        // 加入状态标签。
        form.add(ffmpegLabel, fc);
        // 行号推进。
        row++;
        // 「定位 ffmpeg」按钮：手动指定随包之外的 ffmpeg。
        JButton locate = new JButton("定位 ffmpeg...");
        // 点击后走校验 + 记忆流程。
        locate.addActionListener(e -> locateFfmpeg());
        // 定位按钮单独一行靠左。
        GridBagConstraints lc = new GridBagConstraints();
        // 第 0 列。
        lc.gridx = 0;
        // 当前行。
        lc.gridy = row;
        // 跨 3 列。
        lc.gridwidth = 3;
        // 靠左。
        lc.anchor = GridBagConstraints.WEST;
        // 加入表单。
        form.add(locate, lc);
        // 表单放进主面板中部。
        root.add(form, BorderLayout.CENTER);
        // 按钮区：开始导出 / 取消。
        JPanel buttons = new JPanel();
        // 右对齐用 BoxLayout + 弹簧。
        buttons.setLayout(new BoxLayout(buttons, BoxLayout.X_AXIS));
        // 左侧弹簧把按钮推到右边。
        buttons.add(Box.createHorizontalGlue());
        // 开始导出按钮。
        JButton ok = new JButton("开始导出");
        // 点击后校验并生成配置。
        ok.addActionListener(e -> accept());
        // 取消按钮。
        JButton cancel = new JButton("取消");
        // 点击直接关闭对话框（result 保持 null）。
        cancel.addActionListener(e -> dispose());
        // 加入按钮区。
        buttons.add(ok);
        // 两个按钮之间留间距。
        buttons.add(Box.createHorizontalStrut(8));
        // 加入取消按钮。
        buttons.add(cancel);
        // 按钮区放底部。
        root.add(buttons, BorderLayout.SOUTH);
        // 设置内容面板。
        setContentPane(root);
        // ESC 等同取消。
        getRootPane().registerKeyboardAction(e -> dispose(),
                javax.swing.KeyStroke.getKeyStroke("ESCAPE"), javax.swing.JComponent.WHEN_IN_FOCUSED_WINDOW);
        // 刷新 ffmpeg 状态文字。
        refreshFfmpegLabel();
    }

    /**
     * 往表单里加一行“标签 + 控件”，返回下一行的行号。
     */
    private int addRow(JPanel form, int row, String label, java.awt.Component field) {
        // 标签约束：右对齐、第 0 列。
        GridBagConstraints lc = new GridBagConstraints();
        // 第 0 列。
        lc.gridx = 0;
        // 当前行。
        lc.gridy = row;
        // 右侧留 8 像素，标签不贴控件。
        lc.insets = new Insets(3, 0, 3, 8);
        // 靠右对齐。
        lc.anchor = GridBagConstraints.EAST;
        // 空标签（复选框行）不加控件，省得出现空白列。
        if (!label.isEmpty()) {
            // 加入标签。
            form.add(new JLabel(label), lc);
        }
        // 控件约束：第 1 列。
        GridBagConstraints fc = new GridBagConstraints();
        // 第 1 列。
        fc.gridx = 1;
        // 当前行。
        fc.gridy = row;
        // 上下留 3 像素。
        fc.insets = new Insets(3, 0, 3, 0);
        // 靠左。
        fc.anchor = GridBagConstraints.WEST;
        // 横向填满（输入框需要）。
        fc.fill = GridBagConstraints.HORIZONTAL;
        // 权重 1 让输入框占满剩余宽度。
        fc.weightx = 1.0;
        // 加入控件。
        form.add(field, fc);
        // 返回下一行行号。
        return row + 1;
    }

    /**
     * 刷新“源/输出信息”标签，让用户在导出前确认分辨率和帧数。
     */
    private void updateInfo() {
        // 帧率（整数）。
        int fps = ((Number) fpsSpinner.getValue()).intValue();
        // 列数（整数）。
        int columns = ((Number) columnsSpinner.getValue()).intValue();
        // 行数按 4×8 字符格换算。
        int rows = XuMouAsciiEngine.rowCount(media.width, media.height, columns,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H);
        // 第一行：源视频信息。
        StringBuilder sb = new StringBuilder();
        // 源分辨率。
        sb.append("源视频 ").append(media.width).append('×').append(media.height);
        // 时长（保留一位小数）。
        sb.append(" · ").append(String.format(Locale.ROOT, "%.1f", media.duration)).append(" 秒");
        // 音频标记。
        sb.append(media.hasAudio ? " · 含音频" : " · 无音频");
        // 换行进入输出信息。
        sb.append('\n');
        // 输出布局。
        sb.append("输出 ").append(columns).append(" 列 × ").append(rows).append(" 行 · ")
                .append(columns * XuMouAsciiEngine.CELL_W).append('×')
                .append(rows * XuMouAsciiEngine.CELL_H).append(" px · ").append(fps).append(" fps");
        // 时长已知时给预计帧数。
        if (media.duration > 0) {
            // 期望帧数 = 时长 × 帧率（至少 1 帧）。
            sb.append(" · 约 ").append(Math.max(1L, Math.round(media.duration * fps))).append(" 帧");
        }
        // 写到标签上（HTML 让换行生效）。
        infoLabel.setText("<html>" + sb.toString().replace("\n", "<br>") + "</html>");
    }

    /**
     * 刷新 ffmpeg 状态：找到显示路径，找不到显示引导文案。
     */
    private void refreshFfmpegLabel() {
        // 找 ffmpeg。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 找到就显示路径（绿色文字）。
        if (!ffmpeg.isEmpty()) {
            // 显示完整路径，方便用户确认用的是哪个版本。
            ffmpegLabel.setText("<html>FFmpeg：" + ffmpeg + "</html>");
            // 正常色。
            ffmpegLabel.setForeground(new java.awt.Color(0x333333));
        } else {
            // 找不到时给出明确引导（红色文字）。
            ffmpegLabel.setText("<html>未找到 ffmpeg：程序会优先使用与程序同目录的 ffmpeg 文件夹；"
                    + "如果电脑上没有，请点下方按钮手动定位 ffmpeg.exe。</html>");
            // 错误色。
            ffmpegLabel.setForeground(new java.awt.Color(0xC62828));
        }
    }

    /**
     * 选择输出文件；扩展名跟随封装格式。
     */
    private void browseOutput() {
        // MKV 还是 MP4。
        boolean mkv = "MKV".equals(containerBox.getSelectedItem());
        // 对应扩展名。
        String ext = mkv ? ".mkv" : ".mp4";
        // 文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("导出字符视频");
        // 默认文件名。
        chooser.setSelectedFile(new File(outputField.getText().trim()));
        // 只显示对应封装的文件类型。
        chooser.setFileFilter(new FileNameExtensionFilter(mkv ? "Matroska 视频 (*.mkv)" : "MP4 视频 (*.mp4)",
                ext.substring(1)));
        // 弹出保存对话框。
        if (chooser.showSaveDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 用户取消就保持原值。
            return;
        }
        // 取用户选的路径。
        File chosen = chooser.getSelectedFile();
        // 主名（去掉可能已有的扩展名）。
        String name = chosen.getAbsolutePath();
        // 统一扩展名，避免 mp4 内容写成 .mkv。
        if (!name.toLowerCase(Locale.ROOT).endsWith(ext)) {
            // 去掉旧扩展名再加正确的。
            int dot = name.lastIndexOf('.');
            // 有点且不在路径分隔符后（避免误删目录名里的点）才截断。
            if (dot > name.lastIndexOf(File.separatorChar)) {
                // 截掉旧扩展名。
                name = name.substring(0, dot);
            }
            // 补上正确扩展名。
            name = name + ext;
        }
        // 写回输入框。
        outputField.setText(name);
    }

    /**
     * 手动定位 ffmpeg：校验 `-version` 通过后记住路径。
     */
    private void locateFfmpeg() {
        // 文件选择器。
        JFileChooser chooser = new JFileChooser();
        // 标题。
        chooser.setDialogTitle("请选择 ffmpeg.exe");
        // 只显示 exe，减少误选。
        chooser.setFileFilter(new FileNameExtensionFilter("ffmpeg 可执行文件 (*.exe)", "exe"));
        // 从当前工作目录开始找。
        chooser.setCurrentDirectory(new File(FFmpegTools.appDir()));
        // 弹出选择框。
        if (chooser.showOpenDialog(this) != JFileChooser.APPROVE_OPTION) {
            // 取消就什么都不做。
            return;
        }
        // 取选中的路径。
        String path = chooser.getSelectedFile().getAbsolutePath();
        // 校验并记忆；失败说明选错了文件。
        if (FFmpegTools.rememberFfmpeg(path)) {
            // 成功提示。
            JOptionPane.showMessageDialog(this, "已记住 ffmpeg 路径：\n" + path, "定位 ffmpeg",
                    JOptionPane.INFORMATION_MESSAGE);
        } else {
            // 失败提示（可能选成了 ffplay 或损坏的 exe）。
            JOptionPane.showMessageDialog(this, "这个文件不是可用的 ffmpeg（`ffmpeg -version` 执行失败）。",
                    "定位 ffmpeg", JOptionPane.WARNING_MESSAGE);
        }
        // 刷新状态文字。
        refreshFfmpegLabel();
    }

    /**
     * 校验参数并生成导出配置；不在这里启动导出，由主窗口统一管理进度与取消。
     */
    private void accept() {
        // 取输出路径并去掉首尾空格与引号（用户从资源管理器复制时常带引号）。
        String path = outputField.getText().trim().replace("\"", "");
        // 空路径提示。
        if (path.isEmpty()) {
            // 警告后留在对话框。
            JOptionPane.showMessageDialog(this, "请先选择输出文件。", "导出字符视频",
                    JOptionPane.WARNING_MESSAGE);
            // 中断流程。
            return;
        }
        // 输出目录必须存在。
        File dir = new File(path).getAbsoluteFile().getParentFile();
        // 不存在就提示。
        if (dir == null || !dir.isDirectory()) {
            // 明确告诉用户目录不存在。
            JOptionPane.showMessageDialog(this, "输出目录不存在：\n" + dir, "导出字符视频",
                    JOptionPane.WARNING_MESSAGE);
            // 中断流程。
            return;
        }
        // 输出不能与源视频相同。
        if (new File(path).getAbsoluteFile().equals(new File(sourcePath).getAbsoluteFile())) {
            // 提示换名字。
            JOptionPane.showMessageDialog(this, "输出文件不能与原视频相同，请换一个文件名。", "导出字符视频",
                    JOptionPane.WARNING_MESSAGE);
            // 中断流程。
            return;
        }
        // 没有 ffmpeg 就不能导出。
        if (FFmpegTools.findFFmpeg().isEmpty()) {
            // 提示先定位。
            JOptionPane.showMessageDialog(this, "未找到 ffmpeg，无法导出视频。请先点「定位 ffmpeg...」。",
                    "导出字符视频", JOptionPane.WARNING_MESSAGE);
            // 中断流程。
            return;
        }
        // 组装配置对象。
        VideoExporter.Config cfg = new VideoExporter.Config();
        // 输入源。
        cfg.inputPath = sourcePath;
        // 输出路径（重名会自动加序号，绝不覆盖）。
        cfg.outputPath = path;
        // 列数。
        cfg.columns = ((Number) columnsSpinner.getValue()).intValue();
        // 帧率。
        cfg.fps = ((Number) fpsSpinner.getValue()).intValue();
        // 编码器偏好（中文选项 → 内部枚举字符串）。
        cfg.encoderPreference = encoderPreference();
        // 编码格式：HEVC 选项以 “HEVC” 开头。
        cfg.hevc = String.valueOf(codecBox.getSelectedItem()).startsWith("HEVC");
        // 质量档位（0 高 / 1 标准 / 2 小体积）。
        cfg.quality = qualityIndex();
        // 背景填充。
        cfg.fillBackground = fillBox.isSelected();
        // 封装格式。
        cfg.matroska = "MKV".equals(containerBox.getSelectedItem());
        // 保留音频（源无音轨时导出器内部会自动忽略）。
        cfg.includeAudio = audioBox.isSelected();
        // 保存结果供主窗口读取。
        this.result = cfg;
        // 关闭对话框。
        dispose();
    }

    /**
     * 中文下拉框 → 内部编码器偏好字符串。
     */
    private String encoderPreference() {
        // 取当前选项序号（与下拉框顺序一致）。
        int index = encoderBox.getSelectedIndex();
        // 0=auto、1=cpu、2=nvenc、3=qsv、4=amf。
        switch (index) {
            // 仅 CPU。
            case 1:
                // 软编码。
                return "cpu";
            // NVIDIA。
            case 2:
                // NVENC。
                return "nvenc";
            // Intel。
            case 3:
                // Quick Sync。
                return "qsv";
            // AMD。
            case 4:
                // AMF。
                return "amf";
            // 其它（含 0）都是自动。
            default:
                // 自动：GPU 优先、失败回退 CPU。
                return "auto";
        }
    }

    /**
     * 中文质量下拉框 → 0/1/2。
     */
    private int qualityIndex() {
        // 取当前选项序号：0 高质量、1 标准、2 小体积。
        return Math.max(0, Math.min(2, qualityBox.getSelectedIndex()));
    }

    /**
     * 取用户确认的配置；返回 null 表示用户取消了对话框。
     */
    public VideoExporter.Config getConfig() {
        // 主窗口在对话框关闭后读取。
        return result;
    }
}
