'use strict'; // 严格模式：界面状态较多，严格模式能避免隐式全局变量把状态搞乱

/**
 * 徐某 ASCII 视频渲染器 · 渲染进程界面逻辑
 *
 * 职责：
 *   1. 接收主进程推来的“列×行”网格，用与主进程相同的渲染引擎画到 canvas；
 *   2. 管理播放/暂停/停止、列数、帧率、音量、背景填充等界面状态；
 *   3. 保存 PNG、导出 TXT、导出视频（含进度条与取消）；
 *   4. 处理菜单动作、拖放文件、快捷键。
 *
 * 为什么渲染放在渲染进程：主进程把网格（约 75KB）发过来，界面自己渲染成位图（约 2.4MB），
 * 比在主进程渲染完再传位图少 30 倍 IPC 流量，24fps 播放也不会卡。
 */

// 渲染引擎（由 ../ascii.js 以 <script> 方式挂到 window 上）
const Engine = window.XuAsciiEngine;
// 图集（版本说明等）
const Atlas = window.XuAtlas;

// ---------- DOM 引用：集中取一次，避免每次事件都查 DOM ----------
const el = {
    canvas: document.getElementById('canvas'), // 画布
    empty: document.getElementById('empty'), // 空状态提示
    panel: document.getElementById('panel'), // 右侧控制面板
    open: document.getElementById('btn-open'), // 打开按钮
    play: document.getElementById('btn-play'), // 播放/暂停
    stop: document.getElementById('btn-stop'), // 停止
    png: document.getElementById('btn-png'), // 保存 PNG
    txt: document.getElementById('btn-txt'), // 导出 TXT
    video: document.getElementById('btn-video'), // 导出视频
    vol: document.getElementById('vol'), // 音量滑块
    volVal: document.getElementById('vol-val'), // 音量数字
    cols: document.getElementById('cols'), // 列数滑块
    colsVal: document.getElementById('cols-val'), // 列数数字
    fps: document.getElementById('fps'), // 帧率滑块
    fpsVal: document.getElementById('fps-val'), // 帧率数字
    fill: document.getElementById('fill'), // 背景填充
    mediaInfo: document.getElementById('media-info'), // 媒体信息
    detail: document.getElementById('detail'), // 版本说明
    statusLeft: document.getElementById('status-left'), // 状态栏左
    statusRight: document.getElementById('status-right'), // 状态栏右
    exportMask: document.getElementById('export-mask'), // 导出遮罩
    expPath: document.getElementById('exp-path'), // 输出路径
    expCodec: document.getElementById('exp-codec'), // 编码
    expContainer: document.getElementById('exp-container'), // 封装
    expFps: document.getElementById('exp-fps'), // 帧率
    expCols: document.getElementById('exp-cols'), // 列数
    expQuality: document.getElementById('exp-quality'), // 质量
    expGpu: document.getElementById('exp-gpu'), // GPU
    expAudio: document.getElementById('exp-audio'), // 保留音频
    expFill: document.getElementById('exp-fill'), // 背景填充
    expInfo: document.getElementById('exp-info'), // 源/输出信息
    expFfmpeg: document.getElementById('exp-ffmpeg'), // ffmpeg 状态
    expBar: document.getElementById('exp-bar'), // 进度条
    expProgress: document.getElementById('exp-progress'), // 进度文字
    startExport: document.getElementById('btn-start-export'), // 开始导出
    cancelExport: document.getElementById('btn-cancel-export'), // 取消（导出中=取消任务）
    closeExport: document.getElementById('btn-close-export'), // 关闭对话框
    browse: document.getElementById('btn-browse'), // 浏览输出路径
    locate: document.getElementById('btn-locate'), // 定位 ffmpeg
};

// canvas 2D 上下文（一次取好）
const ctx = el.canvas.getContext('2d', {alpha: false}); // 关闭 alpha，绘制更快

// 界面状态
const state = {
    media: null, // 当前媒体 {kind,path,name,width,height,duration,hasAudio,columns,rows,outWidth,outHeight}
    playing: false, // 是否正在播放
    position: 0, // 暂停位置（秒）
    columns: 300, // 列数（默认 300）
    fps: 24, // 帧率（默认 24）
    volume: 50, // 音量（默认 50）
    fill: true, // 背景填充（默认开）
    fillPrev: true, // 上一次渲染用的填充状态（用于判断是否需要重画）
    lastGrid: null, // 最近一帧 {grid, columns, rows}
    imageData: null, // 复用的 ImageData（尺寸变化时重建）
    exporting: false, // 是否正在导出
    env: null, // 主进程环境信息
    colsTimer: 0, // 列数/帧率变化防抖定时器
    loop: false, // 循环播放
};

/**
 * 更新状态栏左侧提示。
 */
function setStatus(text) { // 统一出口
    // 直接写文本
    el.statusLeft.textContent = text; // 可能很长，CSS 会省略
} // 函数结束

/**
 * 更新状态栏右侧的“列×行 · 字符格 · 输出尺寸 · 徐某”。
 */
function updateStatusRight() { // 无参数
    // 没有媒体时显示占位
    if (!state.media) { // 未打开
        el.statusRight.textContent = '列×行：-　字符 4×8 px　输出 -　徐某'; // 占位文本
        return; // 结束
    } // 判断结束
    // 媒体信息
    const m = state.media; // 简写
    // 拼装文本（全角空格分隔，视觉上更整齐）
    el.statusRight.textContent = `${m.columns}×${m.rows} 字符　字符格 4×8 px　输出 ${m.outWidth}×${m.outHeight}　徐某`; // 状态栏右侧
} // 函数结束

/**
 * 更新右侧“媒体信息”块。
 */
function updateMediaInfo() { // 无参数
    // 没有媒体
    if (!state.media) { // 未打开
        el.mediaInfo.textContent = '未打开文件'; // 占位
        return; // 结束
    } // 判断结束
    // 媒体信息
    const m = state.media; // 简写
    // 时长格式化（视频才有时长）
    const dur = m.kind === 'video' && m.duration > 0 ? `${m.duration.toFixed(2)} s` : '—'; // 秒
    // 多行文本
    el.mediaInfo.textContent = [ // 数组拼行
        `文件：${m.name}`, // 文件名
        `类型：${m.kind === 'image' ? '图片' : '视频'}`, // 类型
        `源尺寸：${m.width}×${m.height}`, // 源分辨率
        `时长：${dur}　音轨：${m.hasAudio ? '有' : '无'}`, // 时长与音轨
        `字符画：${m.columns}×${m.rows}　输出：${m.outWidth}×${m.outHeight}`, // 字符画尺寸
    ].join('\n'); // 拼成多行
} // 函数结束

/**
 * 把主进程传来的网格画到 canvas 上。
 * 关键：网格 → 位图用的是与主进程完全相同的 renderGrid，保证“预览=导出”。
 */
function drawGrid(grid, columns, rows) { // 参数为网格与字符行列数
    // 保存最近一帧（背景填充开关变化时要重画）
    state.lastGrid = {grid, columns, rows}; // 引用即可
    // 渲染成 RGB 位图（每字符 4×8 像素）
    const art = Engine.renderGrid(grid, columns, rows, state.fill); // Uint8Array
    // 位图尺寸
    const w = columns * Engine.CELL_W; // 宽 = 列×4
    // 高
    const h = rows * Engine.CELL_H; // 高 = 行×8
    // canvas 尺寸变化时重建（尺寸不变则复用 ImageData，减少 GC）
    if (el.canvas.width !== w || el.canvas.height !== h) { // 尺寸变了
        el.canvas.width = w; // 设置实际像素宽（不是 CSS 宽）
        el.canvas.height = h; // 设置实际像素高
        state.imageData = ctx.createImageData(w, h); // 新建像素缓冲
    } // 判断结束
    // 第一次绘制时 ImageData 可能还没建（尺寸恰好等于初始 10×10 的极端情况）
    if (!state.imageData) state.imageData = ctx.createImageData(w, h); // 兜底
    // 取出像素数组（RGBA）
    const dst = state.imageData.data; // Uint8ClampedArray
    // RGB → RGBA：把 3 通道位图展开成 4 通道，alpha 固定 255（字符画不透明）
    for (let i = 0, j = 0; i < art.length; i += 3, j += 4) { // 逐像素
        dst[j] = art[i]; // R
        dst[j + 1] = art[i + 1]; // G
        dst[j + 2] = art[i + 2]; // B
        dst[j + 3] = 255; // A（不透明）
    } // 循环结束
    // 一次性写回画布（比逐像素 fillRect 快几十倍）
    ctx.putImageData(state.imageData, 0, 0); // 绘制
    // 显示画布、隐藏空状态
    el.canvas.classList.add('has-frame'); // CSS 里控制 display
    el.empty.style.display = 'none'; // 隐藏提示
    // 通知主进程“界面已画完一帧”（--ui-snapshot 用它判断截图时机）
    window.xu.uiReady(); // 单向消息
} // 函数结束

/**
 * 背景填充开关变化：用缓存网格立即重画（不需要重新解码视频）。
 */
function redrawWithFill() { // 无参数
    // 没有缓存网格就什么都不做
    if (!state.lastGrid) return; // 结束
    // 用新的填充状态重画
    drawGrid(state.lastGrid.grid, state.lastGrid.columns, state.lastGrid.rows); // 复用网格
} // 函数结束

/**
 * 更新播放按钮文字与可用状态。
 */
function updatePlayButton() { // 无参数
    // 没有媒体时按钮禁用
    const hasMedia = !!state.media; // 是否有媒体
    // 图片不需要播放
    const isImage = hasMedia && state.media.kind === 'image'; // 是否图片
    // 播放/暂停：有视频才能点
    el.play.disabled = !hasMedia || isImage; // 禁用判断
    // 停止：有视频才能点
    el.stop.disabled = !hasMedia || isImage; // 禁用判断
    // 三个输出按钮：有画面才能点
    el.png.disabled = !state.lastGrid; // 需要至少一帧
    // TXT 同理
    el.txt.disabled = !state.lastGrid; // 需要至少一帧
    // 导出视频：需要视频（图片也能导出“幻灯片式”视频，但原版只对视频提供，这里保持视频）
    el.video.disabled = !hasMedia || isImage; // 禁用判断
    // 按钮文字随状态切换
    el.play.textContent = state.playing ? '暂停' : '播放'; // 中文
} // 函数结束

/**
 * 把主进程返回/广播的媒体状态应用到界面（打开文件、主进程发起的打开都要走这里）。
 */
function applyMediaState(st) { // 参数是 {kind,path,name,width,...}
    // 保存状态
    state.media = st; // 主进程返回的元信息
    // 列数同步（主进程可能钳位过）
    state.columns = st.columns; // 同步
    // 帧率同步（图片没有 fps 时保留原值）
    state.fps = st.fps || state.fps; // 同步
    // 列数滑块位置同步
    el.cols.value = String(state.columns); // 滑块
    // 数字同步
    el.colsVal.textContent = String(state.columns); // 数字
    // 帧率滑块同步
    el.fps.value = String(state.fps); // 滑块
    // 数字同步
    el.fpsVal.textContent = String(state.fps); // 数字
    // 界面信息刷新
    updateMediaInfo(); // 信息块
    // 状态栏右侧刷新
    updateStatusRight(); // 状态栏
    // 按钮状态刷新
    updatePlayButton(); // 按钮
    // 窗口标题带上文件名（更好地提示当前文件）
    document.title = `${st.name} - 徐某 ASCII 视频渲染器`; // 标题
} // 函数结束

/**
 * 打开一个媒体文件（视频或图片）。
 */
async function openPath(filePath) { // 参数是绝对路径
    // 没拿到路径
    if (!filePath) return; // 结束
    // 先停止播放，避免旧视频继续解码
    await window.xu.stop(); // 主进程会杀子进程
    // 状态复位
    state.playing = false; // 不播放
    // 位置清零
    state.position = 0; // 秒
    // 提示正在打开（大文件探测需要一点时间）
    setStatus('正在打开：' + filePath); // 状态栏
    // 调主进程打开
    const res = await window.xu.openMedia({ // IPC
        path: filePath, // 路径
        columns: state.columns, // 当前列数
        fps: state.fps, // 当前帧率
        volume: state.volume, // 当前音量
    }); // 结果
    // 失败
    if (!res || !res.ok) { // 判断
        // 状态栏提示原因
        setStatus('打开失败：' + ((res && res.error) || '未知错误')); // 中文
        // 结束
        return; // 返回
    } // 判断结束
    // 应用状态（同时会被主进程的 xu:media-state 事件再同步一次，重复调用无副作用）
    applyMediaState(res.state); // 同步界面
    // 成功提示
    setStatus(res.state.kind === 'image' ? '图片已打开，可直接保存 PNG / 导出 TXT' : '视频已打开，点击“播放”开始'); // 状态栏
} // 函数结束

/**
 * 播放/暂停切换。
 */
async function togglePlay() { // 无参数
    // 没有媒体
    if (!state.media) return; // 结束
    // 图片不能播放
    if (state.media.kind === 'image') {
        setStatus('静态图片不需要播放');
        return;
    } // 提示
    // 正在播放 → 暂停
    if (state.playing) { // 判断
        // 主进程暂停并返回位置
        const r = await window.xu.pause(); // {ok, position}
        // 记录位置（下次从这里继续）
        state.position = (r && r.position) || 0; // 秒
        // 状态复位
        state.playing = false; // 不播放
        // 按钮刷新
        updatePlayButton(); // 按钮
        // 提示
        setStatus(`已暂停于 ${state.position.toFixed(2)} 秒`); // 状态栏
        // 结束
        return; // 返回
    } // 判断结束
    // 未播放 → 从记录位置开始
    const r = await window.xu.play(state.position); // 启动
    // 成功
    if (r && r.ok) { // 判断
        // 状态
        state.playing = true; // 播放中
        // 提示
        setStatus('正在播放（原声由 ffplay 输出）'); // 状态栏
    } else { // 失败
        // 提示原因
        setStatus('播放失败：' + ((r && r.error) || '未知错误')); // 中文
    } // 判断结束
    // 按钮刷新
    updatePlayButton(); // 按钮
} // 函数结束

/**
 * 停止播放（位置归零，画面保留最后一帧）。
 */
async function stopPlay() { // 无参数
    // 调主进程停止
    await window.xu.stop(); // 杀子进程
    // 状态复位
    state.playing = false; // 不播放
    // 位置归零
    state.position = 0; // 秒
    // 按钮刷新
    updatePlayButton(); // 按钮
    // 提示
    setStatus('已停止'); // 状态栏
} // 函数结束

/**
 * 列数 / 帧率变化后，按新参数重建画面（防抖，避免拖动滑块时疯狂重开进程）。
 */
function applyConfigSoon() { // 无参数
    // 清掉上一次的定时器
    clearTimeout(state.colsTimer); // 防抖
    // 250ms 后再执行
    state.colsTimer = setTimeout(async () => { // 定时器
        // 没有打开媒体就不需要重建
        if (!state.media) return; // 结束
        // 调主进程重建（视频会按新参数重启解码，图片会重新解码）
        const r = await window.xu.setConfig({columns: state.columns, fps: state.fps}); // IPC
        // 成功就同步尺寸
        if (r && r.ok) { // 判断
            // 更新媒体尺寸信息
            state.media.columns = r.columns; // 列
            // 行
            state.media.rows = r.rows; // 行
            // 输出宽
            state.media.outWidth = r.outWidth; // 宽
            // 输出高
            state.media.outHeight = r.outHeight; // 高
            // 刷新信息与状态栏
            updateMediaInfo(); // 信息
            // 状态栏
            updateStatusRight(); // 右侧
        } else if (r && r.error) { // 失败
            // 提示原因
            setStatus('调整失败：' + r.error); // 中文
        } // 判断结束
    }, 250); // 250 毫秒
} // 函数结束

/**
 * 保存当前字符画为 PNG。
 */
async function savePng() { // 无参数
    // 调主进程（弹保存对话框 + 写文件都在主进程）
    const r = await window.xu.savePng(state.fill); // 传入当前填充状态
    // 用户取消
    if (r && r.canceled) {
        setStatus('已取消保存');
        return;
    } // 结束
    // 成功
    if (r && r.saved) {
        setStatus(`已保存 PNG：${r.path}（${r.bytes} 字节）`);
        return;
    } // 提示
    // 失败
    setStatus('保存失败：' + ((r && r.error) || '未知错误')); // 提示
} // 函数结束

/**
 * 导出 TXT 字符画。
 */
async function exportTxt() { // 无参数
    // 调主进程
    const r = await window.xu.exportTxt(); // 返回结果
    // 取消
    if (r && r.canceled) {
        setStatus('已取消导出 TXT');
        return;
    } // 结束
    // 成功
    if (r && r.saved) {
        setStatus(`已导出 TXT：${r.path}（${r.bytes} 字节）`);
        return;
    } // 提示
    // 失败
    setStatus('导出 TXT 失败：' + ((r && r.error) || '未知错误')); // 提示
} // 函数结束

/**
 * 计算导出对话框里的“源/输出”说明文字。
 */
function updateExportInfo() { // 无参数
    // 没有媒体
    if (!state.media) {
        el.expInfo.textContent = '源：没有打开文件';
        return;
    } // 结束
    // 导出列数（取输入框，非法时用 300）
    const cols = Math.max(10, Math.min(800, parseInt(el.expCols.value, 10) || 300)); // 列数
    // 导出帧率
    const fps = Math.max(1, Math.min(60, parseInt(el.expFps.value, 10) || 24)); // 帧率
    // 按源比例算行数
    const rows = Engine.rowCount(state.media.width, state.media.height, cols); // 行数
    // 源信息（视频带时长，图片没有）
    const dur = state.media.kind === 'video' ? `${state.media.duration.toFixed(2)} s` : '静态图片'; // 时长
    // 拼装
    el.expInfo.textContent = [ // 两行
        `源：${state.media.width}×${state.media.height}　${dur}　音轨 ${state.media.hasAudio ? '有' : '无'}`, // 源
        `输出：${cols}×${rows} 字符 → ${cols * 4}×${rows * 8} 像素　${fps} fps　约 ${Math.round((state.media.duration || 0) * fps)} 帧`, // 输出
    ].join('\n'); // 拼行
} // 函数结束

/**
 * 打开导出对话框。
 */
function openExportDialog() { // 无参数
    // 没有媒体就不能导出
    if (!state.media || state.media.kind === 'image') {
        setStatus('请先打开视频再导出字符视频');
        return;
    } // 提示
    // 默认输出路径：与源同目录、同主名 + _ascii.mp4
    const p = state.media.path; // 源路径
    // 找到最后一个路径分隔符（兼容 \ 与 /）
    const cut = Math.max(p.lastIndexOf('\\'), p.lastIndexOf('/')); // 下标
    // 目录部分（含分隔符）
    const dir = cut >= 0 ? p.slice(0, cut + 1) : ''; // 目录
    // 主名（去掉扩展名）
    const base = (cut >= 0 ? p.slice(cut + 1) : p).replace(/\.[^.]+$/, ''); // 主名
    // 填默认路径（只有为空时才填，避免覆盖用户上次填写）
    if (!el.expPath.value) el.expPath.value = `${dir}${base}_ascii.mp4`; // 默认
    // 帧率、列数沿用界面当前值
    el.expFps.value = String(state.fps); // 帧率
    // 列数
    el.expCols.value = String(state.columns); // 列数
    // 背景填充沿用界面
    el.expFill.checked = state.fill; // 勾选状态
    // 更新源/输出信息
    updateExportInfo(); // 信息
    // 刷新 ffmpeg 状态
    window.xu.env().then((env) => { // 异步
        // 保存环境
        state.env = env; // 缓存
        // 显示路径或提示
        el.expFfmpeg.textContent = env.ffmpeg ? `ffmpeg：${env.ffmpeg}` : 'ffmpeg：未找到，请点击右侧按钮定位'; // 文本
    }); // 结束
    // 进度条复位
    el.expBar.style.width = '0%'; // 0%
    // 进度文字复位
    el.expProgress.textContent = '就绪'; // 提示
    // 按钮复位（防止上一次的“取消任务”状态残留）
    el.startExport.disabled = false; // 可点
    // 取消按钮文字
    el.cancelExport.textContent = '取消'; // 关闭对话框
    // 显示遮罩
    el.exportMask.hidden = false; // 显示
    // 焦点给开始按钮（回车可直接开始）
    el.startExport.focus(); // 聚焦
} // 函数结束

/**
 * 关闭导出对话框。
 */
function closeExportDialog() { // 无参数
    // 正在导出时不允许直接关闭（必须先取消）
    if (state.exporting) {
        setStatus('导出进行中，请先取消导出');
        return;
    } // 提示
    // 隐藏遮罩
    el.exportMask.hidden = true; // 隐藏
} // 函数结束

/**
 * 开始导出视频。
 */
async function startExport() { // 无参数
    // 没有媒体
    if (!state.media) return; // 结束
    // 输出路径
    const out = (el.expPath.value || '').trim(); // 去空格
    // 必须有路径
    if (!out) {
        setStatus('请先选择输出文件路径');
        el.expPath.focus();
        return;
    } // 提示
    // 组装配置
    const cfg = { // 与主进程 ffmpeg.exportVideo 的字段一一对应
        inputPath: state.media.path, // 输入
        outputPath: out, // 输出
        columns: Math.max(10, Math.min(800, parseInt(el.expCols.value, 10) || 300)), // 列数
        fps: Math.max(1, Math.min(60, parseInt(el.expFps.value, 10) || 24)), // 帧率
        encoderPreference: el.expGpu.value, // auto/cpu/nvenc/qsv/amf
        hevc: el.expCodec.value === 'hevc', // 是否 HEVC
        quality: parseInt(el.expQuality.value, 10) || 0, // 0/1/2
        fillBackground: el.expFill.checked, // 背景填充
        matroska: el.expContainer.value === 'mkv', // 封装
        includeAudio: el.expAudio.checked, // 保留音频
    }; // 配置结束
    // 标记导出中
    state.exporting = true; // 状态
    // 开始按钮禁用（防重复点击）
    el.startExport.disabled = true; // 禁用
    // 取消按钮改为“取消导出”
    el.cancelExport.textContent = '取消导出'; // 文案
    // 进度条归零
    el.expBar.style.width = '0%'; // 0%
    // 进度文字
    el.expProgress.textContent = '正在准备导出…'; // 提示
    // 状态栏
    setStatus('正在导出字符视频…'); // 提示
    // 调主进程（会一直阻塞到完成/失败/取消，进度通过事件推送）
    const r = await window.xu.exportVideo(cfg); // 结果
    // 导出结束（无论成败都复位界面）
    state.exporting = false; // 复位
    // 开始按钮恢复
    el.startExport.disabled = false; // 可点
    // 取消按钮恢复为“取消”
    el.cancelExport.textContent = '取消'; // 文案
    // 用户取消
    if (r && r.cancelled) { // 判断
        // 进度文字
        el.expProgress.textContent = '已取消导出（临时文件已删除）'; // 提示
        // 状态栏
        setStatus('已取消导出'); // 提示
        // 结束
        return; // 返回
    } // 判断结束
    // 失败
    if (!r || !r.ok) { // 判断
        // 进度文字显示原因（可能是“导出中断：只得到 X 帧”）
        el.expProgress.textContent = '导出失败：' + ((r && r.error) || '未知错误'); // 提示
        // 状态栏
        setStatus('导出失败：' + ((r && r.error) || '未知错误')); // 提示
        // 结束
        return; // 返回
    } // 判断结束
    // 成功：显示编码器、帧数、实际路径（同名时可能带 _1）
    const res = r.result; // 结果
    // 进度条 100%
    el.expBar.style.width = '100%'; // 满
    // 文字提示
    el.expProgress.textContent = `导出完成：编码器 ${res.encoder}，${res.frames} 帧\n文件：${res.path}`; // 多行
    // 状态栏
    setStatus(`导出完成：${res.path}`); // 提示
    // 自动在资源管理器中选中产物，便于用户查看
    window.xu.reveal(res.path); // 打开所在文件夹
} // 函数结束

/**
 * 取消导出：导出中=取消任务；否则=关闭对话框。
 */
async function onCancelClick() { // 无参数
    // 导出中
    if (state.exporting) { // 判断
        // 置取消标志（主进程每帧检查）
        await window.xu.cancelExport(); // IPC
        // 提示
        el.expProgress.textContent = '正在取消…'; // 提示
        // 结束
        return; // 返回
    } // 判断结束
    // 非导出中：直接关闭
    closeExportDialog(); // 关闭
} // 函数结束

/**
 * 选择输出路径（原生保存对话框）。
 */
async function browseOutput() { // 无参数
    // 默认文件名
    const def = (el.expPath.value || '').trim(); // 当前输入
    // 调主进程
    const p = await window.xu.choosePath({ // IPC
        defaultPath: def, // 默认路径
        ext: el.expContainer.value === 'mkv' ? 'mkv' : 'mp4', // 扩展名
    }); // 结果
    // 用户取消
    if (!p) return; // 结束
    // 写回输入框
    el.expPath.value = p; // 路径
} // 函数结束

/**
 * 菜单动作处理（主进程通过 'xu:menu' 事件转发）。
 */
async function handleMenu(payload) { // {action, payload}
    // 取动作名
    const action = payload && payload.action; // 字符串
    // 分派
    switch (action) { // 分支
        case 'open': { // 打开文件
            // 弹原生打开对话框
            const p = await window.xu.openDialog('media'); // 返回路径或 null
            // 有路径就打开
            if (p) await openPath(p); // 打开
            // 结束
            break; // 跳出
        } // 分支结束
        case 'save-png': // 保存 PNG
            // 调用
            await savePng(); // 保存
            // 结束
            break; // 跳出
        case 'export-txt': // 导出 TXT
            // 调用
            await exportTxt(); // 导出
            // 结束
            break; // 跳出
        case 'export-video': // 打开导出对话框
            // 调用
            openExportDialog(); // 打开
            // 结束
            break; // 跳出
        case 'play-pause': // 播放/暂停
            // 调用
            await togglePlay(); // 切换
            // 结束
            break; // 跳出
        case 'stop': // 停止
            // 调用
            await stopPlay(); // 停止
            // 结束
            break; // 跳出
        case 'toggle-panel': // 显示/隐藏控制面板
            // 简单切换 display（画布会自动变大）
            el.panel.style.display = el.panel.style.display === 'none' ? '' : 'none'; // 切换
            // 结束
            break; // 跳出
        case 'locate-ffmpeg': { // 定位 ffmpeg
            // 调主进程
            const r = await window.xu.locateFfmpeg(); // 结果
            // 成功提示
            if (r && r.ok) setStatus('已保存 ffmpeg 路径：' + r.path); // 提示
            // 失败提示
            else if (r && r.error) setStatus(r.error); // 提示
            // 结束
            break; // 跳出
        } // 分支结束
        case 'loop': // 循环播放（复选框状态由菜单维护）
            // 通知主进程播放引擎（播完自动从头再播）
            await window.xu.setLoop(!!(payload && payload.payload)); // 置位
            // 记录到界面状态
            state.loop = !!(payload && payload.payload); // 布尔
            // 提示
            setStatus(state.loop ? '循环播放已开启' : '循环播放已关闭'); // 提示
            // 结束
            break; // 跳出
        case 'reveal-output': { // 打开输出目录
            // 有媒体就用媒体所在目录，否则用用户主目录
            const p = state.media ? state.media.path : ''; // 路径
            // 调主进程
            if (p) window.xu.reveal(p); // 在资源管理器中显示
            // 结束
            break; // 跳出
        } // 分支结束
        default: // 未知动作
            // 忽略
            break; // 跳出
    } // switch 结束
} // 函数结束

/**
 * 绑定所有界面事件。
 */
function bindEvents() { // 无参数
    // 打开按钮
    el.open.addEventListener('click', async () => { // 点击
        // 原生对话框
        const p = await window.xu.openDialog('media'); // 路径
        // 有就打开
        if (p) await openPath(p); // 打开
    }); // 结束
    // 播放/暂停
    el.play.addEventListener('click', togglePlay); // 直接绑定
    // 停止
    el.stop.addEventListener('click', stopPlay); // 直接绑定
    // 保存 PNG
    el.png.addEventListener('click', savePng); // 直接绑定
    // 导出 TXT
    el.txt.addEventListener('click', exportTxt); // 直接绑定
    // 打开导出对话框
    el.video.addEventListener('click', openExportDialog); // 直接绑定
    // 音量滑块
    el.vol.addEventListener('input', () => { // 拖动中实时生效
        // 读取数值
        state.volume = parseInt(el.vol.value, 10); // 0~100
        // 显示数字
        el.volVal.textContent = String(state.volume); // 更新
        // 通知主进程（ffplay 音量）
        window.xu.setVolume(state.volume); // IPC
    }); // 结束
    // 列数滑块
    el.cols.addEventListener('input', () => { // 拖动中只更新数字，松手才重建
        // 读取
        state.columns = parseInt(el.cols.value, 10); // 10~800
        // 显示
        el.colsVal.textContent = String(state.columns); // 更新
        // 防抖重建
        applyConfigSoon(); // 250ms 后执行
    }); // 结束
    // 帧率滑块
    el.fps.addEventListener('input', () => { // 同上
        // 读取
        state.fps = parseInt(el.fps.value, 10); // 1~60
        // 显示
        el.fpsVal.textContent = String(state.fps); // 更新
        // 防抖重建
        applyConfigSoon(); // 250ms 后执行
    }); // 结束
    // 背景填充
    el.fill.addEventListener('change', () => { // 勾选变化
        // 记录新状态
        state.fill = el.fill.checked; // 布尔
        // 立即重画（不需要重新解码）
        redrawWithFill(); // 重画
        // 提示
        setStatus(state.fill ? '背景填充：开（字符格用同色暗光补齐底色）' : '背景填充：关（纯黑底只显示彩色笔画）'); // 提示
    }); // 结束
    // 导出对话框：输出路径变化时刷新输出信息
    el.expPath.addEventListener('input', updateExportInfo); // 输入即刷新
    // 列数变化
    el.expCols.addEventListener('input', updateExportInfo); // 刷新
    // 帧率变化
    el.expFps.addEventListener('input', updateExportInfo); // 刷新
    // 封装变化时同步扩展名（mp4/mkv），避免文件后缀与实际格式不一致
    el.expContainer.addEventListener('change', () => { // 变化
        // 当前路径
        const p = (el.expPath.value || '').trim(); // 去空格
        // 有路径且带扩展名就替换
        if (p) el.expPath.value = p.replace(/\.(mp4|mkv)$/i, '.' + (el.expContainer.value === 'mkv' ? 'mkv' : 'mp4')); // 替换
        // 刷新信息
        updateExportInfo(); // 刷新
    }); // 结束
    // 浏览按钮
    el.browse.addEventListener('click', browseOutput); // 绑定
    // 开始导出
    el.startExport.addEventListener('click', startExport); // 绑定
    // 取消/关闭
    el.cancelExport.addEventListener('click', onCancelClick); // 绑定
    // 右上角关闭
    el.closeExport.addEventListener('click', closeExportDialog); // 绑定
    // 定位 ffmpeg
    el.locate.addEventListener('click', async () => { // 点击
        // 调主进程
        const r = await window.xu.locateFfmpeg(); // 结果
        // 成功就更新状态文字
        if (r && r.ok) {
            el.expFfmpeg.textContent = 'ffmpeg：' + r.path;
            setStatus('已保存 ffmpeg 路径');
        } // 成功
        // 失败提示
        else if (r && r.error) setStatus(r.error); // 失败
    }); // 结束
    // 遮罩点击空白处关闭（点面板内部不关闭）
    el.exportMask.addEventListener('click', (e) => {
        if (e.target === el.exportMask) closeExportDialog();
    }); // 关闭
    // 快捷键：空格播放/暂停，Esc 关闭对话框
    document.addEventListener('keydown', (e) => { // 全局按键
        // 输入框里打字不触发快捷键（否则空格打不出来）
        const tag = (e.target && e.target.tagName) || ''; // 标签名
        // 是否在输入控件内
        const typing = tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA'; // 布尔
        // 空格
        if (e.code === 'Space' && !typing) { // 播放/暂停
            // 阻止页面滚动
            e.preventDefault(); // 阻止默认
            // 切换
            togglePlay(); // 切换
            // 结束
            return; // 返回
        } // 判断结束
        // Esc 关闭导出对话框
        if (e.key === 'Escape' && !el.exportMask.hidden) { // 关闭
            // 关闭
            closeExportDialog(); // 关闭
        } // 判断结束
    }); // 结束
    // 拖放：阻止默认（否则浏览器会直接打开文件）
    document.addEventListener('dragover', (e) => {
        e.preventDefault();
    }); // 必须阻止
    // 放下
    document.addEventListener('drop', async (e) => { // 拖入
        // 阻止默认
        e.preventDefault(); // 必须
        // 取第一个文件
        const file = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0]; // File 对象
        // 没有文件
        if (!file) return; // 结束
        // 用 webUtils 换绝对路径（Electron 32+ 已移除 File.path）
        const p = window.xu.pathForFile(file); // 路径
        // 打开
        if (p) await openPath(p); // 打开
        // 结束
    }); // 结束
    // 导出进度事件
    window.xu.onExportProgress((p) => { // 主进程推送
        // 期望帧数未知时只显示文字
        const pct = p.expected > 0 ? Math.min(100, Math.floor(p.frames / p.expected * 100)) : 0; // 百分比
        // 更新进度条
        el.expBar.style.width = pct + '%'; // 宽度
        // 更新文字
        el.expProgress.textContent = `${p.message}（${pct}%）`; // 提示
    }); // 结束
    // 播放结束事件
    window.xu.onPlayEnd(() => { // 自然播完
        // 状态复位
        state.playing = false; // 不播放
        // 位置归零
        state.position = 0; // 秒
        // 按钮刷新
        updatePlayButton(); // 按钮
        // 提示
        setStatus('播放结束'); // 状态栏
    }); // 结束
    // 每帧网格事件
    window.xu.onFrame((payload) => { // 主进程推送
        // 顺序校验：只画最新帧（渲染慢时自动丢帧，不会越积越多）
        if (!payload || !payload.data) return; // 防御
        // 画到画布
        drawGrid(payload.data, payload.columns, payload.rows); // 渲染
        // 视频播放中，状态栏持续显示播放提示（避免被别的提示覆盖后不再更新）
        if (state.playing) setStatus(`正在播放　第 ${payload.seq} 帧`); // 帧序号
    }); // 结束
    // 菜单事件
    window.xu.onMenu(handleMenu); // 转发
    // 主进程发起的打开（例如 --ui-snapshot）也要把界面状态同步过来
    window.xu.onMediaState((st) => {
        applyMediaState(st);
    }); // 同步状态
} // 函数结束

/**
 * 页面初始化：读取环境信息、填版本说明、绑定事件。
 */
async function init() { // 无参数
    // 读环境信息
    const env = await window.xu.init(); // 主进程返回
    // 缓存
    state.env = env; // 保存
    // 填版本说明
    el.detail.textContent = env.styleName + '\n' + env.styleDetail; // 版本名 + 说明
    // 默认列数（10~800 滑块已经写在 HTML，这里按主进程值同步）
    state.columns = env.columns || 300; // 列数
    // 同步滑块
    el.cols.value = String(state.columns); // 滑块
    // 同步数字
    el.colsVal.textContent = String(state.columns); // 数字
    // 绑定事件
    bindEvents(); // 绑定
    // 初始按钮状态
    updatePlayButton(); // 全部禁用（除打开）
    // 初始状态栏
    updateStatusRight(); // 右侧
    // 左侧提示 ffmpeg 状态
    setStatus(env.ffmpeg ? '就绪（已找到 ffmpeg）' : '未找到 ffmpeg，请在导出对话框里定位'); // 提示
} // 函数结束

// 启动
init(); // 立即执行（DOM 已在脚本之前解析完，因为 script 放在 body 末尾）
