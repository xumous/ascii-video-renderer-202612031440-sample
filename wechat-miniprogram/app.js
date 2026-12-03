'use strict'; // 严格模式：小程序 ES6 编译后仍是严格模式语义，能提前暴露隐式全局变量等错误

/**
 * 徐某 ASCII 字符视频播放/导出器 · 微信小程序版 —— 全局入口
 *
 * 为什么需要 globalData：
 *   小程序没有全局变量作用域（模块是各自独立的），而“导出服务地址”这类配置
 *   要在页面之间共享、并且要能被用户修改后持久化，所以统一放在 App 上，
 *   再用 wx.setStorageSync 落盘，下次启动自动恢复。
 *
 * 架构说明（详见 README）：
 *   小程序端（本工程）     ：选片、<video> 放原声、Canvas 逐格绘制字符画、保存 PNG/TXT
 *   局域网导出服务（server/）：ffmpeg 抓帧、导出 H.264/HEVC 字符视频（小程序里没有 ffmpeg）
 */
App({ // 注册小程序实例
    globalData: { // 全局共享数据
        // 导出服务地址：开发者工具里连本机用 127.0.0.1；真机必须换成电脑的局域网 IP
        baseUrl: 'http://127.0.0.1:17326',
        // 版本号：状态栏与“关于”里展示
        version: '1.0.0',
        // 作者署名（SPEC 第 8 条要求各版本体现“徐某”）
        author: '徐某',
        // 字符格固定 4×8 像素，所有版本一致
        cellW: 4,
        cellH: 8,
    },

    /**
     * 生命周期：小程序启动时执行一次。
     * 这里只做两件事：读出上次保存的服务地址、打印一行启动日志（方便真机调试看 Console）。
     */
    onLaunch() { // 启动钩子
        // 读取本地缓存里的服务地址（用户上次在“导出服务”输入框里保存的）
        const saved = wx.getStorageSync('xu_base_url'); // 没有则返回空串
        // 有缓存就覆盖默认值：这样真机不用每次重新输入 IP
        if (saved) this.globalData.baseUrl = saved; // 覆盖
        // 打印启动信息：包含服务地址，便于排查“为什么连不上”
        console.log('[徐某] 小程序启动，导出服务地址：' + this.globalData.baseUrl); // 控制台可见
    },

    /**
     * 全局错误钩子：任何未捕获的 JS 异常都会到这里，
     * 只打日志不弹窗，避免录制/导出中被打断。
     */
    onError(err) { // err 是错误信息字符串或对象
        console.error('[徐某] 未捕获错误：', err); // 输出到 Console 面板
    },

    /**
     * 页面不存在时的兜底：直接提示，避免白屏。
     */
    onPageNotFound(res) { // res.path 是找不到的路径
        console.warn('[徐某] 页面不存在：' + res.path); // 日志
        wx.reLaunch({url: '/pages/index/index'}); // 回首页
    },
});
