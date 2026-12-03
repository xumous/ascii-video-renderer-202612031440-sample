package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.UUID;
import javax.servlet.ServletException;
import javax.servlet.annotation.MultipartConfig;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;
import javax.servlet.http.Part;

import com.xumou.xuascii.Config;
import com.xumou.xuascii.MediaRegistry;
import com.xumou.xuascii.PathGuard;

/**
 * 上传控制器：接收浏览器上传的视频/图片，落到 {@code <project>/uploads/}，再跳到播放页。
 *
 * <p>为什么用 Servlet 3.1 的 {@code Part} 而不是自己解析 multipart：容器已经处理了
 * 边界解析、临时文件与大小限制，自己写容易出错。{@code @MultipartConfig} 注解
 * 就是告诉 Tomcat“这个 Servlet 会收文件”。</p>
 *
 * <p>安全：文件名先清洗（去掉路径分隔符与非法字符），再拼随机前缀防重名，
 * 保存目录固定在上传目录内，绝不允许用户控制落盘位置。</p>
 *
 * <p>署名：徐某。</p>
 */
@MultipartConfig(
        fileSizeThreshold = 1024 * 1024 * 2,   // 2MB 以内放内存，超过写临时文件
        maxFileSize = 1024L * 1024L * 4096L,   // 单个文件最大 4GB（长视频）
        maxRequestSize = 1024L * 1024L * 4096L // 整个请求最大 4GB
)
public class UploadServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 POST：保存上传文件。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 上传目录（Config 启动时已创建）。
        File uploadDir = Config.get().getUploadDir();
        // 逐个处理表单里的文件字段；字段名统一用 media。
        Part part = null;
        // getPart 在字段缺失时抛异常，这里要兜住并给友好提示。
        try {
            // 取上传的文件部分。
            part = req.getPart("media");
        } catch (Exception e) {
            // 解析失败（格式错误/超限）统一走错误页。
            fail(req, resp, new IllegalArgumentException("上传解析失败：" + e.getMessage()));
            // 结束方法。
            return;
        }
        // 没有文件或文件名为空说明用户没选文件。
        if (part == null || part.getSize() <= 0) {
            // 用错误页提示，而不是静默跳回首页。
            fail(req, resp, new IllegalArgumentException("没有选择要上传的文件"));
            // 结束。
            return;
        }
        // 取原始文件名（有些浏览器会带路径，需要再清洗）。
        String submitted = part.getSubmittedFileName();
        // 清洗：去掉路径、非法字符，限制长度。
        String safeName = PathGuard.sanitizeFileName(submitted);
        // 清洗后为空则用默认名。
        if (safeName.isEmpty()) {
            // 默认名带 .mp4 扩展名（绝大多数场景）。
            safeName = "upload.mp4";
        }
        // 扩展名必须是媒体，否则拒绝（防止上传 jsp/脚本被容器执行）。
        if (!PathGuard.isMediaName(safeName)) {
            // 明确提示支持的格式。
            fail(req, resp, new SecurityException("不支持的文件类型（仅视频/图片）：" + safeName));
            // 结束。
            return;
        }
        // 目标文件名：8 位随机前缀 + 原名，避免并发上传互相覆盖。
        String stored = UUID.randomUUID().toString().replace("-", "").substring(0, 8) + "_" + safeName;
        // 目标文件。
        File dest = new File(uploadDir, stored);
        // 用 try-with-resources 复制输入流，保证句柄释放。
        try (InputStream in = part.getInputStream()) {
            // REPLACE_EXISTING 只影响我们自己的随机名文件，不会覆盖用户已有数据。
            Files.copy(in, dest.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
        // 删除容器产生的临时文件（Tomcat 的 work 目录），避免磁盘堆积。
        try {
            // delete 可能抛 IOException（文件已被容器清理），忽略即可。
            part.delete();
        } catch (Exception ignored) {
            // 忽略清理失败。
        }
        // 登记到媒体表，拿到短 ID。
        MediaRegistry.Entry entry = MediaRegistry.get().register(dest);
        // 重定向到播放页：用 sendRedirect 而不是 forward，避免刷新时重复上传。
        resp.sendRedirect(req.getContextPath() + "/player?id=" + entry.getId());
    }

    /**
     * 处理 GET：上传接口不接受 GET，直接跳回首页。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 重定向首页。
        resp.sendRedirect(req.getContextPath() + "/");
    }
}
