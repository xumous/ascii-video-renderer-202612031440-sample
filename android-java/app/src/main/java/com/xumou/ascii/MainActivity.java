package com.xumou.ascii;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.view.Menu;
import android.view.MenuItem;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.SeekBar;
import android.widget.TextView;
import android.widget.Toast;

import java.io.IOException;
import java.util.Locale;

/**
 * 徐某 ASCII 字符视频播放/导出器 —— 主界面（单 Activity，全部功能在这一个页面）。
 * <p>
 * 设计说明（为什么这么写）：
 * 1. 只用 android.app.Activity + 原生控件，不引入 AndroidX：依赖为零，构建时不需要下载任何 AAR，
 * 任何 Android 9+ 设备都能跑。
 * 2. 所有耗时操作（打开文件、解码、渲染、导出）都在后台线程，主线程只做“换位图 + 改文字”，
 * 所以 24fps 播放时拖动滑块也不会卡。
 * 3. 文件选择用 SAF（ACTION_OPEN_DOCUMENT），不需要读取存储权限；
 * 只有 API 28 及以下“写公共目录”时才申请 WRITE_EXTERNAL_STORAGE。
 * 4. 导出视频带进度对话框 + 取消按钮，取消后导出器会删除临时文件，不留半成品。
 */
public class MainActivity extends Activity implements AsciiPlayer.Listener {

    /**
     * 日志标签。
     */
    private static final String TAG = "XuMouMain";
    /**
     * 选择视频的请求码。
     */
    private static final int REQ_OPEN_VIDEO = 1001;
    /**
     * 选择图片的请求码。
     */
    private static final int REQ_OPEN_IMAGE = 1002;
    /**
     * 申请写存储权限的请求码（仅 API 28 及以下）。
     */
    private static final int REQ_WRITE_PERM = 1003;

    /**
     * 字符画画布。
     */
    private AsciiView asciiView;
    /**
     * 左下角操作提示。
     */
    private TextView txtHint;
    /**
     * 右下角尺寸信息。
     */
    private TextView txtSize;
    /**
     * 列数标签。
     */
    private TextView lblColumns;
    /**
     * 帧率标签。
     */
    private TextView lblFps;
    /**
     * 音量标签。
     */
    private TextView lblVolume;
    /**
     * 列数滑块。
     */
    private SeekBar sbColumns;
    /**
     * 帧率滑块。
     */
    private SeekBar sbFps;
    /**
     * 音量滑块。
     */
    private SeekBar sbVolume;
    /**
     * 背景填充开关。
     */
    private CheckBox chkFill;
    /**
     * 循环播放开关。
     */
    private CheckBox chkLoop;
    /**
     * 播放/暂停按钮（文字随状态变化）。
     */
    private Button btnPlayPause;

    /**
     * 播放控制器。
     */
    private AsciiPlayer player;
    /**
     * 当前打开的媒体地址（导出时要用）。
     */
    private Uri currentUri;
    /**
     * 当前媒体是不是视频。
     */
    private boolean currentIsVideo;

    /**
     * 等待权限授予后要执行的动作（保存 PNG/TXT/视频）。
     */
    private Runnable pendingPermissionAction;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        // 调用父类，完成 Activity 基础初始化。
        super.onCreate(savedInstanceState);
        // 绑定布局（单页：画布 + 状态栏 + 控制面板）。
        setContentView(R.layout.activity_main);
        // 标题栏显示应用名与署名。
        setTitle(R.string.title_main);
        // 找控件并初始化。
        bindViews();
        // 创建播放控制器，回调就是本 Activity。
        player = new AsciiPlayer(this, this);
        // 应用默认参数：列数 300、帧率 24、音量 50（与原版一致）。
        applyControlsToPlayer();
        // 状态栏先显示默认提示。
        updateSizeText(0, 0);
        // 后台跑一次自检并写日志（不影响启动速度）。
        runSelfTestInBackground(false);
        // 如果是从“分享/打开方式”进来的，直接打开对应媒体。
        handleViewIntent(getIntent());
    }

    /**
     * 找到布局里的所有控件。
     */
    private void bindViews() {
        // 画布。
        asciiView = findViewById(R.id.view_ascii);
        // 左状态文字。
        txtHint = findViewById(R.id.txt_hint);
        // 右尺寸文字。
        txtSize = findViewById(R.id.txt_size);
        // 列数标签。
        lblColumns = findViewById(R.id.lbl_columns);
        // 帧率标签。
        lblFps = findViewById(R.id.lbl_fps);
        // 音量标签。
        lblVolume = findViewById(R.id.lbl_volume);
        // 列数滑块。
        sbColumns = findViewById(R.id.sb_columns);
        // 帧率滑块。
        sbFps = findViewById(R.id.sb_fps);
        // 音量滑块。
        sbVolume = findViewById(R.id.sb_volume);
        // 填充开关。
        chkFill = findViewById(R.id.chk_fill);
        // 循环开关。
        chkLoop = findViewById(R.id.chk_loop);
        // 播放/暂停按钮。
        btnPlayPause = findViewById(R.id.btn_play_pause);

        // 打开视频。
        findViewById(R.id.btn_open_video).setOnClickListener(v -> pickMedia(true));
        // 打开图片。
        findViewById(R.id.btn_open_image).setOnClickListener(v -> pickMedia(false));
        // 播放/暂停切换。
        btnPlayPause.setOnClickListener(v -> togglePlayPause());
        // 停止。
        findViewById(R.id.btn_stop).setOnClickListener(v -> player.stop());
        // 保存 PNG。
        findViewById(R.id.btn_save_png).setOnClickListener(v -> savePng());
        // 导出 TXT。
        findViewById(R.id.btn_export_txt).setOnClickListener(v -> exportTxt());
        // 导出视频。
        findViewById(R.id.btn_export_video).setOnClickListener(v -> exportVideo());
        // 自检。
        findViewById(R.id.btn_selftest).setOnClickListener(v -> runSelfTestInBackground(true));
        // 关于。
        findViewById(R.id.btn_about).setOnClickListener(v -> showAbout());

        // 列数滑块：progress 0~790，实际列数 = progress + 10。
        sbColumns.setOnSeekBarChangeListener(new SimpleSeekListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                // 换算成真实列数。
                int cols = progress + XuMouAsciiEngine.MIN_COLUMNS;
                // 更新标签。
                lblColumns.setText("列数：" + cols + "（字符格 4×8 px）");
                // 同步给播放器（静态图片会立刻重绘）。
                player.setColumns(cols);
                // 视频模式：用当前记录的行数估算尺寸提示（下一帧会刷新成准确值）。
                txtSize.setText(cols + "×? · 字符 4×8 px · 输出 " + (cols * 4) + "×? · 徐某");
            }
        });
        // 帧率滑块：progress 0~59，实际帧率 = progress + 1。
        sbFps.setOnSeekBarChangeListener(new SimpleSeekListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                // 换算成真实帧率。
                int fps = progress + 1;
                // 更新标签。
                lblFps.setText("帧率：" + fps + " fps");
                // 同步给播放器。
                player.setFps(fps);
            }
        });
        // 音量滑块：0~100 直接对应百分比。
        sbVolume.setOnSeekBarChangeListener(new SimpleSeekListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                // 更新标签。
                lblVolume.setText("音量：" + progress);
                // 实时改音轨音量。
                player.setVolume(progress);
            }
        });
        // 背景填充开关。
        chkFill.setOnCheckedChangeListener((b, checked) -> player.setFillBackground(checked));
        // 循环播放开关。
        chkLoop.setOnCheckedChangeListener((b, checked) -> player.setLoop(checked));
    }

    /**
     * 把界面上的滑块/开关值一次性同步给播放器。
     */
    private void applyControlsToPlayer() {
        // 列数 = 滑块值 + 10。
        player.setColumns(sbColumns.getProgress() + XuMouAsciiEngine.MIN_COLUMNS);
        // 帧率 = 滑块值 + 1。
        player.setFps(sbFps.getProgress() + 1);
        // 音量 = 滑块值。
        player.setVolume(sbVolume.getProgress());
        // 背景填充。
        player.setFillBackground(chkFill.isChecked());
        // 循环播放。
        player.setLoop(chkLoop.isChecked());
    }

    /**
     * 播放/暂停按钮逻辑。
     */
    private void togglePlayPause() {
        // 没有打开视频就提示。
        if (!player.hasMedia() || !currentIsVideo) {
            // 轻提示。
            toast("请先打开视频");
            // 结束。
            return;
        }
        // 根据按钮文字判断当前状态。
        boolean playing = "暂停".contentEquals(btnPlayPause.getText());
        // 正在播放 → 暂停。
        if (playing) {
            // 暂停播放与声音。
            player.pause();
            // 按钮变成“继续”。
            btnPlayPause.setText("继续");
        } else {
            // 继续/开始播放。
            player.play();
            // 按钮变成“暂停”。
            btnPlayPause.setText("暂停");
        }
    }

    /**
     * 用系统文件选择器挑视频或图片（SAF，无需读存储权限）。
     */
    private void pickMedia(boolean video) {
        // 构造 ACTION_OPEN_DOCUMENT，允许长期访问该 Uri（配合 takePersistableUriPermission）。
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        // 必须能“打开”而不是“获取内容”。
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        // 限定 MIME 类型：视频或图片。
        intent.setType(video ? "video/*" : "image/*");
        // 允许一次多选（这里只用第一个，保持行为简单）。
        intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false);
        // 启动选择器，用请求码区分类型。
        try {
            // 带返回结果启动。
            startActivityForResult(intent, video ? REQ_OPEN_VIDEO : REQ_OPEN_IMAGE);
        } catch (Exception e) {
            // 个别精简系统没有文件选择器，给出提示。
            toast("系统没有可用的文件选择器：" + e.getMessage());
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        // 先交给父类（有些系统组件依赖它）。
        super.onActivityResult(requestCode, resultCode, data);
        // 用户取消选择。
        if (resultCode != RESULT_OK || data == null || data.getData() == null) {
            // 直接返回。
            return;
        }
        // 拿到的 Uri。
        Uri uri = data.getData();
        // 申请长期读权限，避免重启后失效（部分 provider 不支持，失败也不影响本次）。
        try {
            // 持久化读权限。
            getContentResolver().takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION);
        } catch (Exception ignored) {
            // 不支持就算了，本次仍可读。
        }
        // 按请求码决定打开视频还是图片。
        if (requestCode == REQ_OPEN_VIDEO) {
            // 打开视频。
            openVideo(uri);
        } else if (requestCode == REQ_OPEN_IMAGE) {
            // 打开图片。
            openImage(uri);
        }
    }

    /**
     * 打开视频（后台线程探测信息 + 启动播放）。
     */
    private void openVideo(Uri uri) {
        // 记住当前地址。
        currentUri = uri;
        // 标记为视频。
        currentIsVideo = true;
        // 状态提示。
        txtHint.setText("正在打开视频…");
        // 画布清空，避免误导。
        asciiView.setAsciiBitmap(null);
        // 后台打开（probe 可能访问网络/慢速 provider，不能放主线程）。
        new Thread(() -> {
            try {
                // 打开并自动播放。
                player.openVideo(uri);
            } catch (IOException e) {
                // 回到主线程提示错误。
                runOnUiThread(() -> {
                    // 状态文字。
                    txtHint.setText("打开失败");
                    // 画布提示。
                    asciiView.setHintText("无法打开该视频\n" + e.getMessage());
                    // 弹窗说明。
                    toast("打开视频失败：" + e.getMessage());
                });
            }
        }, "XuMouOpenVideo").start();
    }

    /**
     * 打开图片（后台线程解码 + 渲染）。
     */
    private void openImage(Uri uri) {
        // 记住当前地址。
        currentUri = uri;
        // 标记不是视频。
        currentIsVideo = false;
        // 状态提示。
        txtHint.setText("正在打开图片…");
        // 后台解码。
        new Thread(() -> {
            try {
                // 打开并渲染第一帧。
                player.openImage(uri);
            } catch (IOException e) {
                // 主线程提示。
                runOnUiThread(() -> {
                    // 状态文字。
                    txtHint.setText("打开失败");
                    // 画布提示。
                    asciiView.setHintText("无法打开该图片\n" + e.getMessage());
                    // 弹窗。
                    toast("打开图片失败：" + e.getMessage());
                });
            }
        }, "XuMouOpenImage").start();
    }

    /**
     * 处理外部“用本应用打开”的 Intent。
     */
    private void handleViewIntent(Intent intent) {
        // 空 Intent 直接返回。
        if (intent == null || intent.getData() == null) {
            // 无操作。
            return;
        }
        // 只处理 VIEW 动作。
        if (!Intent.ACTION_VIEW.equals(intent.getAction())) {
            // 无操作。
            return;
        }
        // 取 Uri 与 MIME。
        Uri uri = intent.getData();
        // MIME 可能为空，用 type 兜底。
        String type = intent.getType();
        // 视频类型：走打开视频。
        if (type != null && type.startsWith("video/")) {
            // 打开视频。
            openVideo(uri);
        } else if (type != null && type.startsWith("image/")) {
            // 打开图片。
            openImage(uri);
        }
    }

    // ------------------------------------------------------------------
    // AsciiPlayer.Listener 的三个回调（都在后台线程被调用，必须切回主线程）
    // ------------------------------------------------------------------

    @Override
    public void onAsciiFrame(Bitmap bmp, int cols, int rows) {
        // 切到主线程再碰 UI。
        runOnUiThread(() -> {
            // 设置画布位图（null 表示清空）。
            asciiView.setAsciiBitmap(bmp);
            // 更新尺寸状态。
            updateSizeText(cols, rows);
        });
    }

    @Override
    public void onState(String state) {
        // 切到主线程更新文字。
        runOnUiThread(() -> {
            // 左下角提示。
            txtHint.setText(state);
            // 播放状态决定按钮文字。
            if (currentIsVideo) {
                // 取用于判断的字符串（防空指针）。
                String s = (state == null) ? "" : state;
                // 停止/播放结束/取消导出后按钮回到“播放”，避免用户误以为还能“暂停”。
                if (s.contains("已停止") || s.contains("播放结束") || s.contains("已取消")) {
                    // 按钮显示“播放”。
                    btnPlayPause.setText("播放");
                } else if (s.contains("暂停")) {
                    // 暂停状态显示“继续”。
                    btnPlayPause.setText("继续");
                } else {
                    // 其余（正在播放/继续播放）显示“暂停”。
                    btnPlayPause.setText("暂停");
                }
            }
        });
    }

    @Override
    public void onError(String message) {
        // 切到主线程提示。
        runOnUiThread(() -> {
            // 状态栏文字。
            txtHint.setText(message);
            // 弹窗提示（用短 Toast，避免打断播放）。
            toast(message);
        });
    }

    /**
     * 更新右下角“列×行 · 字符 4×8 px · 输出 W×H · 徐某”。
     */
    private void updateSizeText(int cols, int rows) {
        // 没数据时显示占位。
        if (cols <= 0 || rows <= 0) {
            // 写成占位符，保持署名。
            txtSize.setText("— · 字符 4×8 px · 徐某");
            // 结束。
            return;
        }
        // 输出像素尺寸 = 列×4 与 行×8。
        int w = cols * XuMouAsciiEngine.CELL_W;
        // 输出高度。
        int h = rows * XuMouAsciiEngine.CELL_H;
        // 组装文字。
        txtSize.setText(String.format(Locale.ROOT, "%d×%d · 字符 4×8 px · 输出 %d×%d · 徐某",
                cols, rows, w, h));
    }

    // ------------------------------------------------------------------
    // 保存 PNG / 导出 TXT
    // ------------------------------------------------------------------

    /**
     * 保存当前字符画为 PNG（写入公共 Pictures）。
     */
    private void savePng() {
        // 当前位图。
        Bitmap bmp = asciiView.getAsciiBitmap();
        // 没有内容就提示。
        if (bmp == null || bmp.isRecycled()) {
            // Toast 提示。
            toast("还没有可保存的字符画，请先打开视频/图片");
            // 结束。
            return;
        }
        // 先在主线程复制一份：播放时后台线程可能很快覆盖双缓冲的另一张图，
        // 复制后保存的就是“按下按钮那一刻”的画面。
        final Bitmap copy = bmp.copy(Bitmap.Config.ARGB_8888, false);
        // 需要写权限时先申请。
        ensureStoragePermission(() -> new Thread(() -> {
            try {
                // 生成带时间戳的文件名。
                String base = MediaStoreHelper.timestampPrefix() + "-" + player.getColumns() + "col";
                // 保存 PNG。
                Uri uri = MediaStoreHelper.savePng(this, copy, base);
                // 主线程提示成功。
                runOnUiThread(() -> toast("已保存 PNG：" + uri));
            } catch (IOException e) {
                // 主线程提示失败。
                runOnUiThread(() -> toast("保存 PNG 失败：" + e.getMessage()));
            } finally {
                // 复制出来的位图用完回收。
                copy.recycle();
            }
        }, "XuMouSavePng").start());
    }

    /**
     * 把当前画面导出为 TXT 字符画（写入公共 Download）。
     */
    private void exportTxt() {
        // 取最近一帧的网格数据（播放/图片渲染时都会记录）。
        int[] grid = player.getLastGrid();
        // 列数。
        int cols = player.getLastCols();
        // 行数。
        int rows = player.getLastRows();
        // 没有数据就提示。
        if (grid == null || cols <= 0 || rows <= 0) {
            // Toast。
            toast("还没有可导出的字符画，请先打开视频/图片");
            // 结束。
            return;
        }
        // 需要写权限时先申请。
        ensureStoragePermission(() -> new Thread(() -> {
            try {
                // 生成文本（网格已固定，不受后续播放影响）。
                String text = XuMouAsciiEngine.textOfGrid(grid, cols, rows);
                // 文件名带列数，方便对比不同列数的效果。
                String base = MediaStoreHelper.timestampPrefix() + "-" + cols + "col";
                // 写入下载目录。
                Uri uri = MediaStoreHelper.saveText(this, text, base);
                // 主线程提示。
                runOnUiThread(() -> toast("已导出 TXT：" + uri + "（" + cols + "×" + rows + "）"));
            } catch (IOException e) {
                // 失败提示。
                runOnUiThread(() -> toast("导出 TXT 失败：" + e.getMessage()));
            }
        }, "XuMouSaveTxt").start());
    }

    // ------------------------------------------------------------------
    // 导出字符视频
    // ------------------------------------------------------------------

    /**
     * 导出整段字符视频（带进度与取消）。
     */
    private void exportVideo() {
        // 必须是视频。
        if (!currentIsVideo || !player.hasMedia()) {
            // 提示。
            toast("请先打开视频");
            // 结束。
            return;
        }
        // 媒体信息（导出参数依赖它）。
        final MediaInfo info = player.getMediaInfo();
        // 信息为空说明还没探测完。
        if (info == null) {
            // 提示。
            toast("视频信息还在读取，请稍候再试");
            // 结束。
            return;
        }
        // 源地址。
        final Uri src = currentUri;
        // 当前列数。
        final int cols = player.getColumns();
        // 当前帧率。
        final int fps = player.getFps();
        // 当前填充开关。
        final boolean fill = chkFill.isChecked();
        // 组装进度对话框的内容视图。
        LinearLayout box = new LinearLayout(this);
        // 垂直排列。
        box.setOrientation(LinearLayout.VERTICAL);
        // 内边距（dp 转 px）。
        int pad = (int) (16 * getResources().getDisplayMetrics().density);
        // 四边留白。
        box.setPadding(pad, pad, pad, pad);
        // 进度文字。
        TextView tv = new TextView(this);
        // 初始文案。
        tv.setText("准备导出…");
        // 加到布局。
        box.addView(tv);
        // 水平进度条。
        ProgressBar bar = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        // 最大值 100（百分比）。
        bar.setMax(100);
        // 当前 0。
        bar.setProgress(0);
        // 加到布局。
        box.addView(bar);
        // 取消按钮。
        Button cancel = new Button(this);
        // 文案。
        cancel.setText("取消导出");
        // 加到布局。
        box.addView(cancel);
        // 创建对话框。
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("导出字符视频")
                .setView(box)
                .setCancelable(false)
                .create();
        // 取消标志（导出线程定期检查）。
        final boolean[] cancelled = {false};
        // 取消按钮：只置标志，真正清理在导出线程里做。
        cancel.setOnClickListener(v -> {
            // 置标志。
            cancelled[0] = true;
            // 界面反馈。
            tv.setText("正在取消并清理临时文件…");
        });
        // 显示对话框。
        dialog.show();
        // 后台导出。
        new Thread(() -> {
            try {
                // 调用导出器（内部已完成帧数/时长双重校验）。
                VideoExporter.Result result = VideoExporter.export(this, src, info, cols, fps, fill,
                        VideoExporter.QUALITY_MID, new VideoExporter.Listener() {
                            @Override
                            public void onProgress(int percent, long rendered, long expected) {
                                // 切主线程刷新进度条与文字。
                                runOnUiThread(() -> {
                                    // 进度条。
                                    bar.setProgress(percent);
                                    // 文字：百分比 + 帧数。
                                    tv.setText(String.format(Locale.ROOT,
                                            "正在编码 %d%%（%d/%d 帧）", percent, rendered, expected));
                                });
                            }

                            @Override
                            public void onStage(String stage) {
                                // 切主线程刷新阶段文字。
                                runOnUiThread(() -> tv.setText(stage));
                            }

                            @Override
                            public boolean isCancelled() {
                                // 读取取消标志。
                                return cancelled[0];
                            }
                        });
                // 完成：主线程关闭对话框并汇报结果。
                runOnUiThread(() -> {
                    // 关闭进度框。
                    dialog.dismiss();
                    // 结果说明（含实际/期望帧数与分辨率）。
                    String msg = String.format(Locale.ROOT,
                            "导出完成\n文件：%s\n帧数：%d / %d\n编码分辨率：%d×%d\n音轨：%s",
                            result.uri, result.frames, result.expected, result.outW, result.outH,
                            result.withAudio ? "已复制源音轨" : "无");
                    // 弹窗展示。
                    new AlertDialog.Builder(this)
                            .setTitle("导出字符视频")
                            .setMessage(msg)
                            .setPositiveButton("好", null)
                            .show();
                    // 状态栏提示。
                    txtHint.setText("导出完成：" + result.frames + " 帧");
                });
            } catch (VideoExporter.CancelledException e) {
                // 用户取消：关闭对话框并提示。
                runOnUiThread(() -> {
                    // 关闭进度框。
                    dialog.dismiss();
                    // 提示。
                    toast("已取消导出，临时文件已清理");
                    // 状态栏。
                    txtHint.setText("已取消导出");
                });
            } catch (IOException e) {
                // 导出失败（含“导出中断”校验失败）：关闭对话框并展示原因。
                runOnUiThread(() -> {
                    // 关闭进度框。
                    dialog.dismiss();
                    // 弹窗展示失败细节。
                    new AlertDialog.Builder(this)
                            .setTitle("导出失败")
                            .setMessage(e.getMessage() + "\n\n半成品已删除，公共目录没有残留文件。")
                            .setPositiveButton("好", null)
                            .show();
                    // 状态栏。
                    txtHint.setText("导出失败");
                });
            } catch (Throwable t) {
                // 兜底：任何未预期异常都不能让应用崩溃。
                runOnUiThread(() -> {
                    // 关闭对话框。
                    dialog.dismiss();
                    // 提示。
                    toast("导出异常：" + t);
                });
            }
        }, "XuMouExportVideo").start();
    }

    // ------------------------------------------------------------------
    // 自检 / 关于 / 权限 / 工具方法
    // ------------------------------------------------------------------

    /**
     * 后台执行自检；showDialog=true 时把结果显示在弹窗里。
     */
    private void runSelfTestInBackground(boolean showDialog) {
        // 后台线程跑，避免自检的位图运算卡住界面。
        new Thread(() -> {
            // 执行自检。
            String report = SelfTest.run();
            // 需要弹窗时切主线程显示。
            if (showDialog) {
                // 切主线程。
                runOnUiThread(() -> new AlertDialog.Builder(this)
                        .setTitle("自检结果")
                        .setMessage(report)
                        .setPositiveButton("好", null)
                        .show());
            }
        }, "XuMouSelfTest").start();
    }

    /**
     * 关于对话框：版本名、功能说明、署名。
     */
    private void showAbout() {
        // 组装正文。
        String msg = XuMouAsciiEngine.styleName() + "\n\n" + XuMouAsciiEngine.styleDetail()
                + "\n\n字符格：4×8 px · 列数 10~800 · 帧率 1~60 fps\n"
                + "图集：95 个可打印 ASCII（与 Qt/Python/C#/Java 桌面版逐字节相同）\n"
                + "作者：徐某 · 版本 1.0";
        // 弹窗。
        new AlertDialog.Builder(this)
                .setTitle("关于")
                .setMessage(msg)
                .setPositiveButton("好", null)
                .show();
    }

    /**
     * 确保有写公共目录的权限（API 29+ 不需要，直接执行）。
     */
    private void ensureStoragePermission(Runnable action) {
        // 新系统用 MediaStore，不需要写权限。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // 直接执行。
            action.run();
            // 结束。
            return;
        }
        // 老系统检查是否已授权。
        if (checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE)
                == PackageManager.PERMISSION_GRANTED) {
            // 已授权，直接执行。
            action.run();
            // 结束。
            return;
        }
        // 记住待执行动作，权限回调里再跑。
        pendingPermissionAction = action;
        // 申请权限（系统弹窗）。
        requestPermissions(new String[]{Manifest.permission.WRITE_EXTERNAL_STORAGE}, REQ_WRITE_PERM);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        // 交给父类处理。
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        // 只关心写存储权限。
        if (requestCode != REQ_WRITE_PERM) {
            // 其它请求忽略。
            return;
        }
        // 取待执行动作。
        Runnable action = pendingPermissionAction;
        // 清空，避免重复执行。
        pendingPermissionAction = null;
        // 授权成功且有待执行动作。
        if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED
                && action != null) {
            // 执行保存动作。
            action.run();
        } else {
            // 拒绝授权：提示用户无法写入公共目录。
            toast("未授予存储权限，无法保存到公共目录");
        }
    }

    @Override
    public boolean onCreateOptionsMenu(Menu menu) {
        // 三个菜单项：打开视频、打开图片、关于。
        menu.add(0, 1, 0, "打开视频");
        // 打开图片。
        menu.add(0, 2, 1, "打开图片");
        // 自检。
        menu.add(0, 3, 2, "自检");
        // 关于。
        menu.add(0, 4, 3, "关于");
        // 退出。
        menu.add(0, 5, 4, "退出");
        // 返回 true 表示菜单已创建。
        return true;
    }

    @Override
    public boolean onOptionsItemSelected(MenuItem item) {
        // 按菜单 id 分发。
        switch (item.getItemId()) {
            case 1:
                // 选择视频。
                pickMedia(true);
                // 已处理。
                return true;
            case 2:
                // 选择图片。
                pickMedia(false);
                // 已处理。
                return true;
            case 3:
                // 自检并弹窗。
                runSelfTestInBackground(true);
                // 已处理。
                return true;
            case 4:
                // 关于。
                showAbout();
                // 已处理。
                return true;
            case 5:
                // 退出：先释放播放器再结束进程。
                finish();
                // 已处理。
                return true;
            default:
                // 其余交给父类。
                return super.onOptionsItemSelected(item);
        }
    }

    @Override
    protected void onDestroy() {
        // 释放播放器（停止线程、释放解码器/音轨/位图）。
        if (player != null) {
            // 释放全部资源。
            player.release();
            // 置空引用。
            player = null;
        }
        // 交给父类。
        super.onDestroy();
    }

    /**
     * 短提示封装。
     */
    private void toast(String msg) {
        // 用 LENGTH_SHORT 避免长时间挡住画面。
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show();
    }

    /**
     * SeekBar 监听器的简化基类：只实现 onProgressChanged，
     * 其余两个回调留空（本项目不需要）。
     */
    private abstract static class SimpleSeekListener implements SeekBar.OnSeekBarChangeListener {
        @Override
        public void onStartTrackingTouch(SeekBar seekBar) {
        }

        @Override
        public void onStopTrackingTouch(SeekBar seekBar) {
        }
    }
}
