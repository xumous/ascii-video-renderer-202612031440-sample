'use strict'; // 严格模式：前端逻辑较多，严格模式能避免拼错变量名时静默生成全局变量
// ↑ 整份脚本都包在下面的 IIFE 里，避免污染 window

/**
 * 徐某 ASCII 字符视频播放/导出器 —— 前端逻辑（原生 JS，零框架）
 *
 * 核心思路：
 *   1. 后端 /api/frame 返回“列×行”的原始 RGB 网格（每格一个像素）；
 *   2. 前端用内嵌图集（atlas.js）逐格绘制：查查找表选字符、算前景/背景色、
 *      用 4×8 的 alpha 蒙版在 bg→fg 之间插值，写到 Canvas 的 ImageData；
 *   3. 绘制算法与后端 ascii.js、Python xu_ascii.py 完全一致，保证“屏幕所见 = 导出结果”；
 *   4. 原声由 <audio> 播放 /api/media（支持 Range），音量与画面同源控制。
 */
(function () { // IIFE：立即执行，函数作用域内的变量不会泄漏到全局
    // ===================== 1. 图集初始化 =====================

    // base64 → Uint8Array：浏览器 atob 返回二进制字符串，逐字符取码点即可还原字节
    function base64ToBytes(b64) { // 参数是 atlas.js 内嵌的 base64 字符串
        // 解码成二进制字符串（每个字符代表 1 个字节）
        const bin = atob(b64); // 例如 "\u0000\u0000..."
        // 预分配定长字节数组
        const out = new Uint8Array(bin.length); // 3391 字节
        // 逐字节转换
        for (let i = 0; i < bin.length; i++) { // 线性扫描
            // charCodeAt 取 0~255
            out[i] = bin.charCodeAt(i); // 写入
        }
        // 返回
        return out; // Uint8Array
    }

    // 图集原始数据（3391 字节：蒙版 + 字符顺序 + 查找表）
    const RAW = base64ToBytes(window.XU_ATLAS_BLOB || ''); // atlas.js 定义在 window 上
    // 字符格宽（与后端、桌面版一致）
    const CELL_W = 4; // 4 像素
    // 字符格高
    const CELL_H = 8; // 8 像素
    // 字符个数
    const GLYPH_COUNT = 95; // ASCII 32~126
    // 蒙版字节数
    const MASK_BYTES = GLYPH_COUNT * CELL_W * CELL_H; // 3040
    // 数据长度校验：不对就提示而不是画出乱七八糟的东西
    if (RAW.length !== MASK_BYTES + GLYPH_COUNT + 256) { // 期望 3391
        // 在状态栏提示
        document.getElementById('hint').textContent = '图集数据异常，无法渲染字符画'; // 前端提示
    }
    // 蒙版视图（零拷贝）
    const MASKS = RAW.subarray(0, MASK_BYTES); // 0..3040
    // 字符顺序字符串：95 个字符，按墨量升序
    const ORDER = String.fromCharCode.apply(null, RAW.subarray(MASK_BYTES, MASK_BYTES + GLYPH_COUNT)); // apply 展开 95 个字节
    // 亮度查找表：256 项，值是字符序号
    const LOOKUP = RAW.subarray(MASK_BYTES + GLYPH_COUNT, MASK_BYTES + GLYPH_COUNT + 256); // 3135..3391
    // 字符墨量数组（0~1）
    const COVERAGE = new Float32Array(GLYPH_COUNT); // 预分配
    // 逐个字符求 32 像素 alpha 平均值
    for (let g = 0; g < GLYPH_COUNT; g++) { // 95 次
        // 累加器
        let sum = 0; // 每个字符重新累计
        // 32 个像素
        for (let i = 0; i < CELL_W * CELL_H; i++) { // 4×8
            // 累加 alpha
            sum += MASKS[g * CELL_W * CELL_H + i]; // 0~255
        }
        // 归一化：除以 255 再除以像素数
        COVERAGE[g] = sum / 255 / (CELL_W * CELL_H); // 与后端 atlas.js 完全一致
    }

    // Rec.709 亮度权重
    const WR = 0.2126; // 红
    // 绿
    const WG = 0.7152; // 绿权重最大
    // 蓝
    const WB = 0.0722; // 蓝权重最小

    // 银行家舍入（四舍六入五取偶），与后端 ascii.js / Python rint 一致
    function rint(v) { // 返回整数
        // 整数部分
        const f = Math.floor(v); // 向下取整
        // 小数部分
        const d = v - f; // 0~1
        // 小于 0.5 舍弃
        if (d < 0.5) return f; // 例如 2.4 → 2
        // 大于 0.5 进位
        if (d > 0.5) return f + 1; // 例如 2.6 → 3
        // 正好 0.5：偶数保留、奇数进位
        return (f % 2 === 0) ? f : f + 1; // 2.5 → 2，3.5 → 4
    }

    // 保持色相缩放到目标亮度（与后端 scaleColor 一致）
    function scaleColor(r, g, b, yTarget, out) { // out 是复用的三元数组
        // 当前亮度
        const y = (r * WR + g * WG + b * WB) / 255; // 0~1
        // 全黑像素直接输出黑色
        if (y < 1e-6) { // 无法缩放
            // 红
            out[0] = 0; // 0
            // 绿
            out[1] = 0; // 0
            // 蓝
            out[2] = 0; // 0
            // 返回
            return out; // 复用数组
        }
        // 缩放系数
        const s = yTarget / Math.max(y, 1e-6); // 三通道同乘
        // 缩放后的三通道
        let rr = r * s; // 红
        // 绿
        let gg = g * s; // 绿
        // 蓝
        let bb = b * s; // 蓝
        // 峰值
        const peak = Math.max(rr, gg, bb); // 判断溢出
        // 超过 255 就整体压回，避免偏色
        if (peak > 255) { // 过曝
            // 压回系数
            const k = 255 / Math.max(peak, 1e-6); // <1
            // 红
            rr *= k; // 压
            // 绿
            gg *= k; // 压
            // 蓝
            bb *= k; // 压
        }
        // 裁剪 + 舍入写回
        out[0] = rint(Math.min(255, Math.max(0, rr))); // 红
        // 绿
        out[1] = rint(Math.min(255, Math.max(0, gg))); // 绿
        // 蓝
        out[2] = rint(Math.min(255, Math.max(0, bb))); // 蓝
        // 返回
        return out; // 复用
    }

    // ===================== 2. DOM 与状态 =====================

    // 画布及其 2D 上下文
    const canvas = document.getElementById('screen'); // 字符画画布
    // 上下文用 willReadFrequently:false（我们只写不读，让浏览器选择 GPU 路径）
    const ctx = canvas.getContext('2d', {alpha: false}); // 不透明画布，省一次合成
    // 音频元素
    const audio = document.getElementById('audio'); // 原声
    // 空状态提示
    const emptyEl = document.getElementById('empty'); // “拖入视频”
    // 舞台容器（拖拽事件绑定在它上面）
    const stageEl = document.getElementById('stage'); // 画布区
    // 拖拽遮罩
    const dropmaskEl = document.getElementById('dropmask'); // 提示层
    // 状态栏左侧提示
    const hintEl = document.getElementById('hint'); // 操作提示
    // 状态栏右侧布局信息
    const statusEl = document.getElementById('status'); // 列×行 · 输出 W×H · 徐某
    // 媒体信息块
    const mediaInfoEl = document.getElementById('mediaInfo'); // 文件名/分辨率
    // 版本说明块
    const versionEl = document.getElementById('version'); // 版本说明文字
    // 进度容器
    const progressEl = document.getElementById('progress'); // 导出进度
    // 进度条填充
    const barFillEl = document.getElementById('barFill'); // 宽度百分比
    // 进度文字
    const progressTextEl = document.getElementById('progressText'); // 状态描述
    // 下载链接
    const dlLinkEl = document.getElementById('dlLink'); // 导出完成后的下载入口
    // 隐藏文件选择框
    const fileInputEl = document.getElementById('fileInput'); // 上传用
    // 服务器路径输入框
    const serverPathEl = document.getElementById('serverPath'); // 绝对路径
    // 列数滑块
    const colsEl = document.getElementById('cols'); // 10~800
    // 列数显示
    const colsValEl = document.getElementById('colsVal'); // 数值
    // 帧率滑块
    const fpsEl = document.getElementById('fps'); // 1~60
    // 帧率显示
    const fpsValEl = document.getElementById('fpsVal'); // 数值
    // 音量滑块
    const volEl = document.getElementById('vol'); // 0~100
    // 音量显示
    const volValEl = document.getElementById('volVal'); // 数值
    // 背景填充复选框
    const fillEl = document.getElementById('fill'); // 默认勾选
    // 播放/暂停按钮
    const btnPlayEl = document.getElementById('btnPlay'); // 文字随状态变化
    // 保存 PNG 按钮
    const btnPngEl = document.getElementById('btnPng'); // 导出当前画布
    // 导出视频按钮
    const btnVideoEl = document.getElementById('btnVideo'); // 启动导出
    // 导出 TXT 按钮
    const btnTxtEl = document.getElementById('btnTxt'); // 当前画面转 TXT
    // 取消导出按钮
    const btnCancelEl = document.getElementById('btnCancel'); // 运行中可取消

    // 运行状态对象：集中管理，避免散落的全局变量
    const state = { // 状态
        columns: 300, // 当前列数（与滑块一致）
        fps: 24, // 当前帧率
        volume: 50, // 当前音量（0~100）
        fill: true, // 是否背景填充
        playing: false, // 是否正在播放
        seq: -1, // 已绘制的帧序号
        gridCols: 0, // 已绘制网格的列数
        gridRows: 0, // 已绘制网格的行数
        outW: 0, // 输出像素宽
        outH: 0, // 输出像素高
        position: 0, // 当前播放位置（秒）
        mediaPath: '', // 当前媒体绝对路径（用于判断是否换片）
        duration: 0, // 媒体时长（秒）
        hasAudio: false, // 是否有音轨
        pollTimer: 0, // 轮询定时器句柄
        restartTimer: 0, // 改列数时的防抖定时器句柄
        jobId: '', // 正在进行的导出任务 ID
        jobTimer: 0, // 导出进度轮询定时器
    }; // 状态对象结束

    // 更新左侧提示文字
    function setHint(text) { // 参数：任意文本
        // 直接写 textContent（不用 innerHTML，杜绝 XSS）
        hintEl.textContent = String(text || ''); // 安全写入
    }

    // 更新右侧状态栏：格式由 SPEC 规定，末尾必须署名“徐某”
    function updateStatusBar() { // 无参
        // 列×行
        const cols = state.gridCols || state.columns; // 优先用真实网格列数
        // 行数
        const rows = state.gridRows || 0; // 未播放时为 0
        // 输出宽
        const outW = state.outW || cols * CELL_W; // 未渲染时按列数估算
        // 输出高
        const outH = state.outH || rows * CELL_H; // 未渲染时按行数估算
        // 拼接并写入
        statusEl.textContent = `${cols}×${rows} · 字符 4×8 px · 输出 ${outW}×${outH} · 徐某`; // 固定格式
    }

    // ===================== 3. 字符画渲染 =====================

    // 把“列×行”的 RGB 网格绘制到画布（与后端 renderGrid 逐像素一致）
    function drawGrid(grid, columns, rows, fill) { // grid 是 Uint8Array
        // 输出宽 = 列 × 4
        const outW = columns * CELL_W; // 像素
        // 输出高 = 行 × 8
        const outH = rows * CELL_H; // 像素
        // 画布尺寸变化时才重设（重设会清空并重建上下文状态，开销较大）
        if (canvas.width !== outW || canvas.height !== outH) { // 尺寸不同
            // 设置宽
            canvas.width = outW; // 真实分辨率
            // 设置高
            canvas.height = outH; // 真实分辨率
        }
        // 创建像素缓冲（每个像素 4 字节 RGBA）
        const img = ctx.createImageData(outW, outH); // 新的 ImageData
        // 取数据视图，循环里直接写字节最快
        const data = img.data; // Uint8ClampedArray（赋值自动裁剪取整）
        // 复用前景色数组
        const fg = [0, 0, 0]; // RGB
        // 复用背景色数组
        const bg = [0, 0, 0]; // RGB
        // 逐字符行
        for (let cy = 0; cy < rows; cy++) { // cy = 行号
            // 该行在画布中的起始像素行
            const baseY = cy * CELL_H; // 例如 5 行 → 40
            // 逐字符列
            for (let cx = 0; cx < columns; cx++) { // cx = 列号
                // 网格中该格子的字节下标
                const p = (cy * columns + cx) * 3; // 每格 3 字节
                // 源色三通道
                const r = grid[p]; // 红
                // 绿
                const g = grid[p + 1]; // 绿
                // 蓝
                const b = grid[p + 2]; // 蓝
                // 浮点亮度
                const y = (r * WR + g * WG + b * WB) / 255; // 0~1
                // 整数亮度（查表下标）
                const y255 = Math.min(255, Math.max(0, rint(r * WR + g * WG + b * WB))); // 0~255
                // 查表得到字符序号
                const idx = LOOKUP[y255]; // 0~94
                // 该字符的墨量
                const cov = COVERAGE[idx]; // 0~1
                // 前景亮度：min(1, luma+0.26)
                const wantFg = Math.min(1, y + 0.26); // 笔画更亮
                // 计算前景色
                scaleColor(r, g, b, wantFg, fg); // 写进 fg
                // 背景处理
                if (fill) { // 背景填充打开
                    // 反解背景亮度
                    let bgY = (y - cov * wantFg) / Math.max(1e-6, 1 - cov); // 公式与后端一致
                    // 裁剪到 0~1
                    bgY = Math.min(1, Math.max(0, bgY)); // clamp
                    // 计算背景色
                    scaleColor(r, g, b, bgY, bg); // 写进 bg
                } else { // 纯黑底
                    // 红
                    bg[0] = 0; // 0
                    // 绿
                    bg[1] = 0; // 0
                    // 蓝
                    bg[2] = 0; // 0
                }
                // 蒙版起点（每个字符 32 字节）
                const mOff = idx * CELL_W * CELL_H; // 字符序号 × 32
                // 该格子的起始像素列
                const baseX = cx * CELL_W; // 例如 7 列 → 28
                // 三通道差值，避免内层循环重复减法
                const dr = fg[0] - bg[0]; // 红差
                // 绿差
                const dg = fg[1] - bg[1]; // 绿差
                // 蓝差
                const db = fg[2] - bg[2]; // 蓝差
                // 格内 8 行
                for (let gy = 0; gy < CELL_H; gy++) { // 逐行
                    // 该像素行在 ImageData 中的起始下标（4 字节/像素）
                    let o = ((baseY + gy) * outW + baseX) * 4; // 行偏移 + 列偏移
                    // 对应蒙版行起点
                    const mRow = mOff + gy * CELL_W; // 每行 4 字节
                    // 格内 4 列
                    for (let gx = 0; gx < CELL_W; gx++) { // 逐列
                        // 蒙版 alpha
                        const a = MASKS[mRow + gx]; // 0~255
                        // 红：bg + (fg-bg)*a/255
                        data[o] = bg[0] + dr * a / 255; // Uint8ClampedArray 自动四舍五入+裁剪
                        // 绿
                        data[o + 1] = bg[1] + dg * a / 255; // 同上
                        // 蓝
                        data[o + 2] = bg[2] + db * a / 255; // 同上
                        // 不透明
                        data[o + 3] = 255; // alpha 固定 255
                        // 下一个像素
                        o += 4; // 每像素 4 字节
                    }
                }
            }
        }
        // 一次性贴到画布（比逐格 fillRect 快两个数量级）
        ctx.putImageData(img, 0, 0); // 绘制
        // 记录真实布局，供状态栏与导出使用
        state.gridCols = columns; // 列
        // 行
        state.gridRows = rows; // 行
        // 输出宽
        state.outW = outW; // 像素
        // 输出高
        state.outH = outH; // 像素
        // 更新状态栏
        updateStatusBar(); // 刷新显示
        // 有画面后隐藏空状态提示
        if (emptyEl) emptyEl.style.display = 'none'; // 隐藏
    }

    // ===================== 4. 与后端通信 =====================

    // 统一请求封装：自动解析 JSON、统一抛错
    async function api(path, options) { // 返回解析后的对象
        // 默认参数
        const opts = Object.assign({cache: 'no-store'}, options || {}); // 不缓存
        // 有 body 且是字符串时补 JSON 头
        if (opts.body && typeof opts.body === 'string' && !opts.headers) { // 我们的调用都是 JSON
            // 声明内容类型
            opts.headers = {'Content-Type': 'application/json; charset=utf-8'}; // 后端 readJson 需要
        }
        // 发请求
        const resp = await fetch(path, opts); // fetch 原生支持
        // 读文本（可能是 JSON 也可能是纯文本错误页）
        const text = await resp.text(); // 统一按文本读
        // 尝试解析 JSON
        let data = {}; // 默认空对象
        // 解析失败不抛，交给下面的错误判断
        try {
            data = text ? JSON.parse(text) : {};
        } catch (e) {
            data = {error: text};
        } // 保底
        // HTTP 非 2xx 或业务 ok:false 都算失败
        if (!resp.ok || data.ok === false) { // 失败
            // 抛出后端给的中文原因
            throw new Error(data.error || ('HTTP ' + resp.status)); // 统一错误
        }
        // 返回数据
        return data; // 成功
    }

    // 用后端状态刷新界面（打开/播放/暂停/停止之后都调用）
    function applyStatus(st) { // st 是 /api/status 的返回
        // 有媒体信息
        if (st.media) { // 已打开视频
            // 换片时更新音频源（同片不重设，否则会导致声音从头播放）
            if (state.mediaPath !== st.media.path) { // 路径变化
                // 记录新路径
                state.mediaPath = st.media.path; // 更新
                // 有音轨才把音频元素指向后端媒体流；没有音轨就清空，避免浏览器报“无法播放”的错
                if (st.media.hasAudio) { // 有声音
                    // 音频源指向后端媒体流；加时间戳强制刷新缓存
                    audio.src = '/api/media?ts=' + Date.now(); // Range 请求由浏览器自动发起
                } else { // 无音轨
                    // 去掉 src 并重新加载，彻底断开旧媒体
                    audio.removeAttribute('src'); // 清空
                    // 让浏览器释放旧资源
                    audio.load(); // 重置
                }
                // 清空已绘制序号，强制拉第一帧
                state.seq = -1; // 重置
            }
            // 记录时长
            state.duration = st.media.duration || 0; // 秒
            // 记录音轨
            state.hasAudio = !!st.media.hasAudio; // 布尔
            // 媒体信息文字
            mediaInfoEl.textContent = `${st.media.name}\n${st.media.width}×${st.media.height} · ${st.media.duration.toFixed(1)}s · ${st.media.hasAudio ? '含音轨' : '无音轨'}`; // 多行显示
            // 隐藏空状态
            emptyEl.style.display = 'none'; // 有画面
        }
        // 布局信息
        if (st.layout) { // 后端给了布局
            // 未渲染出帧时至少让状态栏显示正确的行数
            state.columns = st.layout.columns; // 列
            // 行数只在还没有真实网格时使用，避免覆盖已绘制信息
            if (!state.gridRows) state.gridRows = st.layout.rows; // 行
            // 未渲染时输出尺寸按后端布局
            if (!state.outW) state.outW = st.layout.outW; // 宽
            // 高
            if (!state.outH) state.outH = st.layout.outH; // 高
            // 同步滑块（后端可能夹过范围）
            colsEl.value = String(st.layout.columns); // 列数
            // 数值显示
            colsValEl.textContent = String(st.layout.columns); // 文本
            // 状态对象
            state.columns = st.layout.columns; // 记录
        }
        // 播放状态
        state.playing = !!st.playing; // 布尔
        // 按钮文字
        btnPlayEl.textContent = state.playing ? '暂停' : '播放'; // 切换
        // 位置
        if (typeof st.position === 'number') state.position = st.position; // 记录
        // 刷新状态栏
        updateStatusBar(); // 显示
    }

    // 轮询最新帧（核心播放循环）
    async function pollFrame() { // async
        // 已经停了就不再排下一轮
        if (!state.playing) return; // 退出
        // 记录本轮开始时间，用于计算下一次延时要减去的耗时
        const started = performance.now(); // 毫秒
        // 标记本轮是否成功拿到数据
        let gotFrame = false; // 默认没有
        // 请求可能失败（例如服务被关掉），失败时静默重试
        try { // 保护
            // 带 after 参数，后端没有新帧时返回 204，省流量
            const resp = await fetch('/api/frame?after=' + state.seq, {cache: 'no-store'}); // 请求
            // 有新帧
            if (resp.status === 200) { // 200 表示有新数据
                // 读取二进制网格
                const buf = new Uint8Array(await resp.arrayBuffer()); // rows*cols*3
                // 从响应头取网格尺寸（后端与前端图集必须配套）
                const cols = parseInt(resp.headers.get('X-Frame-Cols') || '0', 10); // 列
                // 行
                const rows = parseInt(resp.headers.get('X-Frame-Rows') || '0', 10); // 行
                // 帧序号
                const seq = parseInt(resp.headers.get('X-Frame-Seq') || '-1', 10); // 序号
                // 播放位置
                const pos = parseFloat(resp.headers.get('X-Position') || '0'); // 秒
                // 尺寸与数据长度必须匹配，否则说明协议不一致，跳过这一帧
                if (cols > 0 && rows > 0 && buf.length === cols * rows * 3) { // 校验
                    // 绘制
                    drawGrid(buf, cols, rows, state.fill); // 渲染到画布
                    // 记录序号，下一轮只取更新的帧
                    state.seq = seq; // 更新
                    // 记录位置
                    state.position = pos; // 更新
                    // 标记成功
                    gotFrame = true; // 有画面
                }
                // 后端已经停止（例如播放到结尾）
                if (resp.headers.get('X-Playing') === '0') { // 播放结束
                    // 更新状态
                    state.playing = false; // 停止轮询
                    // 按钮文字
                    btnPlayEl.textContent = '播放'; // 恢复
                    // 提示
                    setHint('播放结束'); // 状态文字
                }
            }
        } catch (e) { // 网络错误
            // 提示一次即可，下一轮继续尝试
            setHint('取帧失败：' + (e && e.message ? e.message : e)); // 中文
        }
        // 已经停止就不再排下一轮
        if (!state.playing) return; // 退出
        // 计算下一次间隔：目标 = 1000/fps，减去本轮耗时，至少 1ms
        const interval = Math.max(1, Math.round(1000 / Math.max(1, state.fps)) - (performance.now() - started)); // 毫秒
        // 用 setTimeout 而不是 setInterval：避免请求堆积（上一轮没回来不会再排）
        state.pollTimer = setTimeout(pollFrame, gotFrame ? interval : 120); // 没拿到帧时退避 120ms
    }

    // 启动轮询
    function startPolling() { // 无参
        // 清掉旧定时器，防止重复轮询
        if (state.pollTimer) clearTimeout(state.pollTimer); // 清理
        // 归零
        state.pollTimer = 0; // 重置
        // 立即开始
        pollFrame(); // 第一轮
    }

    // 停止轮询
    function stopPolling() { // 无参
        // 有定时器就清
        if (state.pollTimer) clearTimeout(state.pollTimer); // 清理
        // 归零
        state.pollTimer = 0; // 重置
    }

    // ===================== 5. 播放控制 =====================

    // 播放
    async function doPlay() { // async
        // 没有打开视频
        if (!state.mediaPath) { // 未打开
            // 提示
            setHint('请先打开视频文件'); // 中文
            // 退出
            return; // 结束
        }
        // 提示
        setHint('正在启动解码器…'); // 状态
        // 起始位置：默认从当前位置续播；但如果已经播到结尾（距离结尾 0.3 秒内），
        // 就从 0 秒重新开始，否则 ffmpeg -ss 到结尾会一帧都解不出来，用户会以为“播放没反应”
        let offset = state.position; // 默认续播位置
        // 播放到结尾判断（duration 为 0 表示时长未知，跳过）
        if (state.duration > 0 && offset >= state.duration - 0.3) offset = 0; // 从头播
        // 请求后端开始解码：从起始位置继续，列数/帧率/音量都用当前控件值
        try { // 保护
            // 发请求
            const st = await api('/api/play', {
                method: 'POST',
                body: JSON.stringify({offset, columns: state.columns, fps: state.fps, volume: state.volume})
            }); // 参数
            // 应用状态
            applyStatus(st); // 刷新界面
            // 后端会重新从 0 计数，前端序号也归零，保证能拿到第一帧
            state.seq = -1; // 重置
            // 记录真正的起点，音画同步要用它
            state.position = offset; // 更新
            // 标记播放
            state.playing = true; // 布尔
            // 按钮文字
            btnPlayEl.textContent = '暂停'; // 切换
            // 有音轨才播声音
            if (state.hasAudio) { // 有声音
                // 定位到同一时间点，保证音画同步
                try {
                    audio.currentTime = offset;
                } catch (e) { /* 元数据未加载时忽略 */
                } // 可能抛异常
                // 设置音量（0~1）
                audio.volume = Math.max(0, Math.min(1, state.volume / 100)); // 归一化
                // 播放（浏览器要求必须由用户手势触发，本函数正是按钮回调，满足要求）
                audio.play().catch(() => { /* 自动播放被拦截时忽略，画面照常 */
                }); // 失败忽略
            }
            // 开始轮询帧
            startPolling(); // 循环
            // 提示
            setHint('播放中…'); // 状态
        } catch (e) { // 失败
            // 提示原因
            setHint('播放失败：' + (e && e.message ? e.message : e)); // 中文
            // 恢复按钮
            state.playing = false; // 停止
            // 文字
            btnPlayEl.textContent = '播放'; // 恢复
        }
    }

    // 暂停
    async function doPause() { // async
        // 提示
        setHint('正在暂停…'); // 状态
        // 先停前端轮询，避免暂停后还闪一帧
        stopPolling(); // 停止
        // 标记非播放
        state.playing = false; // 布尔
        // 暂停声音
        audio.pause(); // 声音停
        // 通知后端暂停并取回精确位置
        try { // 保护
            // 请求
            const r = await api('/api/pause', {method: 'POST', body: '{}'}); // 暂停
            // 记录位置（后端按已解码帧数换算，比前端更准）
            state.position = r.position || 0; // 秒
            // 提示
            setHint(`已暂停于 ${state.position.toFixed(2)}s`); // 状态
        } catch (e) { // 失败
            // 提示
            setHint('暂停失败：' + (e && e.message ? e.message : e)); // 中文
        }
        // 按钮文字
        btnPlayEl.textContent = '播放'; // 恢复
    }

    // 停止
    async function doStop() { // async
        // 停轮询
        stopPolling(); // 停止
        // 标记非播放
        state.playing = false; // 布尔
        // 停声音并回到开头
        audio.pause(); // 停止
        // 回到 0 秒
        try {
            audio.currentTime = 0;
        } catch (e) { /* 忽略 */
        } // 容错
        // 通知后端
        try { // 保护
            // 请求
            const st = await api('/api/stop', {method: 'POST', body: '{}'}); // 停止
            // 应用状态
            applyStatus(st); // 刷新
        } catch (e) { // 失败
            // 提示
            setHint('停止失败：' + (e && e.message ? e.message : e)); // 中文
        }
        // 位置归零
        state.position = 0; // 记录
        // 按钮文字
        btnPlayEl.textContent = '播放'; // 恢复
        // 提示
        setHint('已停止'); // 状态
    }

    // 打开服务器本地路径
    async function openServerPath() { // async
        // 取输入值
        const p = serverPathEl.value.trim(); // 去掉空白
        // 空值提示
        if (!p) { // 没填
            // 提示
            setHint('请填写服务器本地视频的绝对路径'); // 中文
            // 退出
            return; // 结束
        }
        // 提示
        setHint('正在打开：' + p); // 状态
        // 请求后端
        try { // 保护
            // 打开
            const st = await api('/api/open', {method: 'POST', body: JSON.stringify({path: p})}); // 参数
            // 已在播放就先停掉，避免旧解码进程残留
            await doStop().catch(() => {
            }); // 忽略停止失败
            // 新片从头开始
            state.position = 0; // 归零
            // 应用状态
            applyStatus(st); // 刷新
            // 提示
            setHint('已打开：' + (st.media ? st.media.name : p)); // 状态
        } catch (e) { // 失败
            // 提示
            setHint('打开失败：' + (e && e.message ? e.message : e)); // 中文
        }
    }

    // 上传本地文件
    async function uploadFile(file) { // 参数 File 对象
        // 没有文件直接返回
        if (!file) return; // 防御
        // 提示
        setHint(`正在上传 ${file.name}（${(file.size / 1048576).toFixed(1)} MB）…`); // 状态
        // 先停止播放，避免旧视频继续解码
        await doStop().catch(() => {
        }); // 忽略错误
        // 构造表单
        const fd = new FormData(); // multipart
        // 字段名固定为 file，后端 parseMultipart 会取第一个文件
        fd.append('file', file, file.name); // 文件名一起发给后端
        // 上传
        try { // 保护
            // 发请求（不设 Content-Type，让浏览器自动带 boundary）
            const st = await api('/api/upload', {method: 'POST', body: fd, headers: undefined}); // 上传
            // 新片从头开始
            state.position = 0; // 归零
            // 应用状态
            applyStatus(st); // 刷新
            // 路径框也填上服务器路径，便于用户再导出/排查
            if (st.media) serverPathEl.value = st.media.path; // 自动填充
            // 提示
            setHint('上传完成：' + (st.media ? st.media.name : file.name)); // 状态
        } catch (e) { // 失败
            // 提示
            setHint('上传失败：' + (e && e.message ? e.message : e)); // 中文
        }
    }

    // ===================== 6. 导出 =====================

    // 保存当前画布为 PNG
    function savePng() { // 无参
        // 画布还没画过（宽高是初始值 1200×672 且没有帧）时提示
        if (!state.gridCols) { // 没有画面
            // 提示
            setHint('还没有字符画画面，请先播放或打开视频'); // 中文
            // 退出
            return; // 结束
        }
        // 转成 Blob（异步）
        canvas.toBlob((blob) => { // 回调
            // 失败保护
            if (!blob) { // 浏览器不支持
                // 提示
                setHint('导出 PNG 失败'); // 中文
                // 返回
                return; // 结束
            }
            // 生成下载用的临时 URL
            const url = URL.createObjectURL(blob); // blob URL
            // 创建隐藏的 a 标签
            const a = document.createElement('a'); // 临时元素
            // 文件名：列×行 + 时间戳，避免同名覆盖（浏览器会自动加序号）
            a.download = `xu-ascii-${state.gridCols}x${state.gridRows}-${Date.now()}.png`; // 下载名
            // 指向 blob
            a.href = url; // 地址
            // 触发下载
            a.click(); // 点击
            // 释放 URL（延迟一点，确保下载已开始）
            setTimeout(() => URL.revokeObjectURL(url), 3000); // 3 秒后回收
            // 提示
            setHint('已保存当前字符画 PNG'); // 状态
        }, 'image/png'); // 指定格式
    }

    // 更新导出进度界面
    function showProgress(text, percent) { // 参数：文字、百分比
        // 显示进度区
        progressEl.style.display = 'flex'; // 块级布局
        // 更新文字
        progressTextEl.textContent = text; // 中文状态
        // 更新进度条
        barFillEl.style.width = Math.max(0, Math.min(100, percent || 0)) + '%'; // 0~100
    }

    // 轮询导出进度
    async function pollJob() { // async
        // 没有任务就退出
        if (!state.jobId) return; // 防御
        // 请求进度
        try { // 保护
            // 查询
            const st = await api('/api/export/status?id=' + encodeURIComponent(state.jobId)); // 任务号
            // 更新界面
            showProgress(st.message + (st.expected ? `（${st.frames}/${st.expected} 帧）` : ''), st.percent); // 文字 + 百分比
            // 还在跑
            if (st.state === 'running') { // 继续轮询
                // 500ms 后再查，避免刷太频繁
                state.jobTimer = setTimeout(pollJob, 500); // 定时
                // 返回
                return; // 结束本轮
            }
            // 非运行态：清任务 ID（不再轮询）
            state.jobId = ''; // 清空
            // 完成
            if (st.state === 'done') { // 成功
                // 显示下载链接
                dlLinkEl.hidden = false; // 显示
                // 设置地址
                dlLinkEl.href = st.result.url; // 下载 URL
                // 设置下载属性，点击直接保存
                dlLinkEl.setAttribute('download', st.result.name); // 文件名
                // 链接文字
                dlLinkEl.textContent = '下载：' + st.result.name; // 提示
                // 提示编码器与实际帧数
                setHint(`导出完成：${st.result.name}（${st.result.encoder}，${st.result.frames} 帧）`); // 状态
                // 刷新输出目录列表（虽然页面上没展示，但便于后续扩展）
                refreshOutputs(); // 可选
            } else if (st.state === 'cancelled') { // 取消
                // 提示
                setHint('已取消导出（临时文件已删除）'); // 中文
            } else { // 失败
                // 提示完整原因（可能是“导出中断”或“时长异常”）
                setHint('导出失败：' + (st.error || '未知原因')); // 中文
            }
        } catch (e) { // 请求失败（服务被关）
            // 提示
            setHint('查询导出进度失败：' + (e && e.message ? e.message : e)); // 中文
        }
    }

    // 刷新输出目录列表（把最近结果打印到控制台，方便排查）
    async function refreshOutputs() { // async
        // 失败不影响主流程
        try { // 保护
            // 请求
            const st = await api('/api/outputs'); // 列表
            // 打印到控制台（页面上不展示，避免界面变复杂）
            console.log('[徐某 ASCII] 输出目录：', st.dir, st.files.map((f) => f.name)); // 调试信息
        } catch (e) { // 忽略
            // 忽略
        }
    }

    // 导出视频
    async function exportVideo() { // async
        // 没打开视频
        if (!state.mediaPath) { // 未打开
            // 提示
            setHint('请先打开视频文件'); // 中文
            // 退出
            return; // 结束
        }
        // 禁用按钮，避免重复提交（后端虽然支持并发，但单用户没必要）
        btnVideoEl.disabled = true; // 禁用
        // 隐藏上一次的下载链接
        dlLinkEl.hidden = true; // 隐藏
        // 显示进度
        showProgress('正在提交导出任务…', 0); // 0%
        // 提示
        setHint('正在导出字符视频…'); // 状态
        // 提交任务
        try { // 保护
            // 请求：参数取当前控件值，编码器自动实测（GPU 优先，CPU 兜底）
            const r = await api('/api/export', {
                method: 'POST', body: JSON.stringify({
                    columns: state.columns, // 列数
                    fps: state.fps, // 帧率
                    fillBackground: state.fill, // 背景填充
                    hevc: false, // 默认 H.264（兼容性最好）
                    quality: 1, // 默认中档质量
                    encoderPreference: 'auto', // 自动实测硬件编码器
                    matroska: false, // 默认 MP4
                    includeAudio: true, // 保留音频（后端会自动判断源是否有音轨）
                })
            }); // 结束
            // 记录任务号
            state.jobId = r.id; // 轮询用
            // 开始轮询
            pollJob(); // 第一次查询
        } catch (e) { // 提交失败
            // 提示
            setHint('导出失败：' + (e && e.message ? e.message : e)); // 中文
            // 恢复按钮
            btnVideoEl.disabled = false; // 启用
            // 隐藏进度
            progressEl.style.display = 'none'; // 隐藏
        }
    }

    // 取消导出
    async function cancelExport() { // async
        // 没有任务
        if (!state.jobId) { // 无任务
            // 提示
            setHint('当前没有正在进行的导出'); // 中文
            // 退出
            return; // 结束
        }
        // 提示
        setHint('正在取消导出…'); // 状态
        // 请求后端（后端会杀子进程并删除临时文件）
        try { // 保护
            // 取消
            await api('/api/export/cancel', {method: 'POST', body: JSON.stringify({id: state.jobId})}); // 参数
        } catch (e) { // 失败
            // 提示
            setHint('取消失败：' + (e && e.message ? e.message : e)); // 中文
        }
    }

    // 导出 TXT
    async function exportTxt() { // async
        // 没打开视频
        if (!state.mediaPath) { // 未打开
            // 提示
            setHint('请先打开视频文件'); // 中文
            // 退出
            return; // 结束
        }
        // 提示
        setHint('正在生成 TXT 字符画…'); // 状态
        // 请求
        try { // 保护
            // 导出
            const r = await api('/api/export-txt', {method: 'POST', body: JSON.stringify({columns: state.columns})}); // 参数
            // 用隐藏 a 标签触发下载（后端已把文件写进 output/）
            const a = document.createElement('a'); // 临时元素
            // 指向下载接口
            a.href = r.url; // 地址
            // 指定文件名
            a.download = r.name; // 文件名
            // 触发
            a.click(); // 点击
            // 提示
            setHint(`已导出 TXT：${r.name}（${r.columns}×${r.rows}）`); // 状态
        } catch (e) { // 失败
            // 提示
            setHint('导出 TXT 失败：' + (e && e.message ? e.message : e)); // 中文
        }
    }

    // ===================== 7. 事件绑定 =====================

    // 打开文件按钮：触发隐藏的 file input
    document.getElementById('btnOpen').addEventListener('click', () => { // 点击
        // 触发选择框
        fileInputEl.click(); // 交给浏览器
    });

    // 文件选择后上传
    fileInputEl.addEventListener('change', () => { // 选择完成
        // 取第一个文件
        const file = fileInputEl.files && fileInputEl.files[0]; // File
        // 上传
        uploadFile(file); // 异步
        // 清空 value，保证同一个文件可以再次选择（浏览器不会触发 change）
        fileInputEl.value = ''; // 重置
    });

    // 打开服务器路径
    document.getElementById('btnOpenPath').addEventListener('click', () => { // 点击
        // 调用打开逻辑
        openServerPath(); // 异步
    });

    // 路径框回车等价于点“打开”
    serverPathEl.addEventListener('keydown', (e) => { // 键盘事件
        // 回车键
        if (e.key === 'Enter') { // 判定
            // 阻止默认（表单提交/换行）
            e.preventDefault(); // 阻止
            // 打开
            openServerPath(); // 异步
        }
    });

    // 播放/暂停按钮
    btnPlayEl.addEventListener('click', () => { // 点击
        // 根据当前状态决定动作
        if (state.playing) doPause(); else doPlay(); // 切换
    });

    // 停止按钮
    document.getElementById('btnStop').addEventListener('click', () => { // 点击
        // 停止
        doStop(); // 异步
    });

    // 保存 PNG
    btnPngEl.addEventListener('click', () => { // 点击
        // 导出
        savePng(); // 同步
    });

    // 导出视频
    btnVideoEl.addEventListener('click', () => { // 点击
        // 导出
        exportVideo(); // 异步
    });

    // 导出 TXT
    btnTxtEl.addEventListener('click', () => { // 点击
        // 导出
        exportTxt(); // 异步
    });

    // 取消导出
    btnCancelEl.addEventListener('click', () => { // 点击
        // 取消
        cancelExport(); // 异步
    });

    // 列数滑块
    colsEl.addEventListener('input', () => { // 拖动中
        // 取整数
        const v = parseInt(colsEl.value, 10); // 10~800
        // 记录
        state.columns = v; // 状态
        // 更新显示
        colsValEl.textContent = String(v); // 文本
        // 播放中改列数需要重启解码（网格尺寸变了），这里做防抖
        if (state.playing) { // 正在播放
            // 清掉上一次延时，避免拖动过程中反复重启
            if (state.restartTimer) clearTimeout(state.restartTimer); // 清理
            // 300ms 没有新拖动才真正重启
            state.restartTimer = setTimeout(async () => { // 定时器
                // 记录当前进度位置（暂停会保留最后一帧）
                const pos = state.position; // 秒
                // 重启：后端会先停旧进程
                try { // 保护
                    // 重新播放
                    const st = await api('/api/play', {
                        method: 'POST',
                        body: JSON.stringify({
                            offset: pos,
                            columns: state.columns,
                            fps: state.fps,
                            volume: state.volume
                        })
                    }); // 参数
                    // 应用状态
                    applyStatus(st); // 刷新
                    // 序号归零，拿新网格的第一帧
                    state.seq = -1; // 重置
                } catch (e) { // 失败
                    // 提示
                    setHint('切换列数失败：' + (e && e.message ? e.message : e)); // 中文
                }
            }, 300); // 300ms 防抖
        }
    });

    // 帧率滑块
    fpsEl.addEventListener('input', () => { // 拖动中
        // 取整数
        const v = parseInt(fpsEl.value, 10); // 1~60
        // 记录
        state.fps = v; // 状态
        // 更新显示
        fpsValEl.textContent = String(v); // 文本
        // 轮询间隔会自动跟随 state.fps，下一轮生效，无需重启解码
    });

    // 音量滑块
    volEl.addEventListener('input', () => { // 拖动中
        // 取整数
        const v = parseInt(volEl.value, 10); // 0~100
        // 记录
        state.volume = v; // 状态
        // 更新显示
        volValEl.textContent = String(v); // 文本
        // 实时调整音频音量（0~1）
        audio.volume = Math.max(0, Math.min(1, v / 100)); // 归一化
    });

    // 背景填充开关
    fillEl.addEventListener('change', () => { // 状态变化
        // 记录
        state.fill = !!fillEl.checked; // 布尔
        // 提示（下一帧生效；暂停时可点播放再暂停看效果）
        setHint(state.fill ? '已开启背景颜色填充（下一帧生效）' : '已关闭背景填充，改为纯黑底（下一帧生效）'); // 状态
    });

    // 拖拽进入舞台
    stageEl.addEventListener('dragover', (e) => { // 拖拽悬停
        // 阻止浏览器默认的“打开文件”行为
        e.preventDefault(); // 必须阻止，否则松手会跳转
        // 加高亮类
        stageEl.classList.add('dragging'); // 显示遮罩
    });

    // 拖拽离开
    stageEl.addEventListener('dragleave', () => { // 离开
        // 去掉高亮
        stageEl.classList.remove('dragging'); // 隐藏遮罩
    });

    // 拖拽放下
    stageEl.addEventListener('drop', (e) => { // 松手
        // 阻止默认行为
        e.preventDefault(); // 阻止跳转
        // 去掉高亮
        stageEl.classList.remove('dragging'); // 隐藏遮罩
        // 取第一个文件
        const file = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0]; // File
        // 有文件才上传
        if (file) uploadFile(file); // 异步
    });

    // 键盘快捷键：空格 播放/暂停，Ctrl+O 打开文件，Ctrl+S 保存 PNG，Ctrl+T 导出 TXT
    window.addEventListener('keydown', (e) => { // 全局按键
        // 正在输入框打字时不触发快捷键
        const tag = (e.target && e.target.tagName) || ''; // INPUT/TEXTAREA
        // 是输入类元素就跳过（除了 range/checkbox 这类滑块，它们不接收文本）
        if (tag === 'INPUT' && e.target.type !== 'range' && e.target.type !== 'checkbox') return; // 跳过
        // 空格：播放/暂停
        if (e.code === 'Space' && !e.ctrlKey) { // 空格
            // 阻止页面滚动
            e.preventDefault(); // 阻止
            // 切换
            if (state.playing) doPause(); else doPlay(); // 动作
            // 结束
            return; // 返回
        }
        // Ctrl+O 打开文件
        if (e.ctrlKey && (e.key === 'o' || e.key === 'O')) { // 打开
            // 阻止浏览器默认的“打开文件”对话框
            e.preventDefault(); // 阻止
            // 触发我们的选择框
            fileInputEl.click(); // 选择
            // 结束
            return; // 返回
        }
        // Ctrl+S 保存 PNG
        if (e.ctrlKey && (e.key === 's' || e.key === 'S')) { // 保存
            // 阻止浏览器“保存网页”
            e.preventDefault(); // 阻止
            // 保存
            savePng(); // 导出
            // 结束
            return; // 返回
        }
        // Ctrl+T 导出 TXT
        if (e.ctrlKey && (e.key === 't' || e.key === 'T')) { // 文本
            // 阻止浏览器“新标签页”（Windows 上 Ctrl+T 会被浏览器接管，尽力而为）
            e.preventDefault(); // 阻止
            // 导出
            exportTxt(); // 异步
            // 结束
            return; // 返回
        }
    });

    // ===================== 8. 初始化 =====================

    // 页面加载完成后拉取后端状态（可能是重启页面时后端还开着某部视频）
    async function init() { // async
        // 读取版本说明
        try { // 保护
            // 请求
            const about = await api('/api/about'); // 版本信息
            // 填充版本块（保留标题，替换正文）
            versionEl.innerHTML = '<b>版本说明</b>'; // 标题
            // 正文用 textContent 写入，避免 HTML 注入
            const p = document.createElement('p'); // 段落
            // 文字内容
            p.textContent = about.detail; // 后端返回的中文说明
            // 追加
            versionEl.appendChild(p); // 加到块里
            // 标题栏徽标也带上版本名
            document.getElementById('badge').textContent = 'Node.js 网页版 · 0.0.0.0:17321'; // 保持端口提示
        } catch (e) { // 失败
            // 保留加载提示
            versionEl.innerHTML = '<b>版本说明</b><p>无法读取版本信息（服务未启动？）</p>'; // 提示
        }
        // 同步状态
        try { // 保护
            // 请求
            const st = await api('/api/status'); // 状态
            // 应用
            applyStatus(st); // 刷新界面
            // 后端仍在播放（例如刷新页面、或另一个标签页发起的播放）：自动恢复取帧轮询，
            // 否则页面会停在一张旧画面上，用户以为“画面卡住了”
            if (st.playing) { // 正在播放
                // 标记前端也在播放
                state.playing = true; // 布尔
                // 按钮文字切成“暂停”
                btnPlayEl.textContent = '暂停'; // 切换
                // 把已绘制序号设为“当前帧前一帧”，保证第一次轮询一定能拿到画面
                state.seq = st.seq > 0 ? st.seq - 1 : -1; // 强制取帧
                // 开始轮询
                startPolling(); // 循环
                // 状态提示：让用户知道当前是“恢复播放”，而不是界面卡在旧画面
                setHint('播放中…'); // 状态文字
                // 尝试续播原声（可能被浏览器自动播放策略拦截，失败不影响画面）
                if (state.hasAudio) { // 有音轨
                    // 定位到后端记录的播放位置
                    try {
                        audio.currentTime = st.position || 0;
                    } catch (e) { /* 元数据未加载 */
                    } // 容错
                    // 播放
                    audio.play().catch(() => { /* 被拦截就静音播放画面 */
                    }); // 忽略
                }
            }
            // 未打开媒体时显示空状态
            if (!st.media) { // 无媒体
                // 显示提示
                emptyEl.style.display = 'flex'; // 提示层
                // 状态栏提示
                setHint('就绪：请打开视频文件'); // 中文
            }
        } catch (e) { // 失败
            // 提示
            setHint('无法连接后端服务：' + (e && e.message ? e.message : e)); // 中文
        }
        // 初始化音量
        audio.volume = Math.max(0, Math.min(1, state.volume / 100)); // 0.5
        // 初始化状态栏
        updateStatusBar(); // 显示默认格式
    }

    // 执行初始化
    init(); // 页面脚本在 body 末尾，DOM 已就绪
})(); // IIFE 结束
