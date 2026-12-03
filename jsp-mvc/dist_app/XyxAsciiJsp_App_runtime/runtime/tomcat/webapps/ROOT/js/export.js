/* 徐某导出进度脚本：轮询 /api/export/status，刷新进度条、日志与下载按钮。
 *
 * 为什么轮询而不是 WebSocket：导出任务可能持续几十分钟，但状态更新只需要秒级精度；
 * 轮询实现简单、不占长连接、Tomcat 默认配置就能撑住，是这里最合适的选择。
 */
(function (global) {
    'use strict';

    var jobId = '';        // 当前任务 ID
    var ctxPath = '';      // Web 应用上下文路径
    var timer = null;      // 轮询定时器
    var finished = false;  // 是否已经结束（结束后停止轮询）

    /* 简写取值。 */
    function $(id) {
        return document.getElementById(id);
    }

    /* 更新界面：进度条宽度、文本、状态徽标、下载链接。 */
    function apply(data) {
        // 进度条。
        var bar = $('progressBar');
        if (bar) {
            bar.style.width = (data.percent || 0) + '%';
        }
        // 百分比文字。
        var pct = $('progressPercent');
        if (pct) {
            pct.textContent = (data.percent || 0) + '%';
        }
        // 帧数文字。
        var frames = $('progressFrames');
        if (frames) {
            frames.textContent = (data.frames || 0) + ' / ' + (data.expected || 0) + ' 帧';
        }
        // 状态说明。
        var msg = $('progressMessage');
        if (msg) {
            msg.textContent = data.message || '';
        }
        // 状态徽标。
        var badge = $('jobState');
        if (badge) {
            badge.textContent = data.stateText || data.state || '';
            badge.className = 'badge ' + (data.state || '');
        }
        // 编码器与耗时。
        var meta = $('jobMeta');
        if (meta) {
            meta.textContent = '编码器：' + (data.encoder || '-')
                + ' · 耗时：' + (data.elapsed || 0) + ' 秒'
                + ' · 输出：' + (data.outputName || '-')
                + (data.sizeBytes ? ' · ' + (data.sizeBytes / 1048576).toFixed(1) + ' MB' : '');
        }
        // 错误信息。
        var err = $('jobError');
        if (err) {
            if (data.error) {
                err.style.display = 'block';
                err.textContent = data.error;
            } else {
                err.style.display = 'none';
            }
        }
        // 下载按钮：只有成功完成才显示。
        var dl = $('downloadLink');
        if (dl) {
            if (data.downloadUrl) {
                dl.href = data.downloadUrl;
                dl.style.display = 'inline-block';
            } else {
                dl.style.display = 'none';
            }
        }
        // 取消按钮：结束后禁用。
        var cancel = $('btnCancel');
        if (cancel) {
            cancel.disabled = !!data.finished;
        }
        // 结束则停止轮询。
        if (data.finished) {
            finished = true;
            if (timer) {
                global.clearInterval(timer);
                timer = null;
            }
        }
    }

    /* 拉一次状态。 */
    function poll() {
        // 已结束就不再请求。
        if (finished) {
            return;
        }
        // 用 fetch 请求 JSON；加时间戳防止代理缓存。
        fetch(ctxPath + '/api/export/status?job=' + encodeURIComponent(jobId) + '&_=' + Date.now(), {
            headers: {'Accept': 'application/json'}
        }).then(function (r) {
            // 解析 JSON（即使状态码非 200 也尝试解析，里面带 error）。
            return r.json();
        }).then(function (data) {
            if (data && data.ok === false) {
                // 任务不存在（服务器重启后 Job 表清空）。
                var msg = $('progressMessage');
                if (msg) {
                    msg.textContent = '任务已失效：' + (data.error || '未知原因');
                }
                finished = true;
                if (timer) {
                    global.clearInterval(timer);
                    timer = null;
                }
                return;
            }
            apply(data || {});
        }).catch(function (e) {
            // 网络错误不影响后续重试，只在状态栏提示。
            var msg = $('progressMessage');
            if (msg) {
                msg.textContent = '状态获取失败，重试中：' + e.message;
            }
        });
    }

    /* 取消导出。 */
    function cancel() {
        var btn = $('btnCancel');
        if (btn) {
            btn.disabled = true;
        }
        // 必须 POST，后端会强杀子进程并删除临时文件。
        fetch(ctxPath + '/api/export/cancel?job=' + encodeURIComponent(jobId), {method: 'POST'})
            .then(function (r) {
                return r.json();
            })
            .then(function (data) {
                var msg = $('progressMessage');
                if (msg) {
                    msg.textContent = data.message || '已请求取消';
                }
            })
            .catch(function (e) {
                var msg = $('progressMessage');
                if (msg) {
                    msg.textContent = '取消失败：' + e.message;
                }
            });
    }

    /* 初始化：传入任务 ID 与上下文路径，立即拉一次并开始轮询。 */
    function init(id, ctx) {
        jobId = id || '';
        ctxPath = ctx || '';
        // 没有任务 ID 说明是“刚打开参数页”，不轮询。
        if (!jobId) {
            return;
        }
        // 绑定取消按钮。
        var btn = $('btnCancel');
        if (btn) {
            btn.addEventListener('click', cancel);
        }
        // 先拉一次，页面立刻有内容。
        poll();
        // 每 800ms 轮询一次（进度条动画 0.25s，这个频率足够顺滑）。
        timer = global.setInterval(poll, 800);
    }

    /* 暴露给页面。 */
    global.XuExport = {init: init, poll: poll, cancel: cancel};
})(window);
