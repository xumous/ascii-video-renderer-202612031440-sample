package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.AtlasData;
import com.xumou.xuascii.XuMouAtlas;
import com.xumou.xuascii.XuMouAsciiEngine;
import com.xumou.xuascii.Json;

/**
 * 图集接口：{@code GET /atlas.js}，把内嵌图集以 JavaScript 形式发给浏览器。
 *
 * <p>前端 Canvas 要“逐格绘制”就必须拿到同一份图集（95×32 字节蒙版 + 95 字符顺序 +
 * 256 字节查找表）。这里直接把 Java 常量里的 base64 转成 JS 变量，保证
 * 浏览器与 Java/Python/Qt/C# 用的是同一份数据。</p>
 *
 * <p>输出内容（示例）：</p>
 * <pre>
 * window.XU_ATLAS = {cellW:4, cellH:8, glyphs:95, order:" `.'-_:~...", base64:"AAAA..."};
 * </pre>
 *
 * <p>署名：徐某。</p>
 */
public class AtlasServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：输出 JS。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // JS 的内容类型必须是 application/javascript，否则浏览器可能当文本处理。
        resp.setContentType("application/javascript; charset=UTF-8");
        // 图集是固定数据，允许浏览器缓存 1 天，减少重复下载 3.4KB。
        resp.setHeader("Cache-Control", "public, max-age=86400");
        // 取图集单例（解码一次，之后复用）。
        XuMouAtlas atlas = XuMouAtlas.get();
        // 手工拼 JS：用 Json.quote 保证 base64 与字符顺序被正确转义。
        StringBuilder js = new StringBuilder();
        // 头部注释，方便开发者打开 js 时看到来源。
        js.append("/* 徐某 ASCII 图集（由 /atlas.js 动态输出，数据源 AtlasData.BASE64） */\n");
        // 开始赋值。
        js.append("window.XU_ATLAS = {");
        // 字符格宽。
        js.append("cellW:").append(XuMouAsciiEngine.CELL_W).append(',');
        // 字符格高。
        js.append("cellH:").append(XuMouAsciiEngine.CELL_H).append(',');
        // 字符个数。
        js.append("glyphs:").append(XuMouAtlas.GLYPH_COUNT).append(',');
        // 排序后的字符顺序（前端 TXT 预览/调试用）。
        js.append("order:").append(Json.quote(atlas.orderString())).append(',');
        // 版本名，前端状态栏显示。
        js.append("version:").append(Json.quote(XuMouAsciiEngine.styleName())).append(',');
        // 图集二进制（base64）。
        js.append("base64:").append(Json.quote(AtlasData.BASE64)).append(',');
        // 结束对象，并自动调用解码函数（若前端已加载 xu-ascii.js）。
        js.append("ready:false};\n");
        // 输出。
        resp.getWriter().write(js.toString());
        // 冲刷。
        resp.getWriter().flush();
    }
}
