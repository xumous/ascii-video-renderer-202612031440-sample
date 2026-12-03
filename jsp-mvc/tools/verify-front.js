// 徐某 ASCII 前端引擎自检脚本（Node 环境，仅用于开发验证，不参与部署）。
//
// 目的：在没有浏览器的环境下验证 webapp/js/xu-ascii.js 的图集解码、逐格渲染、
// 文本导出逻辑能跑通，并检查“暗部→淡字符 / 亮部→浓字符”的分级是否正确。
//
// 用法（在 jsp-mvc 目录下）：
//   curl.exe -s -o build\atlas.js http://127.0.0.1:17324/atlas.js
//   node tools\verify-front.js build\atlas.js

// fs 读文件，vm 在沙箱里执行浏览器脚本（避免污染当前进程）。
const fs = require('fs');
const vm = require('vm');

// 参数 1：/atlas.js 的本地副本路径。
const atlasFile = process.argv[2] || 'build/atlas.js';

// 构造一个最小 window 沙箱：提供 atob（Node 18+ 自带全局 atob）。
const sandbox = {
    atob: (s) => Buffer.from(s, 'base64').toString('binary'),
    console,
    Math,
};
// 让脚本里的 window 指向沙箱自身。
sandbox.window = sandbox;

// 建立上下文并执行 atlas.js（它会执行 window.XU_ATLAS = {...}）。
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(atlasFile, 'utf8'), sandbox);
console.log('图集 base64 长度 =', sandbox.XU_ATLAS.base64.length);

// 执行前端渲染引擎。
vm.runInContext(fs.readFileSync('webapp/js/xu-ascii.js', 'utf8'), sandbox);

// 初始化：解码图集并校验长度。
const ok = sandbox.XuAscii.init();
console.log('init =', ok, ' 字符顺序长度 =', sandbox.XuAscii.order().length);
console.log('字符顺序前 20 个 =', JSON.stringify(sandbox.XuAscii.order().slice(0, 20)));
console.log('字符顺序后 10 个 =', JSON.stringify(sandbox.XuAscii.order().slice(-10)));

// 构造 40×24 测试网格：左半深灰(40)、右半浅白(230)。
const cols = 40, rows = 24;
const grid = new Uint8ClampedArray(cols * rows * 4);
for (let y = 0; y < rows; y++) {
    for (let x = 0; x < cols; x++) {
        const i = (y * cols + x) * 4;
        const v = x < cols / 2 ? 40 : 230;
        grid[i] = v;
        grid[i + 1] = v;
        grid[i + 2] = v;
        grid[i + 3] = 255;
    }
}

// 输出像素数组：宽 = cols*4，高 = rows*8，每像素 RGBA 四字节。
const A = sandbox.XuAscii;
const out = new Uint8ClampedArray(cols * 4 * rows * 8 * 4);
A.renderGrid(grid, cols, rows, true, out);

// 统计非黑像素与总体亮度。
let nonZero = 0, sum = 0;
for (let i = 0; i < out.length; i += 4) {
    if (out[i] > 0) nonZero++;
    sum += out[i];
}
const total = out.length / 4;
console.log('输出像素数 =', total, ' 非黑像素 =', nonZero, ' 平均亮度 =', (sum / total).toFixed(2));

// 分别统计左右两半的亮度，验证字符粗细与亮度的对应关系。
const w = cols * 4;
let left = 0, right = 0;
for (let y = 0; y < rows * 8; y++) {
    for (let x = 0; x < w; x++) {
        const v = out[(y * w + x) * 4];
        if (x < w / 2) left += v; else right += v;
    }
}
const half = (w * rows * 8) / 2;
console.log('左半平均 =', (left / half).toFixed(2), ' 右半平均 =', (right / half).toFixed(2));

// 文本模式：验证行数与每行字符数。
const txt = A.textArt(grid, cols, rows);
const lines = txt.trimEnd().split('\n');
console.log('TXT 行数 =', lines.length, ' 首行长度 =', lines[0].length);
console.log('首行前 40 字符 =', JSON.stringify(lines[0].slice(0, 40)));
console.log('末行前 40 字符 =', JSON.stringify(lines[rows - 1].slice(0, 40)));
console.log('自检完成');
