package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.ExportService;
import com.xumou.xuascii.Json;

/**
 * 取消导出接口：{@code POST /api/export/cancel?job=xxx}。
 *
 * <p>取消不是“假装取消”：{@link com.xumou.xuascii.ExportJob#requestCancel()} 会置标记
 * 并强杀解码/编码两个子进程；导出线程随后删除临时文件，所以不会留下半成品。</p>
 *
 * <p>用 POST 而不是 GET：取消是有副作用的操作，GET 可能被浏览器预取或爬虫误触。</p>
 *
 * <p>署名：徐某。</p>
 */
public class ExportCancelServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 POST：请求取消。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 任务 ID。
            String jobId = param(req, "job", "");
            // 先确认任务存在（不存在直接 404，避免前端误以为取消成功）。
            requireJob(jobId);
            // 请求取消。
            boolean ok = ExportService.get().cancel(jobId);
            // 输出结果。
            json(resp, Json.obj("ok", ok, "canceled", ok,
                    "message", ok ? "已请求取消，后台正在清理临时文件" : "任务已结束，无需取消"));
        } catch (SecurityException e) {
            // 任务不存在。
            jsonError(resp, 404, e.getMessage());
        } catch (Exception e) {
            // 其它异常。
            jsonError(resp, 500, "取消失败：" + e.getMessage());
        }
    }

    /**
     * 处理 GET：给出提示，不执行取消（避免误触）。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 405 表示方法不允许。
        jsonError(resp, 405, "请使用 POST 取消导出");
    }
}
