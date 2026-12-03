/**
 * 徐某 ASCII 字符视频播放器 —— 网页版（Node.js + Vue3）全局配置
 *
 * 这个文件集中放"到处都要用"的常量：端口、目录、字符格尺寸、列/帧率范围、
 * 白名单根目录、可接受的媒体扩展名等。
 *
 * 为什么单独一个文件：路由层、ffmpeg 层、渲染层都要读这些值，
 * 集中一处可以避免"某处改了范围、另一处没改"导致的不一致；
 * 同时所有目录都在启动时创建，避免运行时因为目录不存在而报错。
 */
'use strict';

// Node 原生 path 模块：跨平台拼路径，避免手写 '\' 在 Linux 上出错。
const path = require('path');
// Node 原生 fs 模块：启动时创建目录、判断目录是否存在。
const fs = require('fs');

// ---------------------------------------------------------------------------
// 1. 网络与服务参数
// ---------------------------------------------------------------------------

// 监听地址固定 0.0.0.0：同一局域网内的手机/其它电脑也能访问本机服务。
const HOST = '0.0.0.0';
// 监听端口固定 17322（SPEC 指定的"不常用端口"，避免和常见 80/8080 冲突）。
const PORT = Number(process.env.XU_PORT || 17322);

// ---------------------------------------------------------------------------
// 2. 目录结构（全部由本文件计算的绝对路径，禁止外部传入相对路径）
// ---------------------------------------------------------------------------

// 版本根目录：本文件在 node-web-vue/src/server/，向上两级就是 node-web-vue/。
const PACKAGE_ROOT = path.resolve(__dirname, '..', '..');
// 仓库根目录：node-web-vue/ 的上一级，用来找 shared/ffmpeg 与测试素材。
const REPO_ROOT = path.resolve(PACKAGE_ROOT, '..');
// 前端源码目录：Vue3 页面、样式、图集、vendor/vue.global.prod.js 都在这里。
const WEB_SOURCE_DIR = path.join(__dirname, '..', 'web');
// 前端构建产物目录：build.ps1 会把 web/ 整体复制到这里，服务优先从这里读静态文件。
const PUBLIC_DIR = path.join(__dirname, '..', 'public');
// 导出视频的固定输出目录（SPEC 要求输出目录固定在项目内，便于权限收口）。
const OUTPUT_DIR = path.join(PACKAGE_ROOT, 'output');
// 用户通过网页上传的视频落地目录（上传后即进入白名单，可探测/播放/导出）。
const UPLOAD_DIR = path.join(PACKAGE_ROOT, 'uploads');
// 项目自带媒体目录：把常用素材放这里，无需上传即可打开。
const MEDIA_DIR = path.join(PACKAGE_ROOT, 'media');

// 服务启动前确保这些目录存在：recursive=true 表示父目录不存在时一起创建，
// 已存在时不会报错，是幂等操作，重启多少次都安全。
[OUTPUT_DIR, UPLOAD_DIR, MEDIA_DIR].forEach(function ensureDir(dir) {
    // mkdirSync 的 recursive 选项等价于 `mkdir -p`。
    fs.mkdirSync(dir, {recursive: true});
});

// ---------------------------------------------------------------------------
// 3. 字符画渲染参数（必须与 python-tk / qt-cpp 等版本逐字一致）
// ---------------------------------------------------------------------------

// 字符格宽度：4 像素。图集是按 4×8 生成的，改这里会让图集对不上，所以写死。
const CELL_W = 4;
// 字符格高度：8 像素。
const CELL_H = 8;
// 列数下限：原版滑块最小值 10。
const MIN_COLUMNS = 10;
// 列数上限：原版滑块最大值 800，再大渲染时间和内存都会失控。
const MAX_COLUMNS = 800;
// 列数默认值：原版默认 300 列。
const DEFAULT_COLUMNS = 300;
// 帧率下限：1 fps（每秒 1 帧，最慢）。
const MIN_FPS = 1;
// 帧率上限：60 fps，和原版一致。
const MAX_FPS = 60;
// 帧率默认值：24 fps，和原版一致。
const DEFAULT_FPS = 24;
// 音量默认值：50（0~100），和原版一致。
const DEFAULT_VOLUME = 50;

// ---------------------------------------------------------------------------
// 4. 白名单：只允许访问这些目录下面的文件，杜绝路径穿越读系统文件
// ---------------------------------------------------------------------------

// 测试素材目录（仓库里的"测试视频图片"，验证报告里要探测这段视频）。
const SAMPLE_DIR = path.join(REPO_ROOT, '测试视频图片');

// 基础白名单：上传目录、媒体目录、输出目录、测试素材目录。
const BASE_WHITELIST = [UPLOAD_DIR, MEDIA_DIR, OUTPUT_DIR, SAMPLE_DIR];

// 允许通过环境变量追加白名单目录（多个目录用系统路径分隔符 ';' 或 ':' 隔开），
// 方便使用者把自己的素材盘加进来，同时又不放开任意路径。
const EXTRA_WHITELIST = String(process.env.XU_MEDIA_DIRS || '')
    .split(path.delimiter)                                   // 按平台分隔符切开
    .map(function trim(s) {
        return s.trim();
    })              // 去掉首尾空格
    .filter(function nonEmpty(s) {
        return s.length > 0;
    })   // 丢掉空串
    .map(function resolve(p) {
        return path.resolve(p);
    });    // 统一成绝对路径

// 最终白名单：基础目录 + 环境变量追加目录，全部经过 resolve 规范化。
const WHITELIST_ROOTS = BASE_WHITELIST.concat(EXTRA_WHITELIST);

// ---------------------------------------------------------------------------
// 5. 媒体扩展名白名单（同时用于上传校验与"打开文件"筛选）
// ---------------------------------------------------------------------------

// 视频扩展名：与原版支持范围一致（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）。
const VIDEO_EXTENSIONS = ['.mp4', '.avi', '.mkv', '.mov', '.wmv', '.flv', '.webm', '.m4v', '.mpg', '.mpeg', '.ts', '.3gp'];
// 图片扩展名：原版可以打开静态图并转字符画（本网页版在浏览器侧渲染）。
const IMAGE_EXTENSIONS = ['.bmp', '.png', '.jpg', '.jpeg', '.gif', '.webp'];
// 合并成一个集合，判断"是不是媒体文件"时统一用它。
const MEDIA_EXTENSIONS = VIDEO_EXTENSIONS.concat(IMAGE_EXTENSIONS);

// ---------------------------------------------------------------------------
// 6. 版本信息（标题、关于、状态栏署名统一从这里取，改一处全局生效）
// ---------------------------------------------------------------------------

// 应用全名：网页 <title> 与页面顶部标题都用它。
const APP_NAME = '徐某 ASCII 字符视频播放器';
// 版本名：与原版风格保持一致，标注本版技术栈。
const STYLE_NAME = 'V6 字符视频·网页版 Node+Vue3·视频/TXT导出';
// 版本说明：关于面板展示的详细能力描述（换行用 \n，前端用 white-space: pre-line 展示）。
const STYLE_DETAIL = [
    '播放：后端调用本机 ffmpeg 解码视频，逐格推流给浏览器，前端用内嵌图集逐格绘制彩色字符画；声音由浏览器音频通道按原视频输出。',
    '帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。',
    '显示：字符图像按原比例等比最大填充；列数 10~800（默认 300），字符格固定 4×8 像素，画面比例始终不变。',
    '导出视频：后端 ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频与背景填充。',
    '导出文本：可把当前画面导出为 TXT 字符画；保存 PNG 直接在浏览器里生成，无需后端参与。',
    '长视频修复：音频先补静音（-af apad）再 -shortest，让视频长度决定收尾；逐帧计数 + 时长双重校验，不足即判定"导出中断"并删除临时文件，同名导出自动追加 _1/_2，绝不覆盖旧文件。',
].join('\n');
// 项目署名：状态栏与关于面板必须出现"徐某"。
const AUTHOR = '徐某';

// ---------------------------------------------------------------------------
// 7. 其它运行参数
// ---------------------------------------------------------------------------

// 单次上传上限：2 GB（54MB 的测试视频足够，超大文件建议直接放 media/ 目录）。
const MAX_UPLOAD_BYTES = 2 * 1024 * 1024 * 1024;
// JSON 请求体上限：1 MB（导出参数很小，不需要更大）。
const MAX_JSON_BYTES = 1 * 1024 * 1024;
// 导出进度保留的最近任务数：超过就丢掉最老的，避免长时间运行内存膨胀。
const MAX_JOBS = 50;
// 帧数/时长校验容差：实际帧数不足"期望帧数 × 0.98"即判定导出中断（SPEC 强制值）。
const FRAME_TOLERANCE = 0.98;
// 导出产物时长与期望时长的容差：1.5%（SPEC 强制值）。
const DURATION_TOLERANCE = 0.015;

// 统一导出，供其它模块 require 使用。
module.exports = {
    HOST,
    PORT,
    PACKAGE_ROOT,
    REPO_ROOT,
    WEB_SOURCE_DIR,
    PUBLIC_DIR,
    OUTPUT_DIR,
    UPLOAD_DIR,
    MEDIA_DIR,
    SAMPLE_DIR,
    WHITELIST_ROOTS,
    CELL_W,
    CELL_H,
    MIN_COLUMNS,
    MAX_COLUMNS,
    DEFAULT_COLUMNS,
    MIN_FPS,
    MAX_FPS,
    DEFAULT_FPS,
    DEFAULT_VOLUME,
    VIDEO_EXTENSIONS,
    IMAGE_EXTENSIONS,
    MEDIA_EXTENSIONS,
    APP_NAME,
    STYLE_NAME,
    STYLE_DETAIL,
    AUTHOR,
    MAX_UPLOAD_BYTES,
    MAX_JSON_BYTES,
    MAX_JOBS,
    FRAME_TOLERANCE,
    DURATION_TOLERANCE,
};
