package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.ExportService;

/**
 * 任务列表控制器：{@code GET /jobs}，展示最近 20 个导出任务及下载入口。
 *
 * <p>为什么要单独一页：导出页只显示“当前任务”，用户开多个任务时需要一个总览，
 * 并且能在页面关闭后回来继续下载。</p>
 *
 * <p>署名：徐某。</p>
 */
public class JobsServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染任务列表。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 顺手清理过期任务，避免长期运行内存堆积。
            ExportService.get().cleanup();
            // 公共数据。
            common(req);
            // 任务列表（按创建时间倒序）。
            req.setAttribute("jobs", ExportService.get().recent());
            // 转发到视图。
            forward(req, resp, "/jobs.jsp");
        } catch (Exception e) {
            // 异常转错误页。
            fail(req, resp, e);
        }
    }
}
