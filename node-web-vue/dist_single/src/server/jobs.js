/**
 * 徐某 ASCII 网页版 —— 导出任务管理器
 *
 * 职责：把"导出视频"这种耗时几十秒到几小时的操作变成可查询、可取消的后台任务。
 *
 * 为什么需要它：HTTP 请求不能等导出结束才返回（代理/浏览器都会超时），
 * 所以接口只负责"创建任务并立即返回任务号"，页面再轮询进度；
 * 任务对象同时保存子进程句柄，取消时可以立刻杀掉 ffmpeg 而不是等下一帧。
 */
'use strict';

// 原生 crypto：生成不可猜测的任务号（不要用自增数字，避免被别人猜到去查别人的任务）。
const crypto = require('crypto');
// ffmpeg 层：真正的导出实现与两个错误类型。
const ffmpeg = require('./ffmpeg');
// 全局配置：保留任务数、列数/帧率范围等。
const config = require('./config');

/**
 * 导出任务管理器：内存里维护最近若干条任务记录。
 *
 * 说明：任务只存在于内存，服务重启后历史记录消失——这对本地工具足够，
 * 真正的产物文件在 output/ 目录里，不会丢。
 */
class ExportJobManager {
    // 构造时初始化容器。
    constructor() {
        // id → job 的映射，按 id 直接取任务（O(1)）。
        this.jobs = new Map();
        // 创建顺序数组，用于"超出上限时丢弃最老的"。
        this.order = [];
    }

    /**
     * 创建并启动一个导出任务。
     *
     * @param {object} cfg 导出参数（见 ffmpeg.exportVideo 的说明）
     * @returns {object} 任务快照（含 id、状态、初始进度）
     */
    start(cfg) {
        // 生成 16 位十六进制任务号：够短够随机，不会与别的任务重名。
        const id = crypto.randomBytes(8).toString('hex');
        // 任务对象：既是状态记录，也是"取消令牌"。
        const job = {
            // 任务号。
            id,
            // 状态：running / done / error / cancelled。
            status: 'running',
            // 已渲染帧数。
            frames: 0,
            // 期望帧数（0 表示源时长未知，无法给出百分比）。
            expected: 0,
            // 百分比 0~100。
            percent: 0,
            // 当前步骤提示（页面直接显示）。
            message: '任务已创建，准备导出…',
            // 最终使用的编码器（回退后的真实编码器）。
            encoder: '',
            // 产物绝对路径（成功才有）。
            output: '',
            // 失败原因（失败才有）。
            error: '',
            // 产物时长（秒）。
            duration: 0,
            // 输出宽高与列行数，页面展示用。
            width: 0,
            height: 0,
            columns: 0,
            rows: 0,
            // 是否保留音频。
            audio: false,
            // 创建/更新时间戳，页面显示耗时。
            startedAt: Date.now(),
            updatedAt: Date.now(),
            // 取消标志：导出循环每帧检查它。
            cancelled: false,
            // 子进程列表：取消时直接杀，避免等下一帧。
            processes: null,
            // 请求参数快照（便于前端回显，例如列数/帧率）。
            request: {
                // 源文件路径（只给个文件名，不把绝对路径回给页面，减少信息暴露）。
                inputName: cfg.inputPath ? require('path').basename(cfg.inputPath) : '',
                // 列数。
                columns: cfg.columns,
                // 帧率。
                fps: cfg.fps,
                // 编码偏好。
                encoder: cfg.encoder,
                // 是否 H.265。
                hevc: Boolean(cfg.hevc),
                // 是否 MKV。
                matroska: Boolean(cfg.matroska),
            },
        };
        // 存入映射。
        this.jobs.set(id, job);
        // 记录创建顺序。
        this.order.push(id);
        // 超过上限时丢掉最老的任务（不能丢正在运行的，否则进度会突然消失）。
        this.prune();
        // 后台执行导出：这里不 await，接口立即返回任务号。
        this.run(job, cfg);
        // 返回初始快照。
        return this.snapshot(job);
    }

    /**
     * 清理过老的任务记录（只丢已结束的）。
     */
    prune() {
        // 超过上限才清理。
        while (this.order.length > config.MAX_JOBS) {
            // 找最早的一条。
            const oldestId = this.order[0];
            // 取任务对象。
            const oldest = this.jobs.get(oldestId);
            // 还在跑就不能删，直接退出（宁可多留几条也不丢正在进行的任务）。
            if (oldest && oldest.status === 'running') return;
            // 从顺序数组里移除。
            this.order.shift();
            // 从映射里删除。
            this.jobs.delete(oldestId);
        }
    }

    /**
     * 真正的后台执行逻辑（内部方法）。
     */
    async run(job, cfg) {
        // 进度回调：更新任务字段。
        const onProgress = function onProgress(frames, expected, message) {
            // 记录帧数。
            job.frames = frames;
            // 记录期望帧数（至少 1，避免除零）。
            job.expected = Math.max(1, expected || 0);
            // 计算百分比：期望未知时给 0，避免进度条乱跳。
            job.percent = expected > 0 ? Math.min(100, Math.floor((frames / expected) * 100)) : 0;
            // 记录当前步骤文字。
            job.message = message;
            // 刷新时间戳。
            job.updatedAt = Date.now();
        };
        // 取消判断：导出循环每帧调用。
        const isCancelled = function isCancelled() {
            return job.cancelled;
        };
        // 子进程登记：取消时可以立刻杀掉，不用等下一帧。
        const onProcesses = function onProcesses(list) {
            job.processes = list;
        };

        // 开始执行导出。
        try {
            // 调用 ffmpeg 层导出（内部包含长视频截断的全部校验）。
            const result = await ffmpeg.exportVideo(cfg, {onProgress, isCancelled, onProcesses});
            // 成功：记录产物信息。
            job.status = 'done';
            // 记录最终编码器。
            job.encoder = result.encoder;
            // 记录产物路径（页面用 job 号去下载，不回显绝对路径）。
            job.output = result.outputPath;
            // 记录产物时长。
            job.duration = result.duration;
            // 记录输出宽高与列行数。
            job.width = result.width;
            job.height = result.height;
            job.columns = result.columns;
            job.rows = result.rows;
            // 记录是否保留音频。
            job.audio = result.audio;
            // 进度拉满。
            job.frames = result.frames;
            job.expected = result.frames;
            job.percent = 100;
            // 完成提示（含文件名，页面直接展示）。
            job.message = '导出完成：' + require('path').basename(result.outputPath) + '（' + result.frames + ' 帧，编码器 ' + result.encoder + '）';
            // 刷新时间戳。
            job.updatedAt = Date.now();
        } catch (err) {
            // 用户取消：不算失败，删临时文件的工作已在 ffmpeg 层完成。
            if (err instanceof ffmpeg.CancelledError) {
                // 状态置为已取消。
                job.status = 'cancelled';
                // 提示文字。
                job.message = '已取消导出，临时文件已删除';
                // 刷新时间戳。
                job.updatedAt = Date.now();
                // 结束。
                return;
            }
            // 其它错误一律按失败处理（包括"导出中断""时长异常"这类关键校验失败）。
            job.status = 'error';
            // 保存错误信息（换行保留，页面用 pre-line 显示）。
            job.error = err && err.message ? err.message : String(err);
            // 提示文字。
            job.message = '导出失败：' + (err && err.message ? err.message.split('\n')[0] : '未知错误');
            // 刷新时间戳。
            job.updatedAt = Date.now();
        } finally {
            // 无论结果如何都清空子进程引用，避免"取消"去杀已结束的进程。
            job.processes = null;
            // 顺手清理一次过期任务记录。
            this.prune();
        }
    }

    /**
     * 取消任务：置标志 + 立即杀子进程。
     *
     * 为什么两件事都做：标志让导出循环在下一帧退出，
     * 杀进程让"正在等 ffmpeg 收尾"的 await 立刻返回，用户不用干等。
     */
    cancel(id) {
        // 查任务。
        const job = this.jobs.get(String(id));
        // 不存在回报 null，路由层转 404。
        if (!job) return null;
        // 只有运行中的任务可以取消。
        if (job.status !== 'running') return this.snapshot(job);
        // 置取消标志。
        job.cancelled = true;
        // 更新提示。
        job.message = '正在取消…';
        // 刷新时间戳。
        job.updatedAt = Date.now();
        // 立刻杀掉子进程（解码器 + 编码器），导出循环会在异常处理里删临时文件。
        if (Array.isArray(job.processes)) {
            // 逐个回收。
            job.processes.forEach(function killOne(p) {
                ffmpeg.killProcess(p);
            });
        }
        // 返回最新快照。
        return this.snapshot(job);
    }

    /**
     * 取任务快照（对外只暴露必要字段，绝对路径等敏感信息留在服务端）。
     */
    snapshot(job) {
        // 没有任务返回 null。
        if (!job) return null;
        // 返回浅拷贝，防止调用方误改内部状态。
        return {
            // 任务号。
            id: job.id,
            // 状态。
            status: job.status,
            // 进度数字。
            frames: job.frames,
            expected: job.expected,
            percent: job.percent,
            // 当前提示。
            message: job.message,
            // 编码器名。
            encoder: job.encoder,
            // 产物文件名（只给名字，不给绝对路径）。
            outputName: job.output ? require('path').basename(job.output) : '',
            // 失败原因。
            error: job.error,
            // 产物时长。
            duration: job.duration,
            // 输出尺寸与列行数。
            width: job.width,
            height: job.height,
            columns: job.columns,
            rows: job.rows,
            // 是否保留音频。
            audio: job.audio,
            // 时间戳与耗时（秒）。
            startedAt: job.startedAt,
            updatedAt: job.updatedAt,
            elapsed: Math.max(0, Math.round((job.updatedAt - job.startedAt) / 1000)),
            // 请求参数回显。
            request: job.request,
        };
    }

    /**
     * 按 id 取任务快照。
     */
    get(id) {
        // 直接查映射再快照。
        return this.snapshot(this.jobs.get(String(id)));
    }

    /**
     * 按 id 取任务内部对象（下载接口需要真实文件路径）。
     */
    getInternal(id) {
        // Map.get 找不到返回 undefined，这里转成 null 便于判断。
        return this.jobs.get(String(id)) || null;
    }

    /**
     * 列出最近的任务（新的在前），页面"导出记录"用。
     */
    list() {
        // 从新到旧映射成快照。
        return this.order.slice().reverse().map((id) => this.snapshot(this.jobs.get(id))).filter(Boolean);
    }
}

// 导出单例：整个服务共用一份任务表。
module.exports = new ExportJobManager();
