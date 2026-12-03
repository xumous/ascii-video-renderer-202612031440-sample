'use strict'; // 严格模式：预加载脚本运行在“隔离世界”，严格模式避免变量泄漏到页面

/**
 * 徐某 ASCII 视频渲染器 · 预加载脚本
 *
 * 作用：在“渲染进程页面”和“主进程”之间开一条受控通道。
 * 为什么需要它：
 *   contextIsolation=true 且 nodeIntegration=false 时，页面里的 JS 拿不到 Node/Electron 能力，
 *   只能通过这里用 contextBridge 暴露少量明确的方法，既满足功能需求，又不会把整个 Node 暴露给网页。
 *
 * 暴露的接口统一挂在 window.xu 上，命名与主进程 IPC 一一对应，便于对照阅读。
 */

// electron 的渲染进程侧 API
const {contextBridge, ipcRenderer, webUtils} = require('electron');

// 暴露给页面
contextBridge.exposeInMainWorld('xu', { // 页面通过 window.xu.xxx 调用
    // ---------- 基础信息 ----------
    init: () => ipcRenderer.invoke('xu:init'), // 版本、ffmpeg 路径、默认参数
    // ---------- 文件 ----------
    openDialog: (kind) => ipcRenderer.invoke('xu:open-dialog', kind), // 'media' | 'image'
    // 打开媒体：{path, columns, fps, volume}
    openMedia: (opts) => ipcRenderer.invoke('xu:open-media', opts),
    // ---------- 播放 ----------
    play: (offset) => ipcRenderer.invoke('xu:play', offset), // 从 offset 秒开始
    pause: () => ipcRenderer.invoke('xu:pause'), // 返回当前位置
    stop: () => ipcRenderer.invoke('xu:stop'), // 停止
    setVolume: (v) => ipcRenderer.invoke('xu:volume', v), // 0~100
    setLoop: (v) => ipcRenderer.invoke('xu:loop', v), // 循环播放开关
    setConfig: (cfg) => ipcRenderer.invoke('xu:config', cfg), // {columns, fps} 改变后按新参数重启
    // ---------- 输出 ----------
    choosePath: (opts) => ipcRenderer.invoke('xu:choose-path', opts), // 导出对话框的“浏览…”
    savePng: (fill) => ipcRenderer.invoke('xu:save-png', fill), // 保存当前字符画
    exportTxt: () => ipcRenderer.invoke('xu:export-txt'), // 导出 TXT
    exportVideo: (cfg) => ipcRenderer.invoke('xu:export-video', cfg), // 导出字符视频（长任务）
    cancelExport: () => ipcRenderer.invoke('xu:export-cancel'), // 取消导出
    // ---------- 环境 ----------
    locateFfmpeg: () => ipcRenderer.invoke('xu:locate-ffmpeg'), // 手动定位 ffmpeg
    env: () => ipcRenderer.invoke('xu:env'), // 刷新环境信息
    about: () => ipcRenderer.invoke('xu:about'), // 关于对话框
    reveal: (p) => ipcRenderer.invoke('xu:reveal', p), // 在资源管理器中显示
    // ---------- 事件订阅 ----------
    onFrame: (cb) => { // 每帧网格
        // 包装一层，避免把 event 对象传给页面
        ipcRenderer.on('xu:frame', (e, payload) => cb(payload)); // payload = {seq, columns, rows, data}
    }, // 结束
    onPlayEnd: (cb) => { // 播放自然结束
        ipcRenderer.on('xu:play-end', () => cb()); // 无参数
    }, // 结束
    onExportProgress: (cb) => { // 导出进度
        ipcRenderer.on('xu:export-progress', (e, payload) => cb(payload)); // {frames, expected, message}
    }, // 结束
    onMenu: (cb) => { // 菜单动作
        ipcRenderer.on('xu:menu', (e, payload) => cb(payload)); // {action, payload}
    }, // 结束
    onMediaState: (cb) => { // 主进程发起的打开（如 --ui-snapshot）需要同步界面状态
        ipcRenderer.on('xu:media-state', (e, state) => cb(state)); // 媒体状态对象
    }, // 结束
    // ---------- 工具 ----------
    // 把拖入的 File 对象换成磁盘绝对路径（Electron 32+ 已移除 File.path，必须用 webUtils）
    pathForFile: (file) => webUtils.getPathForFile(file), // 返回绝对路径
    // 通知主进程“界面已渲染完一帧”（--ui-snapshot 用）
    uiReady: () => ipcRenderer.send('xu:ui-ready'), // 单向消息
}); // 暴露结束
