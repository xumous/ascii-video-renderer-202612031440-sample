'use strict'; // 严格模式：主进程掌管窗口、菜单、子进程，严格模式能尽早发现拼写错误

/**
 * 徐某 ASCII 视频渲染器 · Electron 主进程入口
 *
 * 职责：
 *   1. 创建窗口、菜单、加载渲染进程页面（原生 HTML/CSS/JS，无框架）；
 *   2. 通过 IPC 提供全部能力：打开文件、播放控制、保存 PNG、导出 TXT、导出视频（带进度/取消）；
 *   3. 管理 ffmpeg 定位与“记忆路径”（设置文件存在 userData 目录）；
 *   4. 支持命令行模式（--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot）。
 *
 * 模块关系：
 *   main.js ── require ─→ ascii.js（渲染算法，与渲染进程共用同一份）
 *           ── require ─→ atlas.js（图集，与渲染进程共用同一份）
 *           ── require ─→ ffmpeg.js（探测/导出，子进程全部在这里）
 *           ── require ─→ playback.js（实时播放：ffmpeg 解码 + ffplay 放声）
 *           ── require ─→ png.js（零依赖 PNG 编码）
 *           ── require ─→ cli.js（命令行自检/批量导出）
 */

// Electron 主进程 API：app 生命周期、窗口、菜单、对话框、IPC、shell
const {app, BrowserWindow, Menu, dialog, ipcMain, shell} = require('electron');
// 文件系统模块：设置文件读写、判断文件是否存在
const fs = require('fs');
// 路径模块
const path = require('path');
// 渲染引擎（导出 PNG/TXT、算行数都要用）
const ascii = require('./ascii');
// 图集信息（版本名/说明）
const atlas = require('./atlas');
// PNG 编码
const png = require('./png');
// ffmpeg 工具层
const xu = require('./ffmpeg');
// 播放引擎
const {XuPlayback} = require('./playback');
// 命令行实现
const cli = require('./cli');

// 当前主窗口（单窗口应用；关闭窗口即退出）
let mainWin = null;
// 播放引擎实例（整个应用共用一个）
let player = null;
// 最近一帧的“网格”（列×行 RGB），保存 PNG / 导出 TXT 都基于它
let lastGrid = null; // {grid:Buffer, columns, rows}
// 当前打开文件的元信息（图片/视频共用）
let currentMedia = null; // {path, isImage, info, columns, rows}
// 导出取消令牌（同一时刻只允许一个导出任务）
let exportToken = null;
// 设置对象（ffmpeg 记忆路径等）
let settings = {ffmpegPath: ''}; // 默认空

// 支持的图片扩展名（其余按视频处理）
const IMAGE_EXTS = ['.bmp', '.png', '.jpg', '.jpeg', '.gif', '.webp'];
// 支持的视频扩展名（用于文件对话框过滤；实际能力由 ffmpeg 决定）
const VIDEO_EXTS = ['mp4', 'avi', 'mkv', 'mov', 'wmv', 'flv', 'webm', 'm4v', 'mpg', 'mpeg', 'ts'];

/**
 * 设置文件路径：放在 Electron 的 userData 目录（Windows 是 %APPDATA%\<appId>）。
 * 为什么不用程序目录：portable 单文件每次运行都解压到新的临时目录，写在那里会丢。
 */
function settingsPath() { // 返回绝对路径
    // userData 在 app ready 之后才可用
    return path.join(app.getPath('userData'), 'xu-settings.json'); // 例如 ...\xu-ascii-video-desktop\xu-settings.json
} // 函数结束

/**
 * 读取设置（不存在或损坏时保持默认值）。
 */
function loadSettings() { // 无返回值
    // try 包裹：文件可能不存在、可能被手工改坏
    try { // try
        // 读文件
        const txt = fs.readFileSync(settingsPath(), 'utf8'); // 内容
        // 解析 JSON
        const obj = JSON.parse(txt); // 对象
        // 只接受字符串字段，避免脏数据
        if (obj && typeof obj.ffmpegPath === 'string') settings.ffmpegPath = obj.ffmpegPath; // 记忆路径
    } catch (e) { // 忽略
        // 首次运行或文件损坏，用默认设置
    } // try 结束
    // 把记忆路径注入 ffmpeg 工具层（它的候选目录会优先用它）
    xu.setPreferredFfmpeg(settings.ffmpegPath); // 注入
} // 函数结束

/**
 * 保存设置（写文件失败不影响主流程）。
 */
function saveSettings() { // 无返回值
    // try 包裹
    try { // try
        // 确保目录存在
        fs.mkdirSync(path.dirname(settingsPath()), {recursive: true}); // 幂等
        // 写 JSON（缩进 2 便于用户手工查看）
        fs.writeFileSync(settingsPath(), JSON.stringify(settings, null, 2), 'utf8'); // UTF-8
    } catch (e) { // 忽略
        // 设置写不进去也不该让程序崩
    } // try 结束
} // 函数结束

/**
 * 判断路径是否是图片（按扩展名，ffmpeg 能解码的图片格式都在 IMAGE_EXTS 里）。
 */
function isImagePath(p) { // 返回布尔
    // 取小写扩展名
    const ext = path.extname(p || '').toLowerCase(); // 例如 '.png'
    // 是否在列表里
    return IMAGE_EXTS.includes(ext); // 布尔
} // 函数结束

/**
 * 把一帧网格转发给渲染进程画到 canvas 上。
 * 注意：这里发送的是“网格”（列×行，很小，约 75KB），不是最终位图（约 2.4MB），
 * 让渲染进程自己用 renderGrid 渲染，IPC 数据量小 30 倍，24fps 也不会卡。
 */
function sendFrame(grid, seq, columns, rows) { // 被 playback 回调
    // 保存最新网格，供“保存 PNG / 导出 TXT”使用
    lastGrid = {grid, columns, rows}; // 引用即可，grid 已经是一份独立拷贝
    // 窗口可能已销毁
    if (!mainWin || mainWin.isDestroyed()) return; // 防御
    // 发送给渲染进程（Buffer 会被结构化克隆成 Uint8Array）
    mainWin.webContents.send('xu:frame', {seq, columns, rows, data: grid}); // 载荷
} // 函数结束

/**
 * 组装给渲染进程的“环境信息”（版本、ffmpeg 状态、版本说明）。
 */
function envInfo() { // 返回对象
    // 找工具
    const ffmpeg = xu.findFfmpeg(); // ffmpeg
    // 返回结构
    return { // 对象
        appVersion: app.getVersion(), // 应用版本（package.json 的 version）
        styleName: atlas.STYLE_NAME, // 版本名（含“徐某”署名）
        styleDetail: atlas.STYLE_DETAIL, // 版本说明
        ffmpeg, // ffmpeg 绝对路径（空串表示没找到）
        ffprobe: xu.findFfprobe(ffmpeg), // ffprobe
        ffplay: xu.findFfplay(ffmpeg), // ffplay
        platform: process.platform, // 平台标识
        columns: 300, // 默认列数（SPEC 要求默认 300）
        minColumns: ascii.MIN_COLUMNS, // 10
        maxColumns: ascii.MAX_COLUMNS, // 800
        cellW: ascii.CELL_W, // 4
        cellH: ascii.CELL_H, // 8
    }; // 结束
} // 函数结束

/**
 * 打开媒体（视频或图片），返回给渲染进程的初始状态。
 * 图片走“一次性解码”；视频走播放引擎（不自动播放，等用户点播放）。
 */
function openMedia(filePath, columns, fps, volume) { // 返回 Promise<状态对象>
    // 文件必须存在
    if (!filePath || !fs.existsSync(filePath)) throw new Error('文件不存在：' + filePath); // 中文提示
    // 先停掉正在播放的内容
    if (player) player.stop(); // 停止
    // 清空上一次的网格（避免保存 PNG 时保存到上一个文件）
    lastGrid = null; // 清空
    // 图片分支
    if (isImagePath(filePath)) { // 图片
        // 用 ffmpeg 解码成网格
        const g = xu.imageToGrid(filePath, columns); // {grid, columns, rows, width, height, srcW, srcH}
        // 记录当前媒体
        currentMedia = {
            path: filePath,
            isImage: true,
            info: {width: g.srcW, height: g.srcH, duration: 0, hasAudio: false},
            columns: g.columns,
            rows: g.rows
        }; // 元信息
        // 保存网格（保存 PNG / TXT 用）
        lastGrid = {grid: g.grid, columns: g.columns, rows: g.rows}; // 引用
        // 组装状态对象（正常流程由渲染进程自己发起打开，这里返回给调用方；
        // --ui-snapshot 场景下渲染进程没有发起打开，因此还要通过事件广播一次）
        const imageState = { // 对象
            kind: 'image', // 类型
            path: filePath, // 路径
            name: path.basename(filePath), // 文件名
            width: g.srcW, // 源宽
            height: g.srcH, // 源高
            duration: 0, // 图片没有时长
            hasAudio: false, // 图片没有音轨
            columns: g.columns, // 列数
            rows: g.rows, // 行数
            outWidth: g.width, // 输出宽
            outHeight: g.height, // 输出高
            fps, // 帧率（回填界面）
            volume, // 音量
        }; // 结束
        // 先广播状态再发帧：渲染进程画完第一帧就会通知“界面就绪”，
        // 若顺序反过来，截图那一刻面板还显示“未打开文件”。
        if (mainWin && !mainWin.isDestroyed()) mainWin.webContents.send('xu:media-state', imageState); // 事件
        // 把网格画到界面（seq=1）
        sendFrame(g.grid, 1, g.columns, g.rows); // 渲染进程负责绘制
        // 返回状态
        return imageState; // 结束
    } // 图片分支结束
    // 视频分支：交给播放引擎打开（只探测信息，不播放）
    const info = player.open(filePath, {columns, fps, volume}); // 返回含 rows/outWidth/outHeight
    // 探测失败就报错（例如文件不是视频）
    if (info.error) throw new Error(info.error); // 中文原因
    // 记录当前媒体
    currentMedia = {path: filePath, isImage: false, info, columns: info.columns, rows: info.rows}; // 元信息
    // 组装状态对象
    const videoState = { // 对象
        kind: 'video', // 类型
        path: filePath, // 路径
        name: path.basename(filePath), // 文件名
        width: info.width, // 源宽
        height: info.height, // 源高
        duration: info.duration, // 时长
        hasAudio: info.hasAudio, // 音轨
        columns: info.columns, // 列数
        rows: info.rows, // 行数
        outWidth: info.outWidth, // 输出宽
        outHeight: info.outHeight, // 输出高
        fps: info.fps, // 帧率
        volume: info.volume, // 音量
    }; // 结束
    // 广播给渲染进程（--ui-snapshot 等由主进程发起的打开场景需要它）
    if (mainWin && !mainWin.isDestroyed()) mainWin.webContents.send('xu:media-state', videoState); // 事件
    // 返回状态
    return videoState; // 结束
} // 函数结束

/**
 * 当前可用网格：视频播放中每帧都会刷新 lastGrid；图片是打开时的那一帧。
 * 返回 null 表示还没有任何画面。
 */
function currentGrid() { // 返回 {grid, columns, rows} 或 null
    // 直接返回缓存
    return lastGrid; // 由 sendFrame / openMedia 维护
} // 函数结束

/**
 * 保存当前字符画为 PNG（对话框由主进程弹，避免渲染进程拿不到路径）。
 * @returns {Promise<{saved:boolean, path?:string, error?:string}>}
 */
async function saveCurrentPng(fillBackground) { // 返回结果
    // 没有画面直接返回
    const snap = currentGrid(); // 快照
    // 判断
    if (!snap) return {saved: false, error: '还没有可以保存的画面'}; // 提示
    // 默认文件名（带列数，方便区分）
    const base = currentMedia ? path.basename(currentMedia.path, path.extname(currentMedia.path)) : 'ascii'; // 主名
    // 弹保存对话框
    const r = await dialog.showSaveDialog(mainWin, { // 原生对话框
        title: '保存当前字符画', // 标题
        defaultPath: path.join(app.getPath('pictures'), `${base}_ascii.png`), // 默认放“图片”目录
        filters: [{name: 'PNG 图片', extensions: ['png']}], // 只允许 PNG（JPEG 需要额外编码器，本版统一 PNG）
    }); // 对话框结果
    // 用户取消
    if (r.canceled || !r.filePath) return {saved: false, canceled: true}; // 返回
    // try 包裹写文件
    try { // try
        // 用当前网格按勾选状态渲染
        const art = ascii.renderGrid(snap.grid, snap.columns, snap.rows, !!fillBackground); // 位图
        // 写 PNG
        const bytes = png.writePng(art, snap.columns * ascii.CELL_W, snap.rows * ascii.CELL_H, r.filePath); // 字节数
        // 返回成功
        return {saved: true, path: r.filePath, bytes}; // 结果
    } catch (e) { // 失败
        // 返回原因
        return {saved: false, error: e.message}; // 中文
    } // try 结束
} // 函数结束

/**
 * 导出当前画面为 TXT 字符画。
 */
async function exportCurrentTxt() { // 返回结果
    // 没有画面
    const snap = currentGrid(); // 快照
    // 判断
    if (!snap) return {saved: false, error: '还没有可以导出的画面'}; // 提示
    // 默认文件名
    const base = currentMedia ? path.basename(currentMedia.path, path.extname(currentMedia.path)) : 'ascii'; // 主名
    // 弹保存对话框
    const r = await dialog.showSaveDialog(mainWin, { // 原生对话框
        title: '导出 TXT 字符画', // 标题
        defaultPath: path.join(app.getPath('documents'), `${base}_ascii.txt`), // 默认放“文档”目录
        filters: [{name: '文本文件', extensions: ['txt']}], // txt
    }); // 结果
    // 取消
    if (r.canceled || !r.filePath) return {saved: false, canceled: true}; // 返回
    // try 包裹
    try { // try
        // 转文本
        const text = ascii.textGrid(snap.grid, snap.columns, snap.rows); // 每格一个字符
        // 写文件（UTF-8，Windows 记事本可正常显示 ASCII）
        fs.writeFileSync(r.filePath, text, 'utf8'); // 同步写
        // 返回成功
        return {saved: true, path: r.filePath, bytes: Buffer.byteLength(text, 'utf8')}; // 结果
    } catch (e) { // 失败
        // 返回原因
        return {saved: false, error: e.message}; // 中文
    } // try 结束
} // 函数结束

/**
 * 弹“关于”对话框（菜单 帮助→关于 与 控制面板按钮共用）。
 */
function showAbout() { // 无返回值
    // 组装内容
    const detail = [ // 行数组
        atlas.STYLE_NAME, // 版本名
        '', // 空行
        atlas.STYLE_DETAIL, // 详细说明
        '', // 空行
        `ffmpeg：${xu.findFfmpeg() || '未找到（请在导出对话框里定位）'}`, // ffmpeg 状态
        `Electron：${process.versions.electron}　Node：${process.versions.node}`, // 运行时版本
        '作者：徐某', // 署名
    ].join('\n'); // 拼成多行
    // 弹消息框
    dialog.showMessageBox(mainWin, { // 模态
        type: 'info', // 信息图标
        title: '关于 徐某 ASCII 视频渲染器', // 标题
        message: '徐某 ASCII 视频渲染器', // 主标题
        detail, // 详细内容
        buttons: ['确定'], // 单按钮
        noLink: true, // Windows 下用普通按钮
    }); // 结束
} // 函数结束

/**
 * 让用户手动定位 ffmpeg：选文件 → 校验 -version → 记住路径。
 * 对应原版“没有 ffmpeg 时弹窗引导用户手动定位”。
 */
async function locateFfmpeg() { // 返回 {ok, path?, error?}
    // 打开文件选择框
    const r = await dialog.showOpenDialog(mainWin, { // 原生
        title: '定位 ffmpeg.exe', // 标题
        properties: ['openFile'], // 只选文件
        filters: [{name: 'ffmpeg', extensions: ['exe']}, {name: '所有文件', extensions: ['*']}], // 过滤
    }); // 结果
    // 取消
    if (r.canceled || !r.filePaths.length) return {ok: false, canceled: true}; // 返回
    // 校验
    const valid = xu.validateFfmpeg(r.filePaths[0]); // 执行 ffmpeg -version
    // 不通过
    if (!valid) return {ok: false, error: '该文件不是有效的 ffmpeg（ffmpeg -version 执行失败）'}; // 提示
    // 记住路径
    settings.ffmpegPath = valid; // 保存
    // 写设置文件
    saveSettings(); // 落盘
    // 注入工具层
    xu.setPreferredFfmpeg(valid); // 立即生效
    // 返回成功
    return {ok: true, path: valid}; // 结果
} // 函数结束

/**
 * 注册所有 IPC 处理器（渲染进程通过 preload 暴露的 window.xu.* 调用）。
 */
function registerIpc() { // 无返回值
    // 环境信息
    ipcMain.handle('xu:init', () => envInfo()); // 页面加载后立即调用
    // 打开文件对话框（kind: media/image）
    ipcMain.handle('xu:open-dialog', async (e, kind) => { // 异步
        // 过滤器：图片与视频
        const filters = []; // 数组
        // 视频优先（默认场景是打开视频）
        filters.push({name: '视频文件', extensions: VIDEO_EXTS}); // 视频
        // 图片
        filters.push({name: '图片文件', extensions: IMAGE_EXTS.map((x) => x.slice(1))}); // 图片
        // 全部
        filters.push({name: '所有文件', extensions: ['*']}); // 兜底
        // 弹框
        const r = await dialog.showOpenDialog(mainWin, { // 原生
            title: kind === 'image' ? '打开图片' : '打开视频', // 标题随类型变化
            properties: ['openFile'], // 单文件
            filters, // 过滤
        }); // 结果
        // 取消返回空
        if (r.canceled || !r.filePaths.length) return null; // 调用方判断
        // 返回第一个路径
        return r.filePaths[0]; // 绝对路径
    }); // 处理器结束
    // 选择导出输出路径（导出对话框里的“浏览…”）
    ipcMain.handle('xu:choose-path', async (e, opts) => { // {defaultPath, ext}
        // 扩展名（默认 mp4）
        const ext = (opts && opts.ext) || 'mp4'; // 例如 mkv
        // 弹原生保存对话框
        const r = await dialog.showSaveDialog(mainWin, { // 原生
            title: '选择导出文件', // 标题
            defaultPath: (opts && opts.defaultPath) || `ascii.${ext}`, // 默认路径
            filters: [{name: ext.toUpperCase() + ' 视频', extensions: [ext]}], // 过滤
        }); // 结果
        // 取消返回空
        if (r.canceled || !r.filePath) return null; // 调用方判断
        // 返回路径
        return r.filePath; // 绝对路径
    }); // 处理器结束
    // 打开媒体文件
    ipcMain.handle('xu:open-media', async (e, opts) => { // {path, columns, fps, volume}
        // try 包裹，把异常转成 {error} 返回给界面（不让渲染进程收到未处理的拒绝）
        try { // try
            // 打开
            const state = await openMedia(opts.path, opts.columns, opts.fps, opts.volume); // 状态
            // 返回状态 + 路径
            return {ok: true, state}; // 成功
        } catch (err) { // 失败
            // 返回中文原因
            return {ok: false, error: err.message || String(err)}; // 失败
        } // try 结束
    }); // 处理器结束
    // 播放（offset 可选，暂停续播用）
    ipcMain.handle('xu:play', (e, offset) => { // 同步
        // 播放引擎必须已打开文件
        if (!player || !player.path) return {ok: false, error: '还没有打开视频'}; // 提示
        // 图片不能播放
        if (currentMedia && currentMedia.isImage) return {ok: false, error: '静态图片不需要播放'}; // 提示
        // 启动
        const ok = player.start(Number(offset) || 0); // 布尔
        // 返回
        return ok ? {ok: true} : {ok: false, error: '无法启动播放（缺少 ffmpeg 或视频信息）'}; // 结果
    }); // 处理器结束
    // 暂停
    ipcMain.handle('xu:pause', () => { // 同步
        // 未播放时返回当前位置 0
        if (!player) return {ok: false, position: 0}; // 防御
        // 暂停并返回位置
        const pos = player.pause(); // 秒
        // 返回
        return {ok: true, position: pos}; // 结果
    }); // 处理器结束
    // 停止
    ipcMain.handle('xu:stop', () => { // 同步
        // 停止播放
        if (player) player.stop(); // 防御
        // 返回
        return {ok: true}; // 结果
    }); // 处理器结束
    // 音量
    ipcMain.handle('xu:volume', (e, v) => { // 同步
        // 交给播放引擎（内部会重启 ffplay）
        if (player) player.setVolume(v); // 防御
        // 返回
        return {ok: true}; // 结果
    }); // 处理器结束
    // 循环播放开关（菜单“播放→循环播放”）
    ipcMain.handle('xu:loop', (e, v) => { // 同步
        // 播放引擎里的 loop 字段控制播完之后是否从头再来
        if (player) player.loop = !!v; // 置位
        // 返回
        return {ok: true, loop: !!(player && player.loop)}; // 结果
    }); // 处理器结束
    // 列数 / 帧率变化：视频需要按新参数重启解码
    ipcMain.handle('xu:config', (e, cfg) => { // {columns, fps}
        // 没有打开的媒体
        if (!currentMedia) return {ok: false, error: '还没有打开文件'}; // 提示
        // 图片：重新解码成新列数的网格
        if (currentMedia.isImage) { // 图片
            // try 包裹
            try { // try
                // 重新解码
                const g = xu.imageToGrid(currentMedia.path, cfg.columns); // 网格
                // 更新缓存
                lastGrid = {grid: g.grid, columns: g.columns, rows: g.rows}; // 引用
                // 更新元信息
                currentMedia.columns = g.columns; // 列
                // 行
                currentMedia.rows = g.rows; // 行
                // 画到界面
                sendFrame(g.grid, 1, g.columns, g.rows); // 渲染进程绘制
                // 返回新尺寸
                return {ok: true, columns: g.columns, rows: g.rows, outWidth: g.width, outHeight: g.height}; // 成功
            } catch (err) { // 失败
                // 返回原因
                return {ok: false, error: err.message}; // 失败
            } // try 结束
        } // 图片分支结束
        // 视频：记录当前位置，按新参数重新打开并续播
        const wasPlaying = !!(player && player.playing); // 是否在播
        // 当前位置
        const pos = player ? player.position() : 0; // 秒
        // 重新 open（会重置状态）
        const info = player.open(currentMedia.path, cfg); // 新信息
        // 更新元信息
        currentMedia.columns = info.columns; // 列
        // 行
        currentMedia.rows = info.rows; // 行
        // 更新 info（宽高不变，但 rows 变了）
        currentMedia.info = info; // 覆盖
        // 之前在播就接着播
        if (wasPlaying) player.start(pos); // 续播
        // 返回新尺寸
        return {ok: true, columns: info.columns, rows: info.rows, outWidth: info.outWidth, outHeight: info.outHeight}; // 成功
    }); // 处理器结束
    // 保存当前字符画为 PNG
    ipcMain.handle('xu:save-png', (e, fill) => saveCurrentPng(fill)); // 返回结果
    // 导出 TXT
    ipcMain.handle('xu:export-txt', () => exportCurrentTxt()); // 返回结果
    // 导出视频（异步长任务，进度通过事件推送）
    ipcMain.handle('xu:export-video', async (e, cfg) => { // 配置
        // 同一时刻只允许一个导出
        if (exportToken && !exportToken.cancelled) return {ok: false, error: '已有导出任务在进行中'}; // 提示
        // 新建取消令牌
        exportToken = {cancelled: false}; // 每次导出独立
        // try 包裹
        try { // try
            // 执行导出（进度回调转发给渲染进程）
            const r = await xu.exportVideo(cfg, (frames, expected, message) => { // 回调
                // 窗口可能已关闭
                if (mainWin && !mainWin.isDestroyed()) { // 判断
                    // 推送进度
                    mainWin.webContents.send('xu:export-progress', {frames, expected, message}); // 载荷
                } // 判断结束
            }, exportToken); // 令牌
            // 返回成功结果
            return {ok: true, result: r}; // 含编码器/帧数/实际路径
        } catch (err) { // 失败
            // 取消与失败分开返回，界面文案不同
            const cancelled = err && err.name === 'Cancelled'; // 是否用户取消
            // 返回
            return {ok: false, cancelled, error: err.message || String(err)}; // 失败
        } finally { // 收尾
            // 清空令牌
            exportToken = null; // 允许下一次导出
        } // try 结束
    }); // 处理器结束
    // 取消导出
    ipcMain.handle('xu:export-cancel', () => { // 同步
        // 有任务就置取消标志（导出循环每帧检查）
        if (exportToken) exportToken.cancelled = true; // 置位
        // 返回
        return {ok: true}; // 结果
    }); // 处理器结束
    // 定位 ffmpeg
    ipcMain.handle('xu:locate-ffmpeg', () => locateFfmpeg()); // 返回结果
    // 关于
    ipcMain.handle('xu:about', () => {
        showAbout();
        return {ok: true};
    }); // 返回
    // 当前环境（供导出对话框刷新 ffmpeg 状态）
    ipcMain.handle('xu:env', () => envInfo()); // 返回
    // 在资源管理器中显示文件
    ipcMain.handle('xu:reveal', (e, p) => { // 路径
        // 存在才显示
        if (p && fs.existsSync(p)) shell.showItemInFolder(p); // 打开所在文件夹
        // 返回
        return {ok: true}; // 结果
    }); // 处理器结束
    // 渲染进程绘制完一帧后通知（--ui-snapshot 用）
    ipcMain.on('xu:ui-ready', () => { // 一次性信号
        // 交给等待中的截图逻辑
        if (typeof onUiReady === 'function') onUiReady(); // 回调
    }); // 监听结束
} // 函数结束

// --ui-snapshot 用的就绪回调（渲染进程画完第一帧后触发）
let onUiReady = null; // 初始为空

/**
 * 构建应用菜单（文件/播放/视图/帮助），快捷键与 SPEC 一致。
 */
function buildMenu() { // 无返回值
    // 菜单模板
    const template = [ // 顶层菜单数组
        { // 文件
            label: '文件', // 中文
            submenu: [ // 子项
                {label: '打开视频/图片…', accelerator: 'CmdOrCtrl+O', click: () => sendMenu('open')}, // Ctrl+O
                {type: 'separator'}, // 分隔线
                {label: '保存当前字符画为 PNG…', accelerator: 'CmdOrCtrl+S', click: () => sendMenu('save-png')}, // Ctrl+S
                {label: '导出 TXT 字符画…', accelerator: 'CmdOrCtrl+T', click: () => sendMenu('export-txt')}, // Ctrl+T
                {label: '导出字符视频…', accelerator: 'CmdOrCtrl+E', click: () => sendMenu('export-video')}, // Ctrl+E
                {type: 'separator'}, // 分隔线
                {label: '打开输出目录', click: () => sendMenu('reveal-output')}, // 便捷入口
                {type: 'separator'}, // 分隔线
                {label: '退出', accelerator: 'CmdOrCtrl+Q', role: 'quit'}, // Ctrl+Q
            ], // 子项结束
        }, // 文件结束
        { // 播放
            label: '播放', // 中文
            submenu: [ // 子项
                {label: '播放/暂停（空格）', click: () => sendMenu('play-pause')}, // 空格快捷键在渲染进程处理（菜单加速键会抢输入框按键）
                {label: '停止', click: () => sendMenu('stop')}, // 停止
                {type: 'separator'}, // 分隔线
                {label: '循环播放', type: 'checkbox', checked: false, click: (item) => sendMenu('loop', item.checked)}, // 循环
            ], // 子项结束
        }, // 播放结束
        { // 视图
            label: '视图', // 中文
            submenu: [ // 子项
                {label: '显示/隐藏控制面板', accelerator: 'CmdOrCtrl+B', click: () => sendMenu('toggle-panel')}, // 控制面板
                {label: '重新加载界面', role: 'reload'}, // 调试用
                {label: '开发者工具', role: 'toggleDevTools'}, // 调试用
                {type: 'separator'}, // 分隔线
                {label: '实际大小', role: 'resetZoom'}, // 缩放复位
                {label: '放大', role: 'zoomIn'}, // 放大
                {label: '缩小', role: 'zoomOut'}, // 缩小
            ], // 子项结束
        }, // 视图结束
        { // 帮助
            label: '帮助', // 中文
            submenu: [ // 子项
                {label: '关于 徐某 ASCII 视频渲染器', click: () => showAbout()}, // 关于
                {label: '定位 ffmpeg…', click: () => sendMenu('locate-ffmpeg')}, // 手动定位
            ], // 子项结束
        }, // 帮助结束
    ]; // 模板结束
    // 应用菜单
    Menu.setApplicationMenu(Menu.buildFromTemplate(template)); // 设置
} // 函数结束

/**
 * 把菜单动作转发给渲染进程（界面状态、对话框都在渲染进程里管理）。
 */
function sendMenu(action, payload) { // 无返回值
    // 窗口不存在就忽略
    if (!mainWin || mainWin.isDestroyed()) return; // 防御
    // 发送事件
    mainWin.webContents.send('xu:menu', {action, payload}); // 载荷
} // 函数结束

/**
 * 创建主窗口并加载页面。
 */
function createWindow() { // 返回 BrowserWindow
    // 创建窗口
    mainWin = new BrowserWindow({ // 默认系统样式，不做自定义标题栏
        width: 1280, // 初始宽
        height: 820, // 初始高
        minWidth: 980, // 最小宽（再小控制面板会挤）
        minHeight: 620, // 最小高
        backgroundColor: '#000000', // 画布黑底，避免白闪
        title: '徐某 ASCII 视频渲染器', // 标题（页面加载后会被 title 覆盖）
        icon: path.join(__dirname, '..', 'assets', 'App.ico'), // 窗口图标（打包后由 exe 图标接管）
        webPreferences: { // 安全配置
            preload: path.join(__dirname, 'preload.js'), // 预加载脚本（contextBridge）
            contextIsolation: true, // 隔离渲染进程与主进程（Electron 推荐）
            nodeIntegration: false, // 渲染进程不直接拿 Node 能力
            spellcheck: false, // 关闭拼写检查，省内存
        }, // webPreferences 结束
    }); // 窗口创建结束
    // 加载页面
    mainWin.loadFile(path.join(__dirname, 'renderer', 'index.html')); // 原生 HTML
    // 窗口关闭时清空引用
    mainWin.on('closed', () => {
        mainWin = null;
    }); // 回收
    // 禁用页面缩放快捷键以外的行为已由菜单处理；这里禁止拖入文件时浏览器默认打开
    mainWin.webContents.on('will-navigate', (e) => e.preventDefault()); // 防止误导航
    // 返回窗口
    return mainWin; // 调用方偶尔需要
} // 函数结束

/**
 * 解析命令行参数：取出第一个以 -- 开头的参数作为模式。
 * 开发态 `electron . --selftest` 的 argv 是 [electron.exe, '.', '--selftest']；
 * 打包后是 [程序.exe, '--selftest']，两种都能正确解析。
 */
function parseCli(argv) { // 返回 {mode, args} 或 null
    // 找到第一个以 -- 开头的参数
    const idx = argv.findIndex((a, i) => i > 0 && a.startsWith('--')); // 跳过第 0 个（可执行文件）
    // 没有则不是命令行模式
    if (idx < 0) return null; // 正常开界面
    // 模式名（去掉 -- 前缀，转小写）
    const mode = argv[idx].slice(2).toLowerCase(); // 例如 'selftest'
    // 其余位置参数
    const args = argv.slice(idx + 1).filter((a) => !a.startsWith('--')); // 过滤掉 Electron 自己的开关
    // 返回
    return {mode, args}; // 结果
} // 函数结束

/**
 * 执行命令行模式，返回退出码。
 */
async function runCli(mode, args) { // 返回 Promise<number>
    // 按模式分派
    switch (mode) { // 分支
        case 'selftest': // 自检
            return cli.runSelftest(); // 返回退出码
        case 'render': // 图片→PNG
            return cli.runRender(args); // 返回退出码
        case 'export-text': // 图片→TXT
            return cli.runExportText(args); // 返回退出码
        case 'probe': // 探测媒体
            return cli.runProbe(args); // 返回退出码
        case 'export-video': // 导出视频
            return cli.runExportVideo(args); // 返回退出码
        case 'ui-snapshot': { // 界面截图：需要真实窗口
            // 参数：图片、输出 PNG、列数
            const img = args[0]; // 图片
            // 输出
            const out = args[1]; // PNG
            // 列数
            const cols = parseInt(args[2], 10) || 300; // 默认 300
            // 参数检查
            if (!img || !out) {
                cli.log('用法：--ui-snapshot <图片> <输出png> [列数]');
                return 2;
            } // 用法
            // 截图模式同样需要播放引擎与 IPC（页面初始化会调用 xu:init）
            player = new XuPlayback( // 播放引擎
                (grid, seq, columns, rows) => sendFrame(grid, seq, columns, rows), // 每帧转发
                () => {
                }, // 截图模式不关心播放结束
            ); // 结束
            // 注册 IPC（否则渲染进程调用 xu:init 会报“没有处理器”）
            registerIpc(); // 注册
            // 建菜单（保持与正常启动一致，截图里能看到同样的界面结构）
            buildMenu(); // 菜单
            // 创建窗口（隐藏，截图不需要用户看到）
            createWindow(); // 窗口
            // try 包裹：超时等异常要变成退出码 1，而不是未处理拒绝
            try { // try
                // 等页面加载完
                await new Promise((resolve) => mainWin.webContents.once('did-finish-load', resolve)); // 等待
                // 等渲染进程初始化完成（它会先调用 xu:init）
                await new Promise((r) => setTimeout(r, 300)); // 简单等待，稳定优先
                // 打开图片（会把网格发到渲染进程）
                await openMedia(img, cols, 24, 50); // 打开
                // 等待渲染进程画完并回报
                await new Promise((resolve, reject) => { // Promise
                    // 就绪回调
                    onUiReady = () => {
                        onUiReady = null;
                        resolve();
                    }; // 只触发一次
                    // 10 秒超时，避免自动化卡死
                    setTimeout(() => reject(new Error('等待界面渲染超时')), 10000); // 超时
                }); // Promise 结束
                // 截图函数
                const capture = async () => { // 返回 PNG Buffer
                    // capturePage 返回 NativeImage
                    const image = await mainWin.webContents.capturePage(); // 截图
                    // 转 PNG
                    return image.toPNG(); // Buffer
                }; // 结束
                // 保存截图
                const code = await cli.runUiSnapshot(capture, out); // 退出码
                // 关闭窗口
                if (mainWin) mainWin.destroy(); // 直接销毁
                // 返回退出码
                return code; // 结果
            } catch (err) { // 失败
                // 记录原因
                cli.log('界面截图失败：' + (err.message || err)); // 日志
                // 关闭窗口
                if (mainWin) mainWin.destroy(); // 销毁
                // 退出码 1
                return 1; // 失败
            } // try 结束
        } // 分支结束
        default: // 未知模式
            cli.log(`未知命令行模式：--${mode}`); // 提示
            // 列出支持的模式
            cli.log('支持：--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot'); // 帮助
            // 参数错误
            return 2; // 退出码
    } // switch 结束
} // 函数结束

// 命令行模式标记（app ready 后分流）
const cliInvocation = parseCli(process.argv); // 解析一次，后面复用

/**
 * 应用入口。
 */
app.whenReady().then(async () => { // Electron 初始化完成
    // 读设置（把 ffmpeg 记忆路径注入工具层）
    loadSettings(); // 必须在找 ffmpeg 之前
    // 单实例锁之外的设置：关闭硬件加速对无 GPU 的自动化环境更稳？——不关闭，视频播放需要它。
    // 命令行模式：不建窗口，直接跑完退出
    if (cliInvocation) { // 是 CLI
        // 执行
        const code = await runCli(cliInvocation.mode, cliInvocation.args); // 退出码
        // 退出应用（把退出码交给调用方，自动化脚本可判断成功/失败）
        app.exit(code); // 立即退出
        // 结束
        return; // 不再创建窗口
    } // CLI 分支结束
    // 创建播放引擎：帧回调转发给渲染进程
    player = new XuPlayback( // 实例
        (grid, seq, columns, rows) => sendFrame(grid, seq, columns, rows), // 每帧
        () => {
            if (mainWin && !mainWin.isDestroyed()) mainWin.webContents.send('xu:play-end');
        }, // 播放结束
    ); // 结束
    // 注册 IPC
    registerIpc(); // 所有处理器
    // 建菜单
    buildMenu(); // 菜单
    // 建窗口
    createWindow(); // 窗口
    // macOS 从 Dock 激活时重新建窗口（虽然主要面向 Windows，保留标准写法）
    app.on('activate', () => { // 激活
        // 没有窗口就新建
        if (BrowserWindow.getAllWindows().length === 0) createWindow(); // 新建
    }); // 监听结束
}); // whenReady 结束

/**
 * 所有窗口关闭时退出（Windows/Linux 习惯）。
 */
app.on('window-all-closed', () => { // 关闭事件
    // 停掉播放（否则 ffmpeg 会留在后台）
    if (player) player.stop(); // 停止
    // 非 macOS 直接退出
    if (process.platform !== 'darwin') app.quit(); // 退出
}); // 监听结束

/**
 * 退出前清理子进程，避免 ffmpeg/ffplay 变成孤儿进程。
 */
app.on('before-quit', () => { // 退出前
    // 停止播放并杀进程
    if (player) player.stop(); // 停止
    // 取消正在进行的导出
    if (exportToken) exportToken.cancelled = true; // 置位
}); // 监听结束
