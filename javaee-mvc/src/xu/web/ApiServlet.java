package xu.web;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PrintWriter;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.List;
import java.util.Locale;

import javax.servlet.ServletException;
import javax.servlet.http.HttpServlet;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;
import javax.servlet.http.Part;

/**
 * 统一 API 入口（映射 /api/*），负责探测、上传、取帧、播放控制、导出任务。
 * <p>
 * 为什么集中一个 Servlet：本项目接口都是“一个动作一个分支”，集中后路径规则清晰、
 * 白名单校验只需在入口处做一次；同时避免 web.xml 里塞十几个 servlet 声明。
 * 每个分支都自己捕获异常并返回中文 JSON，前端永远能拿到可读的错误。
 */
public final class ApiServlet extends HttpServlet {

    /**
     * 序列化版本号（HttpServlet 可序列化）。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 取 /api/* 的子路径；没有子路径时返回 "/"。
     */
    private static String actionOf(HttpServletRequest req) {
        // pathInfo 形如 "/probe"。
        String p = req.getPathInfo();
        // 空值（请求 /api）统一成 "/"。
        return p == null || p.isEmpty() ? "/" : p;
    }

    /**
     * 运行一次 ffmpeg 取出“列×行”RGB24 网格。
     *
     * @param input   媒体绝对路径
     * @param columns 列数
     * @param rows    行数
     * @param fps     帧率（只用于 -vf fps 重采样，取单帧时 1 与 24 等价）
     * @param time    起始秒
     * @param frames  取几帧（1 = 单帧预览）
     * @return 网格字节；失败返回长度 0 的数组
     */
    static byte[] readGrid(String input, int columns, int rows, int fps, double time, int frames) {
        // 找 ffmpeg。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 找不到就没法解码。
        if (ffmpeg.isEmpty()) {
            // 空数组表示失败。
            return new byte[0];
        }
        // 帧字节数。
        int frameBytes = columns * rows * 3;
        // 构造命令：单帧不需要 -re，也不需要多帧。
        List<String> cmd = FFmpegTools.rawGridCommand(ffmpeg, input, columns, rows, fps,
                time, false, Math.max(1, frames));
        // 同步执行（单帧几十毫秒到几百毫秒）。
        FFmpegTools.ProcResult res = FFmpegTools.run(cmd, 60000);
        // 退出码非 0 或输出不足一帧都算失败。
        if (res.code != 0 || res.out.length < frameBytes) {
            // 空数组由调用方提示。
            return new byte[0];
        }
        // 只取第一帧（ffmpeg 可能因容器多给几帧）。
        byte[] grid = new byte[frameBytes];
        // 拷贝。
        System.arraycopy(res.out, 0, grid, 0, frameBytes);
        // 返回网格。
        return grid;
    }

    /**
     * 读文本参数，缺省时返回默认值。
     */
    private static String textParam(HttpServletRequest req, String name, String def) {
        // 取参数。
        String v = req.getParameter(name);
        // null 用默认值。
        return v == null ? def : v;
    }

    // ------------------------------------------------------------------
    // 基础查询
    // ------------------------------------------------------------------

    /**
     * 读整数参数，非法或缺失时返回默认值。
     */
    private static int intParam(HttpServletRequest req, String name, int def) {
        // 取原始文本。
        String v = req.getParameter(name);
        // 缺失直接返回默认值。
        if (v == null || v.trim().isEmpty()) {
            // 默认值。
            return def;
        }
        try {
            // 解析（可能带空格）。
            return Integer.parseInt(v.trim());
        } catch (NumberFormatException e) {
            // 非法值退回默认值，不让一个坏参数把接口打挂。
            return def;
        }
    }

    /**
     * 读浮点参数，非法或缺失时返回默认值。
     */
    private static double doubleParam(HttpServletRequest req, String name, double def) {
        // 取原始文本。
        String v = req.getParameter(name);
        // 缺失直接返回默认值。
        if (v == null || v.trim().isEmpty()) {
            // 默认值。
            return def;
        }
        try {
            // 解析。
            return Double.parseDouble(v.trim());
        } catch (NumberFormatException e) {
            // 非法值退回默认值。
            return def;
        }
    }

    /**
     * 读布尔参数：接受 1/0、true/false、on/off、yes/no。
     */
    private static boolean boolParam(HttpServletRequest req, String name, boolean def) {
        // 取原始文本。
        String v = req.getParameter(name);
        // 缺失用默认值。
        if (v == null || v.trim().isEmpty()) {
            // 默认值。
            return def;
        }
        // 统一小写比较。
        String s = v.trim().toLowerCase(Locale.ROOT);
        // 真值集合。
        if (s.equals("1") || s.equals("true") || s.equals("on") || s.equals("yes")) {
            // 真。
            return true;
        }
        // 假值集合。
        if (s.equals("0") || s.equals("false") || s.equals("off") || s.equals("no")) {
            // 假。
            return false;
        }
        // 无法识别时用默认值。
        return def;
    }

    // ------------------------------------------------------------------
    // 单帧网格 / TXT
    // ------------------------------------------------------------------

    /**
     * 把数值裁剪到 [lo, hi] 区间（参数越界时不让整个请求失败）。
     */
    private static int clamp(int v, int lo, int hi) {
        // 小于下限取下限，大于上限取上限。
        return Math.max(lo, Math.min(hi, v));
    }

    /**
     * 去掉扩展名（"a.b.mp4" → "a.b"）。
     */
    private static String stripExtension(String name) {
        // 空值直接返回。
        if (name == null) {
            // 空串。
            return "";
        }
        // 找最后一个点。
        int dot = name.lastIndexOf('.');
        // 点在开头或结尾时不算扩展名。
        if (dot <= 0) {
            // 原样返回。
            return name;
        }
        // 截掉扩展名。
        return name.substring(0, dot);
    }

    /**
     * 清洗文件名：去掉目录成分、替换 Windows 非法字符、限制长度；结果不含扩展名。
     */
    private static String sanitizeFileName(String name) {
        // 空值返回空串。
        if (name == null) {
            // 交给调用方兜底。
            return "";
        }
        // 先把反斜杠统一成正斜杠，便于取最后一段。
        String s = name.trim().replace('\\', '/');
        // 取最后一段，彻底消除 ../ 之类的目录成分。
        int slash = s.lastIndexOf('/');
        // 有斜杠就截取。
        if (slash >= 0) {
            // 只留文件名。
            s = s.substring(slash + 1);
        }
        // Windows 文件名非法字符：\ / : * ? " < > | 以及控制字符。
        s = s.replaceAll("[\\\\/:*?\"<>|\\p{Cntrl}]", "_");
        // 去掉首尾空格与点（Windows 不允许文件名以点结尾）。
        s = s.replaceAll("^[\\s.]+", "").replaceAll("[\\s.]+$", "");
        // 限制长度 80，给 _1 序号与扩展名留空间。
        if (s.length() > 80) {
            // 截断。
            s = s.substring(0, 80);
        }
        // 返回清洗结果。
        return s;
    }

    // ------------------------------------------------------------------
    // 播放会话
    // ------------------------------------------------------------------

    /**
     * 设置附件下载头，中文文件名用 RFC 5987 的 filename* 兼容。
     */
    private static void setAttachment(HttpServletResponse resp, String fileName) {
        // 纯 ASCII 回退名（把非 ASCII 换掉），老浏览器也能拿到一个合理文件名。
        String ascii = fileName.replaceAll("[^\\x20-\\x7E]", "_").replace("\"", "_");
        // URL 编码的 UTF-8 名（RFC 5987 要求百分号编码）。
        String encoded = URLEncoder.encode(fileName, StandardCharsets.UTF_8).replace("+", "%20");
        // 同时给 filename 与 filename*。
        resp.setHeader("Content-Disposition",
                "attachment; filename=\"" + ascii + "\"; filename*=UTF-8''" + encoded);
    }

    /**
     * 输出 JSON（统一 UTF-8 与禁止缓存）。
     */
    private static void writeJson(HttpServletResponse resp, String json) throws IOException {
        // 内容类型与字符集。
        resp.setContentType("application/json;charset=UTF-8");
        // 接口结果不缓存，避免页面拿到旧的导出进度。
        resp.setHeader("Cache-Control", "no-store");
        // 用 Writer 输出，避免手工处理编码。
        PrintWriter w = resp.getWriter();
        // 写 JSON。
        w.write(json);
        // 刷新到客户端。
        w.flush();
    }

    /**
     * 输出中文错误 JSON 并设置 HTTP 状态码。
     */
    private static void error(HttpServletResponse resp, int code, String message) throws IOException {
        // 状态码。
        resp.setStatus(code);
        // 统一结构 {ok:false,error:"..."}。
        writeJson(resp, Json.object().put("ok", false).put("error", message == null ? "未知错误" : message).toString());
    }

    /**
     * GET 路由：查询类操作。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        // 中文路径/文件名会以 UTF-8 百分号编码传来，先声明请求编码（Tomcat 默认是 ISO-8859-1）。
        req.setCharacterEncoding("UTF-8");
        // 取子路径，例如 /api/probe → "/probe"。
        String action = actionOf(req);
        try {
            // 按动作分派。
            switch (action) {
                case "/status":
                    // 运行环境与 ffmpeg 状态。
                    handleStatus(resp);
                    // 结束。
                    return;
                case "/list":
                    // 可选的媒体文件列表。
                    handleList(resp);
                    // 结束。
                    return;
                case "/probe":
                    // 探测媒体信息。
                    handleProbe(req, resp);
                    // 结束。
                    return;
                case "/grid":
                    // 取单帧网格（图片预览、暂停/拖动定位）。
                    handleGrid(req, resp);
                    // 结束。
                    return;
                case "/text":
                    // 把某一帧导出成 TXT 字符画。
                    handleText(req, resp);
                    // 结束。
                    return;
                case "/play/frame":
                    // 取播放会话最新一帧。
                    handlePlayFrame(resp);
                    // 结束。
                    return;
                case "/play/pause":
                    // 暂停并返回位置。
                    handlePlayPause(resp);
                    // 结束。
                    return;
                case "/play/stop":
                    // 停止并清空画面。
                    handlePlayStop(resp);
                    // 结束。
                    return;
                case "/export/status":
                    // 查询导出进度。
                    handleExportStatus(req, resp);
                    // 结束。
                    return;
                case "/export/download":
                    // 下载导出产物。
                    handleExportDownload(req, resp);
                    // 结束。
                    return;
                default:
                    // 未知动作给出 404 + 中文提示，方便排错。
                    error(resp, 404, "未知接口：" + action);
                    // 结束。
                    return;
            }
        } catch (IllegalArgumentException iae) {
            // 参数/白名单校验失败统一 400（例如路径越界、文件不存在）。
            error(resp, 400, iae.getMessage());
        } catch (Exception e) {
            // 其它异常 500，并把异常类型写出来便于排查。
            error(resp, 500, "服务器内部错误：" + e.getClass().getSimpleName() + " " + e.getMessage());
        }
    }

    // ------------------------------------------------------------------
    // 导出任务
    // ------------------------------------------------------------------

    /**
     * POST 路由：会产生副作用的操作（上传、播放启动、导出）。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        // 表单体里的中文（上传文件名、导出文件名、媒体路径）必须按 UTF-8 解码，
        // 否则 Tomcat 默认 ISO-8859-1 会得到乱码，路径校验就会报“文件不存在”。
        req.setCharacterEncoding("UTF-8");
        // 取子路径。
        String action = actionOf(req);
        try {
            // 按动作分派。
            switch (action) {
                case "/upload":
                    // 上传媒体文件。
                    handleUpload(req, resp);
                    // 结束。
                    return;
                case "/play/start":
                    // 开始播放（也从暂停位置恢复）。
                    handlePlayStart(req, resp);
                    // 结束。
                    return;
                case "/export/start":
                    // 提交导出任务。
                    handleExportStart(req, resp);
                    // 结束。
                    return;
                case "/export/cancel":
                    // 取消导出任务。
                    handleExportCancel(req, resp);
                    // 结束。
                    return;
                case "/ffmpeg":
                    // 手动指定 ffmpeg 路径。
                    handleFfmpeg(req, resp);
                    // 结束。
                    return;
                default:
                    // 未知动作。
                    error(resp, 404, "未知接口：" + action);
                    // 结束。
                    return;
            }
        } catch (IllegalArgumentException iae) {
            // 参数校验失败。
            error(resp, 400, iae.getMessage());
        } catch (IllegalStateException ise) {
            // 并发任务过多等状态冲突。
            error(resp, 409, ise.getMessage());
        } catch (Exception e) {
            // 其它异常。
            error(resp, 500, "服务器内部错误：" + e.getClass().getSimpleName() + " " + e.getMessage());
        }
    }

    /**
     * 运行环境与 ffmpeg 状态。
     */
    private void handleStatus(HttpServletResponse resp) throws IOException {
        // 找 ffmpeg 路径。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 拼 JSON。
        Json json = Json.object()
                .put("ok", true)
                .put("version", XuMouAsciiEngine.styleName())
                .put("projectDir", WebConfig.projectDir())
                .put("outputDir", WebConfig.outputDir().toString())
                .put("ffmpeg", ffmpeg)
                .put("ffmpegOk", !ffmpeg.isEmpty())
                .put("ffmpegVersion", FFmpegTools.versionText());
        // 输出。
        writeJson(resp, json.toString());
    }

    /**
     * 列出媒体文件（首页下拉框也用它刷新）。
     */
    private void handleList(HttpServletResponse resp) throws IOException {
        // 构造 JSON 数组文本（Json 只支持对象，这里手拼数组）。
        StringBuilder arr = new StringBuilder("[");
        // 取列表。
        List<Path> files = MediaLibrary.listMedia();
        // 逐个拼对象。
        for (int i = 0; i < files.size(); i++) {
            // 当前文件。
            Path f = files.get(i);
            // 非第一个前加逗号。
            if (i > 0) {
                // 分隔数组元素。
                arr.append(',');
            }
            // 文件名。
            String name = f.getFileName().toString();
            // 相对路径（前端提交时原样回传）。
            String rel = MediaLibrary.displayPath(f);
            // 文件大小（字节）。
            long size;
            try {
                // 取大小，失败当 0。
                size = Files.size(f);
            } catch (IOException e) {
                // 读不到大小不影响列表。
                size = 0L;
            }
            // 拼单个文件对象。
            arr.append("{")
                    .append("\"path\":\"").append(Json.escape(rel)).append("\",")
                    .append("\"name\":\"").append(Json.escape(name)).append("\",")
                    .append("\"size\":").append(size).append(',')
                    .append("\"kind\":\"").append(MediaLibrary.isImage(name) ? "image" : "video").append("\"")
                    .append("}");
        }
        // 收尾。
        arr.append(']');
        // 包装成对象返回，前端统一 res.files。
        writeJson(resp, Json.object().put("ok", true).raw("files", arr.toString()).toString());
    }

    /**
     * 探测媒体信息（分辨率、时长、音轨、当前列数对应的行数与输出尺寸）。
     */
    private void handleProbe(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 白名单解析路径。
        Path path = MediaLibrary.resolve(req.getParameter("path"));
        // 列数（默认 300）。
        int columns = clamp(intParam(req, "columns", 300), XuMouAsciiEngine.MIN_COLUMNS,
                XuMouAsciiEngine.MAX_COLUMNS);
        // 探测。
        MediaInfo info = FFmpegTools.probeMedia(path.toString());
        // 行数（无效信息时为 0）。
        int rows = info.isValid() ? XuMouAsciiEngine.rowCount(info.width, info.height, columns) : 0;
        // 文件名。
        String name = path.getFileName().toString();
        // 拼 JSON；错误信息原样带给前端。
        Json json = Json.object()
                .put("ok", info.isValid())
                .put("path", MediaLibrary.displayPath(path))
                .put("name", name)
                .put("kind", MediaLibrary.isImage(name) ? "image" : "video")
                .put("width", info.width)
                .put("height", info.height)
                .put("duration", info.duration)
                .put("hasAudio", info.hasAudio)
                .put("columns", columns)
                .put("rows", rows)
                .put("outWidth", columns * XuMouAsciiEngine.CELL_W)
                .put("outHeight", rows * XuMouAsciiEngine.CELL_H)
                .put("error", info.error);
        // 输出。
        writeJson(resp, json.toString());
    }

    // ------------------------------------------------------------------
    // 上传与 ffmpeg 定位
    // ------------------------------------------------------------------

    /**
     * 取一帧“列×行”RGB24 网格，直接以二进制返回（前端用 fetch + arrayBuffer 读）。
     * 列数/行数等元数据通过响应头返回，省一次 JSON 请求。
     */
    private void handleGrid(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 白名单解析路径。
        Path path = MediaLibrary.resolve(req.getParameter("path"));
        // 列数。
        int columns = clamp(intParam(req, "columns", 300), XuMouAsciiEngine.MIN_COLUMNS,
                XuMouAsciiEngine.MAX_COLUMNS);
        // 是否图片：图片固定取第一帧，忽略时间点。
        boolean image = MediaLibrary.isImage(path.getFileName().toString());
        // 探测信息（需要宽高算行数；图片也需要）。
        MediaInfo info = FFmpegTools.probeMedia(path.toString());
        // 读不到分辨率就报错，前端提示“无法读取”。
        if (!info.isValid()) {
            // 用中文说明原因。
            error(resp, 400, "无法读取媒体信息：" + info.error);
            // 结束。
            return;
        }
        // 行数。
        int rows = XuMouAsciiEngine.rowCount(info.width, info.height, columns);
        // 播放位置（秒）；图片忽略。
        double time = image ? 0.0 : Math.max(0.0, doubleParam(req, "time", 0.0));
        // 视频时长已知时把定位限制在末尾之前 0.05 秒，避免取到空帧。
        if (!image && info.duration > 0.1) {
            // 不允许超过 duration-0.05。
            time = Math.min(time, Math.max(0.0, info.duration - 0.05));
        }
        // 取网格字节；图片不传 fps（否则唯一一帧会被 fps 滤镜丢掉），视频按 24fps 重采样。
        byte[] grid = readGrid(path.toString(), columns, rows, image ? 0 : 24, time,
                image ? 1 : 1);
        // 没取到帧说明定位超出范围或解码失败。
        if (grid.length == 0) {
            // 前端会提示“该时间点没有画面”。
            error(resp, 400, "没有取到视频帧（可能已到末尾或解码失败）");
            // 结束。
            return;
        }
        // 列数写进响应头，前端无需再查。
        resp.setHeader("X-Columns", String.valueOf(columns));
        // 行数。
        resp.setHeader("X-Rows", String.valueOf(rows));
        // 源宽。
        resp.setHeader("X-Source-Width", String.valueOf(info.width));
        // 源高。
        resp.setHeader("X-Source-Height", String.valueOf(info.height));
        // 时长（前端进度条/定位用）。
        resp.setHeader("X-Duration", String.format(Locale.ROOT, "%.3f", info.duration));
        // 是否有音轨。
        resp.setHeader("X-Has-Audio", info.hasAudio ? "1" : "0");
        // 是否图片。
        resp.setHeader("X-Kind", image ? "image" : "video");
        // 内容类型：裸字节流。
        resp.setContentType("application/octet-stream");
        // 长度已知，便于浏览器一次性读完。
        resp.setContentLength(grid.length);
        // 禁止缓存：拖动时间轴时同一个 URL 可能对应不同画面。
        resp.setHeader("Cache-Control", "no-store");
        // 写字节。
        resp.getOutputStream().write(grid);
    }

    /**
     * 把某一帧导出成 TXT 字符画（UTF-8，附件下载）。
     */
    private void handleText(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 白名单解析路径。
        Path path = MediaLibrary.resolve(req.getParameter("path"));
        // 列数。
        int columns = clamp(intParam(req, "columns", 300), XuMouAsciiEngine.MIN_COLUMNS,
                XuMouAsciiEngine.MAX_COLUMNS);
        // 是否图片。
        boolean image = MediaLibrary.isImage(path.getFileName().toString());
        // 探测信息。
        MediaInfo info = FFmpegTools.probeMedia(path.toString());
        // 读不到分辨率直接报错。
        if (!info.isValid()) {
            // 说明原因。
            error(resp, 400, "无法读取媒体信息：" + info.error);
            // 结束。
            return;
        }
        // 行数。
        int rows = XuMouAsciiEngine.rowCount(info.width, info.height, columns);
        // 时间点。
        double time = image ? 0.0 : Math.max(0.0, doubleParam(req, "time", 0.0));
        // 时长已知时限制在末尾之前。
        if (!image && info.duration > 0.1) {
            // 同 grid 接口的处理。
            time = Math.min(time, Math.max(0.0, info.duration - 0.05));
        }
        // 取网格（单帧）；图片不传 fps，避免静态单帧被 fps 滤镜丢弃。
        byte[] grid = readGrid(path.toString(), columns, rows, image ? 0 : 24, time, 1);
        // 转成文本字符画。
        String text = XuMouAsciiEngine.textOfGrid(grid, columns, rows);
        // 空文本说明取帧失败。
        if (text.isEmpty()) {
            // 明确报错。
            error(resp, 400, "没有取到视频帧，无法导出 TXT");
            // 结束。
            return;
        }
        // 文件名：源文件名 + _ascii.txt。
        String base = stripExtension(path.getFileName().toString());
        // 组装下载文件名。
        String fileName = base + "_ascii.txt";
        // 文本类型 + UTF-8（charset 让浏览器直接按 UTF-8 存盘）。
        resp.setContentType("text/plain;charset=UTF-8");
        // 附件下载头（含中文文件名兼容处理）。
        setAttachment(resp, fileName);
        // 写出文本。
        resp.getOutputStream().write(text.getBytes(StandardCharsets.UTF_8));
    }

    // ------------------------------------------------------------------
    // 工具方法
    // ------------------------------------------------------------------

    /**
     * 开始播放（或从暂停位置继续）。
     */
    private void handlePlayStart(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 白名单解析路径。
        Path path = MediaLibrary.resolve(req.getParameter("path"));
        // 列数。
        int columns = clamp(intParam(req, "columns", 300), XuMouAsciiEngine.MIN_COLUMNS,
                XuMouAsciiEngine.MAX_COLUMNS);
        // 帧率（1~60）。
        int fps = clamp(intParam(req, "fps", 24), 1, 60);
        // 音量只记录（浏览器控制实际音量）。
        int volume = clamp(intParam(req, "volume", 50), 0, 100);
        // 起始位置（暂停恢复时传入）。
        double time = Math.max(0.0, doubleParam(req, "time", 0.0));
        // 取全局会话。
        PlaybackSession session = PlaybackSession.get();
        // 打开媒体（会重新探测并清空旧帧）。
        MediaInfo info = session.open(path.toString(), columns, fps);
        // 读不到分辨率就没法播。
        if (!info.isValid()) {
            // 返回错误 JSON。
            writeJson(resp, Json.object().put("ok", false)
                    .put("error", "无法读取媒体信息：" + info.error).toString());
            // 结束。
            return;
        }
        // 记录音量。
        session.setVolume(volume);
        // 启动解码线程。
        boolean ok = session.start(time);
        // 拼返回信息（前端据此画空白画布、显示状态）。
        Json json = Json.object()
                .put("ok", ok)
                .put("error", ok ? "" : "无法启动播放（请检查 ffmpeg 是否可用）")
                .put("path", MediaLibrary.displayPath(path))
                .put("name", path.getFileName().toString())
                .put("kind", MediaLibrary.isImage(path.getFileName().toString()) ? "image" : "video")
                .put("width", info.width)
                .put("height", info.height)
                .put("duration", info.duration)
                .put("hasAudio", info.hasAudio)
                .put("columns", session.columns())
                .put("rows", session.rows())
                .put("fps", session.fps())
                .put("outWidth", session.columns() * XuMouAsciiEngine.CELL_W)
                .put("outHeight", session.rows() * XuMouAsciiEngine.CELL_H)
                .put("position", time);
        // 输出。
        writeJson(resp, json.toString());
    }

    /**
     * 取播放会话最新一帧（二进制网格 + 元数据头）。
     */
    private void handlePlayFrame(HttpServletResponse resp) throws IOException {
        // 取快照。
        PlaybackSession.Frame f = PlaybackSession.get().frame();
        // 没有帧（刚启动或已停止）返回 204，前端保持上一帧。
        if (f.grid == null || f.columns <= 0 || f.rows <= 0) {
            // 204 无内容。
            resp.setStatus(HttpServletResponse.SC_NO_CONTENT);
            // 禁止缓存。
            resp.setHeader("Cache-Control", "no-store");
            // 结束。
            return;
        }
        // 元数据头：帧序号（前端据此跳过重复帧）。
        resp.setHeader("X-Seq", String.valueOf(f.seq));
        // 已解码帧数。
        resp.setHeader("X-Frames", String.valueOf(f.frames));
        // 列数。
        resp.setHeader("X-Columns", String.valueOf(f.columns));
        // 行数。
        resp.setHeader("X-Rows", String.valueOf(f.rows));
        // 是否仍在播放。
        resp.setHeader("X-Playing", PlaybackSession.get().isPlaying() ? "1" : "0");
        // 播放位置（秒）。
        resp.setHeader("X-Position", String.format(Locale.ROOT, "%.3f", PlaybackSession.get().position()));
        // 内容类型。
        resp.setContentType("application/octet-stream");
        // 长度。
        resp.setContentLength(f.grid.length);
        // 不缓存。
        resp.setHeader("Cache-Control", "no-store");
        // 写字节。
        resp.getOutputStream().write(f.grid);
    }

    /**
     * 暂停：返回当前播放位置，前端下次从该位置继续。
     */
    private void handlePlayPause(HttpServletResponse resp) throws IOException {
        // 取全局会话。
        PlaybackSession session = PlaybackSession.get();
        // 暂停并取位置。
        double pos = session.pause();
        // 返回位置。
        writeJson(resp, Json.object().put("ok", true).put("position", pos).toString());
    }

    /**
     * 停止：位置归零、清空画面。
     */
    private void handlePlayStop(HttpServletResponse resp) throws IOException {
        // 停止。
        PlaybackSession.get().stop();
        // 返回 ok。
        writeJson(resp, Json.object().put("ok", true).put("position", 0.0).toString());
    }

    /**
     * 提交导出任务。
     */
    private void handleExportStart(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 白名单解析输入路径。
        Path input = MediaLibrary.resolve(req.getParameter("path"));
        // 图片不能导出视频，直接拒绝。
        if (MediaLibrary.isImage(input.getFileName().toString())) {
            // 提示换成视频文件。
            throw new IllegalArgumentException("当前是图片，不能导出字符视频");
        }
        // 列数。
        int columns = clamp(intParam(req, "columns", 300), XuMouAsciiEngine.MIN_COLUMNS,
                XuMouAsciiEngine.MAX_COLUMNS);
        // 帧率。
        int fps = clamp(intParam(req, "fps", 24), 1, 60);
        // 编码（h264 / hevc）。
        String codec = textParam(req, "codec", "h264").toLowerCase(Locale.ROOT);
        // 是否 HEVC。
        boolean hevc = "hevc".equals(codec) || "h265".equals(codec);
        // 封装（mp4 / mkv）。
        String format = textParam(req, "format", "mp4").toLowerCase(Locale.ROOT);
        // 是否 MKV。
        boolean matroska = "mkv".equals(format) || "matroska".equals(format);
        // 质量档位 0~2。
        int quality = clamp(intParam(req, "quality", 1), 0, 2);
        // GPU 偏好：auto/cpu/nvenc/qsv/amf（其它值按 auto 处理）。
        String encoder = textParam(req, "encoder", "auto").toLowerCase(Locale.ROOT);
        // 白名单式校验，防止把奇怪字符串塞进命令行。
        if (!List.of("auto", "cpu", "nvenc", "qsv", "amf").contains(encoder)) {
            // 非法值退回 auto。
            encoder = "auto";
        }
        // 是否保留音频。
        boolean audio = boolParam(req, "audio", true);
        // 是否背景填充。
        boolean fill = boolParam(req, "fill", true);
        // 输出主名：默认“源文件名_ascii”，并做安全清洗（禁止目录分隔符等）。
        String name = textParam(req, "name", "");
        // 没填就用源文件名。
        if (name.trim().isEmpty()) {
            // 去掉扩展名后加 _ascii。
            name = stripExtension(input.getFileName().toString()) + "_ascii";
        }
        // 清洗文件名：只保留一个文件名部分并把 Windows 非法字符替换成下划线。
        String safe = sanitizeFileName(name);
        // 清洗后为空（用户只输了非法字符）时兜底。
        if (safe.isEmpty()) {
            // 用固定名，保证一定能导出。
            safe = "xu_ascii";
        }
        // 扩展名。
        String ext = matroska ? ".mkv" : ".mp4";
        // 目标路径固定在 output 目录（符合 SPEC 第 10 节）。
        File output = WebConfig.outputDir().resolve(safe + ext).toFile();
        // 组装导出参数。
        VideoExporter.Config cfg = new VideoExporter.Config();
        // 输入。
        cfg.inputPath = input.toString();
        // 输出（同名时 VideoExporter 会自动加 _1）。
        cfg.outputPath = output.getAbsolutePath();
        // 列数。
        cfg.columns = columns;
        // 帧率。
        cfg.fps = fps;
        // GPU 偏好。
        cfg.encoderPreference = encoder;
        // 编码格式。
        cfg.hevc = hevc;
        // 质量。
        cfg.quality = quality;
        // 背景填充。
        cfg.fillBackground = fill;
        // 封装。
        cfg.matroska = matroska;
        // 音频。
        cfg.includeAudio = audio;
        // 提交任务（内部会检查并发上限）。
        ExportJob job = ExportManager.submit(cfg);
        // 探测一次源信息，返回期望帧数给前端显示。
        MediaInfo info = FFmpegTools.probeMedia(input.toString());
        // 期望帧数。
        long expected = info.duration > 0 ? Math.round(info.duration * fps) : 0L;
        // 返回任务编号与输出信息。
        writeJson(resp, Json.object()
                .put("ok", true)
                .put("id", job.id)
                .put("output", output.getName())
                .put("outputPath", MediaLibrary.displayPath(output.toPath()))
                .put("columns", columns)
                .put("fps", fps)
                .put("expected", expected)
                .put("encoderPreference", encoder)
                .put("hevc", hevc)
                .put("matroska", matroska)
                .toString());
    }

    /**
     * 查询导出任务进度。
     */
    private void handleExportStatus(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 取任务编号。
        String id = textParam(req, "id", "");
        // 查任务。
        ExportJob job = ExportManager.get(id);
        // 找不到说明已过期（或编号错）。
        if (job == null) {
            // 返回明确错误。
            writeJson(resp, Json.object().put("ok", false).put("error", "任务不存在或已过期").toString());
            // 结束。
            return;
        }
        // 计算进度百分比（期望帧数未知时按 0 处理，前端显示不确定态）。
        double percent = job.total() > 0 ? Math.min(100.0, job.current() * 100.0 / job.total()) : 0.0;
        // 最终文件（未完成时为 null）。
        File target = job.target();
        // 拼 JSON。
        Json json = Json.object()
                .put("ok", true)
                .put("id", job.id)
                .put("status", job.status().name().toLowerCase(Locale.ROOT))
                .put("current", job.current())
                .put("total", job.total())
                .put("percent", percent)
                .put("message", job.message())
                .put("encoder", job.encoder())
                .put("error", job.error())
                .put("cancelRequested", job.cancelRequested())
                .put("file", target == null ? "" : target.getName());
        // 输出。
        writeJson(resp, json.toString());
    }

    /**
     * 取消导出任务。
     */
    private void handleExportCancel(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 任务编号。
        String id = textParam(req, "id", "");
        // 发起取消。
        boolean found = ExportManager.cancel(id);
        // 返回受理结果。
        writeJson(resp, Json.object().put("ok", found)
                .put("message", found ? "已请求取消，正在清理…" : "任务不存在或已结束").toString());
    }

    /**
     * 下载导出产物（只允许 output 目录内的文件）。
     */
    private void handleExportDownload(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 任务编号。
        String id = textParam(req, "id", "");
        // 查任务。
        ExportJob job = ExportManager.get(id);
        // 任务不存在或还没完成都不能下载。
        if (job == null || job.status() != ExportJob.Status.DONE || job.target() == null) {
            // 明确提示（前端在任务未完成时不会调用）。
            error(resp, 404, "导出文件不存在或任务尚未完成");
            // 结束。
            return;
        }
        // 只取 output 目录里的文件（resolveInOutput 会再次做白名单校验）。
        Path file = MediaLibrary.resolveInOutput(job.target().getName());
        // 取大小。
        long size = Files.size(file);
        // 二进制流。
        resp.setContentType("application/octet-stream");
        // 长度。
        resp.setContentLengthLong(size);
        // 附件下载头。
        setAttachment(resp, file.getFileName().toString());
        // 复制文件到响应输出流（8KB 缓冲，长视频不占内存）。
        try (InputStream in = Files.newInputStream(file)) {
            // 用 Servlet 输出流。
            OutputStream out = resp.getOutputStream();
            // 缓冲区。
            byte[] buf = new byte[8192];
            // 读到的字节数。
            int n;
            // 循环复制直到文件结束。
            while ((n = in.read(buf)) > 0) {
                // 写出。
                out.write(buf, 0, n);
            }
        }
    }

    /**
     * 保存上传的媒体文件到 uploads 目录，并返回探测结果。
     */
    private void handleUpload(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        // 取 multipart 部件（web.xml 已配置 multipart-config）。
        Part part = req.getPart("file");
        // 没选文件时给出明确提示。
        if (part == null || part.getSize() <= 0) {
            // 400 由上层统一转 JSON。
            throw new IllegalArgumentException("没有收到文件（请选择要上传的视频/图片）");
        }
        // 客户端提交的原始文件名（可能带路径，浏览器安全策略下一般只有文件名）。
        String submitted = part.getSubmittedFileName();
        // 为空时给个默认名。
        if (submitted == null || submitted.trim().isEmpty()) {
            // 默认名。
            submitted = "upload.bin";
        }
        // 只取文件名部分，抹掉任何目录成分（防路径穿越）。
        String base = Path.of(submitted).getFileName().toString();
        // 扩展名必须属于媒体类型。
        if (!MediaLibrary.isMedia(base)) {
            // 拒绝并说明支持的类型。
            throw new IllegalArgumentException("不支持的文件类型：" + MediaLibrary.extensionOf(base)
                    + "（仅支持视频与图片）");
        }
        // 清洗文件名中的非法字符。
        String safe = sanitizeFileName(stripExtension(base));
        // 扩展名（小写）。
        String ext = MediaLibrary.extensionOf(base);
        // 目标文件（uploads 目录）。
        Path dir = WebConfig.uploadDir();
        // 初始候选。
        Path target = dir.resolve(safe + "." + ext);
        // 重名时加 _1/_2…，绝不覆盖已有上传。
        int n = 1;
        // 循环找一个不存在的名字。
        while (Files.exists(target)) {
            // 追加序号。
            target = dir.resolve(safe + "_" + n + "." + ext);
            // 序号自增。
            n++;
        }
        // 复制上传流到目标文件。
        try (InputStream in = part.getInputStream()) {
            // REPLACE_EXISTING 在这里其实是新建（上面已保证不存在），写上更稳。
            Files.copy(in, target, StandardCopyOption.REPLACE_EXISTING);
        }
        // 探测刚上传的文件。
        MediaInfo info = FFmpegTools.probeMedia(target.toString());
        // 返回相对路径与信息。
        writeJson(resp, Json.object()
                .put("ok", true)
                .put("path", MediaLibrary.displayPath(target))
                .put("name", target.getFileName().toString())
                .put("kind", MediaLibrary.isImage(target.getFileName().toString()) ? "image" : "video")
                .put("width", info.width)
                .put("height", info.height)
                .put("duration", info.duration)
                .put("hasAudio", info.hasAudio)
                .put("error", info.error)
                .toString());
    }

    /**
     * 手动指定 ffmpeg 路径（校验 -version 通过后记住）。
     */
    private void handleFfmpeg(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        // 取路径参数。
        String path = textParam(req, "path", "");
        // 校验并记住。
        boolean ok = FFmpegTools.rememberFFmpeg(path);
        // 返回结果与新版本信息。
        writeJson(resp, Json.object()
                .put("ok", ok)
                .put("path", FFmpegTools.findFFmpeg())
                .put("version", FFmpegTools.versionText())
                .put("error", ok ? "" : "该文件不是可用的 ffmpeg（ffmpeg -version 执行失败）")
                .toString());
    }
}
