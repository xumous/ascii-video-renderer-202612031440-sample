// 徐某 ASCII 视频工坊 · 网页版前端逻辑（原生 JS，无构建步骤）
// 与后端约定：/api/stream 返回 [4 字节长度][PNG] 连续帧；/api/audio 支持 Range。
'use strict'; // 严格模式

const $ = (id) => document.getElementById(id); // 简写
const cv = $('screen'); // 画布
const ctx = cv.getContext('2d'); // 2D 上下文
const audio = $('audio'); // 音频元素

const state = { // 全局状态
    path: '', // 当前媒体路径
    isVideo: false, // 是否视频
    duration: 0, // 总时长
    playing: false, // 是否播放中
    base: 0, // 本次播放起点（秒）
    t0: 0, // 本次播放起始系统时间
    abort: null, // 帧流中断控制器
    busy: false, // 防止重复启动
};

// 状态栏
function setStatus(text) {
    $('status').textContent = text;
} // 更新文本
// 秒 -> mm:ss
function fmt(sec) {
    sec = Math.max(0, Math.floor(sec || 0));
    return String(Math.floor(sec / 60)).padStart(2, '0') + ':' + String(sec % 60).padStart(2, '0');
} // 格式化
// 当前播放位置
function position() {
    return state.playing ? Math.min(state.duration || 1e9, state.base + (performance.now() - state.t0) / 1000) : state.base;
} // 计算
// 查询参数
function qs(obj) {
    return Object.entries(obj).map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
} // 拼串
// 列数/帧率/背景
const cols = () => Number($('cols').value); // 列
const fps = () => Number($('fps').value); // 帧率
const fill = () => ($('fill').checked ? 1 : 0); // 背景

// 启动时检查后端状态
fetch('/api/health').then((r) => r.json()).then((h) => { // 请求
    $('ffmpegBadge').textContent = h.ffmpeg ? 'FFmpeg 就绪' : '缺少 FFmpeg'; // 徽标
    $('ffmpegBadge').style.color = h.ffmpeg ? '' : '#ff6b6b'; // 缺工具时变红
    if (h.ffmpeg) setStatus('服务已就绪，打开视频即可开始'); // 状态
}).catch(() => setStatus('无法连接后端服务')); // 失败

// 探测媒体信息
async function probe(path) { // 异步
    const r = await fetch('/api/probe?' + qs({path})); // 请求
    const info = await r.json(); // 解析
    if (!info || info.width <= 0) throw new Error(info.error || '无法读取媒体信息'); // 失败
    return info; // 返回
}

// 打开媒体
async function openPath(path) { // 异步
    if (!path) return; // 空路径
    try { // 捕获错误
        setStatus('正在读取：' + path); // 提示
        stopAll(false); // 先停止
        const info = await probe(path); // 探测
        state.path = path; // 记录
        state.duration = info.duration || 0; // 时长
        state.isVideo = !/\.(png|jpe?g|bmp|gif|webp)$/i.test(path); // 判断类型
        $('pathInput').value = path; // 回填输入框
        $('meta').textContent = `${info.width}×${info.height} · ${info.audio ? '含音频' : '无音频'}`; // 元信息
        $('hint').style.display = 'none'; // 隐藏提示
        $('seek').value = 0; // 进度归零
        updateTime(0); // 时间
        if (state.isVideo) { // 视频
            setStatus('已载入，点击播放'); // 提示
            await renderOnce(0); // 显示首帧
            audio.src = '/api/audio?' + qs({path}); // 音频源
            audio.volume = Number($('volume').value) / 100; // 音量
        } else { // 图片
            setStatus('静态图片已载入'); // 提示
            await renderOnce(0); // 解码一帧
            audio.removeAttribute('src'); // 无音频
        }
    } catch (e) { // 失败
        setStatus('打开失败：' + e.message); // 状态
        alert('打开失败：' + e.message); // 弹窗
    }
}

// 渲染单帧（暂停时 / 图片）
async function renderOnce(t) { // 异步
    if (!state.path) return; // 没文件
    const r = await fetch('/api/frame?' + qs({path: state.path, t, cols: cols(), fill: fill()})); // 请求
    if (!r.ok) {
        const e = await r.json().catch(() => ({}));
        throw new Error(e.error || '渲染失败');
    } // 失败
    const bmp = await createImageBitmap(await r.blob()); // 解码
    drawBitmap(bmp); // 绘制
}

// 把位图画到画布（尺寸随字符配置变化）
function drawBitmap(bmp) { // 绘制
    if (cv.width !== bmp.width || cv.height !== bmp.height) {
        cv.width = bmp.width;
        cv.height = bmp.height;
    } // 调整画布
    ctx.imageSmoothingEnabled = false; // 关闭平滑，保持字符像素感
    ctx.drawImage(bmp, 0, 0); // 绘制
}

// 开始播放：建立帧流 + 启动音频
async function play() { // 异步
    if (!state.path || !state.isVideo || state.playing) return; // 条件
    const start = Math.min(state.base, state.duration || state.base); // 起点
    state.playing = true; // 标记
    state.base = start; // 记录
    state.t0 = performance.now(); // 计时
    $('btnPlay').textContent = '❚❚ 暂停'; // 按钮
    setStatus('正在播放（字符流）'); // 状态
    if (audio.src) { // 有音频
        try {
            audio.currentTime = start;
            await audio.play();
        } catch (e) { /* 浏览器可能禁止自动播放 */
        }
    }
    streamLoop(start); // 启动帧流
}

// 帧流循环：解析长度前缀 PNG
async function streamLoop(start) { // 异步
    const ctl = new AbortController(); // 中断器
    state.abort = ctl; // 记录
    try { // 捕获中断
        const r = await fetch('/api/stream?' + qs({
            path: state.path,
            t: start,
            cols: cols(),
            fps: fps(),
            fill: fill()
        }), {signal: ctl.signal}); // 请求
        if (!r.ok) throw new Error('帧流失败'); // 失败
        const reader = r.body.getReader(); // 读流
        let buf = new Uint8Array(0); // 缓冲
        while (state.playing) { // 播放期间
            const {value, done} = await reader.read(); // 读一块
            if (done) break; // 结束
            if (!value || !value.length) continue; // 空块
            const merged = new Uint8Array(buf.length + value.length); // 合并缓冲
            merged.set(buf, 0);
            merged.set(value, buf.length); // 复制
            buf = merged; // 更新
            while (buf.length >= 4) { // 至少有一个长度头
                const len = new DataView(buf.buffer, buf.byteOffset, 4).getUint32(0); // 帧长
                if (buf.length < 4 + len) break; // 数据还不够
                const png = buf.slice(4, 4 + len); // 取出 PNG
                buf = buf.slice(4 + len); // 剩余
                const bmp = await createImageBitmap(new Blob([png], {type: 'image/png'})); // 解码
                drawBitmap(bmp); // 显示
            }
        }
        if (state.playing) {
            stopAll(true);
            setStatus('播放结束');
        } // 自然结束
    } catch (e) { // 中断或失败
        if (state.playing && e.name !== 'AbortError') {
            stopAll(true);
            setStatus('播放中断：' + e.message);
        } // 报错
    }
}

// 暂停
function pause() { // 同步
    if (!state.playing) return; // 未播放
    state.base = position(); // 记住位置
    state.playing = false; // 标记
    if (state.abort) {
        try {
            state.abort.abort();
        } catch (e) { /* 忽略 */
        }
        state.abort = null;
    } // 停流
    audio.pause(); // 停音频
    $('btnPlay').textContent = '▶ 播放'; // 按钮
    setStatus('已暂停于 ' + fmt(state.base)); // 状态
}

// 停止
function stopAll(keepPath = true) { // 同步
    state.playing = false; // 标记
    if (state.abort) {
        try {
            state.abort.abort();
        } catch (e) { /* 忽略 */
        }
        state.abort = null;
    } // 停流
    try {
        audio.pause();
        audio.currentTime = 0;
    } catch (e) { /* 忽略 */
    } // 停音频
    state.base = 0; // 归零
    $('btnPlay').textContent = '▶ 播放'; // 按钮
    $('seek').value = 0; // 进度
    updateTime(0); // 时间
    if (!keepPath) {
        state.path = '';
    } // 清空路径
}

// 更新时间显示
function updateTime(t) { // 同步
    $('time').textContent = fmt(t) + ' / ' + fmt(state.duration); // 文本
}

// 定时刷新进度
setInterval(() => { // 200ms
    if (!state.playing) return; // 未播放
    const p = position(); // 位置
    updateTime(p); // 时间
    if (state.duration > 0) $('seek').value = String(Math.round(p / state.duration * 1000)); // 进度条
}, 200);

// 打开路径按钮
$('btnOpenPath').onclick = () => openPath($('pathInput').value.trim()); // 点击
$('pathInput').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') openPath($('pathInput').value.trim());
}); // 回车

// 选择文件 → 上传
$('btnPick').onclick = () => $('fileInput').click(); // 触发文件选择
$('fileInput').onchange = () => {
    const f = $('fileInput').files[0];
    if (f) uploadFile(f);
}; // 选中后上传

// 上传文件（XHR 便于显示进度）
function uploadFile(file) { // 同步启动
    const bar = $('uploadBar'), fillEl = $('uploadFill'); // 元素
    bar.hidden = false;
    fillEl.style.width = '0%'; // 显示
    const xhr = new XMLHttpRequest(); // XHR
    xhr.open('POST', '/api/upload?' + qs({name: file.name})); // 请求
    xhr.upload.onprogress = (e) => {
        if (e.lengthComputable) fillEl.style.width = (e.loaded / e.total * 100).toFixed(1) + '%';
    }; // 进度
    xhr.onload = () => { // 完成
        bar.hidden = true; // 隐藏
        try {
            const j = JSON.parse(xhr.responseText);
            if (j.path) openPath(j.path); else alert(j.error || '上传失败');
        } catch (e) {
            alert('上传失败');
        } // 打开
    };
    xhr.onerror = () => {
        bar.hidden = true;
        alert('上传失败');
    }; // 网络错误
    xhr.send(file); // 发送
}

// 拖拽上传
const dz = $('dropzone'); // 区域
dz.addEventListener('dragover', (e) => {
    e.preventDefault();
    dz.classList.add('drag');
}); // 悬停
dz.addEventListener('dragleave', () => dz.classList.remove('drag')); // 离开
dz.addEventListener('drop', (e) => {
    e.preventDefault();
    dz.classList.remove('drag');
    const f = e.dataTransfer.files[0];
    if (f) uploadFile(f);
}); // 放下

// 播放/暂停
$('btnPlay').onclick = () => {
    if (state.playing) pause(); else play();
}; // 切换
// 停止
$('btnStop').onclick = () => {
    stopAll(true);
    renderOnce(0).catch(() => {
    });
    setStatus('已停止');
}; // 停止并回到首帧

// 拖动进度条
$('seek').onchange = async () => { // 松开时
    const t = Number($('seek').value) / 1000 * (state.duration || 0); // 目标时间
    if (state.playing) { // 播放中：重启
        state.playing = false;
        if (state.abort) state.abort.abort(); // 停旧流
        state.base = t; // 新位置
        await play(); // 重新播放
    } else { // 暂停：只渲染一帧
        state.base = t;
        updateTime(t); // 记录
        try {
            await renderOnce(t);
        } catch (e) {
            setStatus('跳转失败：' + e.message);
        } // 渲染
    }
};

// 列数变化：重绘/重启
$('cols').oninput = () => {
    $('colsVal').textContent = $('cols').value;
    scheduleRefresh();
}; // 输入
// 帧率变化
$('fps').oninput = () => {
    $('fpsVal').textContent = $('fps').value;
    scheduleRefresh();
}; // 输入
// 背景填充
$('fill').onchange = () => scheduleRefresh(); // 变化

let refreshTimer = null; // 防抖计时器
function scheduleRefresh() { // 防抖：拖动滑块 200ms 后只执行最后一次
    clearTimeout(refreshTimer); // 取消旧任务
    refreshTimer = setTimeout(async () => { // 排程
        if (!state.path) return; // 没文件
        if (state.playing) {
            const t = position();
            state.playing = false;
            if (state.abort) state.abort.abort();
            state.base = t;
            await play();
        } // 重启
        else {
            try {
                await renderOnce(state.base);
            } catch (e) { /* 忽略 */
            }
        } // 重绘
    }, 200);
}

// 音量
$('volume').oninput = () => {
    audio.volume = Number($('volume').value) / 100;
}; // 实时

// 导出视频
$('btnExport').onclick = async () => { // 异步
    if (!state.path) {
        alert('请先打开视频');
        return;
    } // 校验
    if (!confirm('将按当前列数/帧率导出字符视频，输出到源文件同目录，是否继续？')) return; // 确认
    $('btnExport').disabled = true;
    $('exportFill').style.width = '0%';
    $('exportMsg').textContent = '正在启动…'; // 界面
    try { // 请求
        const body = {
            path: state.path, cols: cols(), fps: fps(), encoder: $('encoder').value,
            quality: Number($('quality').value), mkv: $('mkv').checked, hevc: $('hevc').checked,
            audio: $('audio').checked, fill: $('fill').checked
        }; // 参数
        const r = await fetch('/api/export', {
            method: 'POST',
            headers: {'Content-Type': 'application/json'},
            body: JSON.stringify(body)
        }); // 发送
        const j = await r.json(); // 任务
        if (!j.id) throw new Error(j.error || '启动失败'); // 失败
        pollExport(j.id); // 轮询
    } catch (e) {
        $('exportMsg').textContent = '导出失败：' + e.message;
        $('btnExport').disabled = false;
    } // 失败
};

// 轮询导出进度
function pollExport(id) { // 同步启动
    const timer = setInterval(async () => { // 300ms
        try { // 请求
            const r = await fetch('/api/export/' + id); // 查询
            const j = await r.json(); // 状态
            const pct = j.total > 0 ? Math.min(100, j.progress / j.total * 100) : 0; // 百分比
            $('exportFill').style.width = pct.toFixed(1) + '%'; // 进度
            $('exportMsg').textContent = j.message || ''; // 文本
            if (j.done) { // 完成
                clearInterval(timer); // 停止轮询
                $('btnExport').disabled = false; // 恢复
                $('exportFill').style.width = j.ok ? '100%' : '0%'; // 进度
                if (j.ok) alert('导出成功：\n' + j.message); else alert('导出失败：\n' + j.message); // 提示
            }
        } catch (e) {
            clearInterval(timer);
            $('btnExport').disabled = false;
            $('exportMsg').textContent = '查询失败：' + e.message;
        } // 网络错误
    }, 300);
}

// 保存 PNG
$('btnPng').onclick = async () => { // 异步
    if (!state.path) return; // 校验
    const r = await fetch('/api/frame?' + qs({path: state.path, t: position(), cols: cols(), fill: fill()})); // 请求
    if (!r.ok) {
        alert('保存失败');
        return;
    } // 失败
    download(await r.blob(), 'xyx-ascii.png'); // 下载
};

// 保存 TXT
$('btnTxt').onclick = async () => { // 异步
    if (!state.path) return; // 校验
    const r = await fetch('/api/text?' + qs({path: state.path, t: position(), cols: cols()})); // 请求
    if (!r.ok) {
        alert('保存失败');
        return;
    } // 失败
    download(await r.blob(), 'xyx-ascii.txt'); // 下载
};

// 触发浏览器下载
function download(blob, name) { // 同步
    const a = document.createElement('a'); // 链接
    a.href = URL.createObjectURL(blob); // 临时地址
    a.download = name; // 文件名
    a.click(); // 点击
    setTimeout(() => URL.revokeObjectURL(a.href), 5000); // 释放
}

// 快捷键：空格播放/暂停
document.addEventListener('keydown', (e) => { // 监听
    if (e.code === 'Space' && !/INPUT|SELECT|TEXTAREA/.test(document.activeElement.tagName)) {
        e.preventDefault();
        if (state.playing) pause(); else play();
    } // 切换
});
