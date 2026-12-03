package com.xumou.xuascii;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 媒体探测 DAO：把“读取视频宽高/时长/音轨”这件事封装成数据访问对象。
 *
 * <p>为什么叫 DAO：控制器（Servlet）只关心“给我一个 {@link MediaInfo}”，不该关心
 * 底层是 ffprobe 的 JSON 还是 {@code ffmpeg -i} 的文本输出。把两种实现都收在这里，
 * 视图和控制器都不必感知细节。</p>
 *
 * <p>探测策略（与 Python 版 probe_media 一致）：</p>
 * <ol>
 *   <li>优先 ffprobe -of json：字段齐全、解析稳定；</li>
 *   <li>ffprobe 不可用时用 {@code ffmpeg -i} 兜底：只读输入时退出码非 0 属正常，
 *       能否从输出文本里解析出信息才是判据；</li>
 *   <li>都没有则返回带错误说明的对象，界面提示用户放置 ffmpeg。</li>
 * </ol>
 *
 * <p>署名：徐某。</p>
 */
public final class MediaProbe {

    /**
     * 从 ffmpeg 文本输出里解析两条 Duration 行，格式是 00:01:23.45。
     */
    private static final Pattern DURATION = Pattern.compile("Duration:\\s*(\\d+):(\\d{1,2}):(\\d{1,2}(?:[.,]\\d+)?)");
    /**
     * 分辨率模式：形如 1920x1080，后面必须是空格/逗号/方括号等分隔符，避免误匹配码率。
     */
    private static final Pattern SIZE = Pattern.compile("(\\d{2,5})x(\\d{2,5})(?=[\\s,\\[(]|$)");
    /**
     * 旋转角度：旧版 ffmpeg 输出 "rotation of -90" 或 "rotate : 90"。
     */
    private static final Pattern ROTATION = Pattern.compile("rotation\\s+of\\s+(-?\\d+)");

    /**
     * 工具类不允许实例化。
     */
    private MediaProbe() {
        // 空实现。
    }

    /**
     * 探测媒体信息：主入口。
     *
     * @param path 媒体绝对路径（调用方已通过白名单校验）
     * @return 永不为 null 的 {@link MediaInfo}；失败时 error 字段有说明
     */
    public static MediaInfo probe(String path) {
        // 路径为空直接返回错误对象，避免往 ffprobe 传 null 造成参数异常。
        if (path == null || path.trim().isEmpty()) {
            // 明确提示参数缺失。
            return new MediaInfo(0, 0, 0, false, "路径为空");
        }
        // 先尝试 ffprobe：它的 JSON 结构最可靠。
        String ffprobe = FfmpegTools.findFfprobe();
        // 有 ffprobe 才走第一条路径。
        if (ffprobe != null) {
            // 只请求必要字段，减少输出体积（大文件 stream 信息可能很长）。
            List<String> cmd = FfmpegTools.withBase(ffprobe, "-v", "error",
                    "-show_entries",
                    "stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
                    "-of", "json", path);
            // 30 秒超时：网络盘上的大文件读取可能较慢。
            FfmpegTools.Result r = FfmpegTools.run(cmd, 30000);
            // 退出码 0 且有输出才解析。
            if (r.ok() && r.out.length > 0) {
                // 解析 JSON 文本。
                Object root = Json.parse(new String(r.out, java.nio.charset.StandardCharsets.UTF_8));
                // 顶层是对象。
                Map<String, Object> obj = Json.asMap(root);
                // 有内容则按 ffprobe 结构取值。
                if (!obj.isEmpty()) {
                    // 复用解析逻辑，避免重复代码。
                    MediaInfo info = parseFfprobeJson(obj);
                    // 解析成功（宽高有效）就返回。
                    if (info.isValid() || info.getWidth() > 0) {
                        return info;
                    }
                }
            }
        }
        // 走到这里说明 ffprobe 不可用或解析失败，改用 ffmpeg -i 文本兜底。
        String ffmpeg = FfmpegTools.findFfmpeg();
        // 没有 ffmpeg 就只能报错。
        if (ffmpeg == null) {
            // 提示用户放置 ffmpeg。
            return new MediaInfo(0, 0, 0, false, "未找到可用的 ffmpeg / ffprobe");
        }
        // -i 只读输入：ffmpeg 会以退出码 1 结束，这是正常现象。
        FfmpegTools.Result r = FfmpegTools.run(FfmpegTools.withBase(ffmpeg, "-v", "info", "-i", path), 30000);
        // stdout 与 stderr 里都可能有信息（不同版本不同），合并后解析。
        String text = r.err + "\n" + new String(r.out, java.nio.charset.StandardCharsets.UTF_8);
        // 文本解析。
        MediaInfo info = parseFfmpegInfo(text);
        // 解析到了宽高才算成功。
        if (info.getWidth() > 0) {
            // 直接返回。
            return info;
        }
        // 解析不到，给出兜底错误说明（如果 parse 已经给了更具体的错误就保留）。
        if (info.getError().isEmpty()) {
            // 统一文案。
            info.setError("无法解析视频信息");
        }
        // 返回失败对象。
        return info;
    }

    /**
     * 解析 ffprobe 的 JSON 结构，抽出分辨率、时长、音轨、旋转信息。
     */
    private static MediaInfo parseFfprobeJson(Map<String, Object> data) {
        // 新建结果对象。
        MediaInfo info = new MediaInfo();
        // format.duration 通常最准（等于容器总时长），优先使用。
        double formatDuration = Json.num(Json.asMap(data.get("format")), "duration", 0);
        // 赋值给结果。
        info.setDuration(formatDuration);
        // 旋转角度初值。
        int rotation = 0;
        // 是否已找到第一条视频流：只取第一条，避免封面图/多视角干扰。
        boolean foundVideo = false;
        // 遍历流列表。
        for (Object item : Json.asList(data.get("streams"))) {
            // 单个流对象。
            Map<String, Object> s = Json.asMap(item);
            // 取流类型。
            String type = Json.str(s, "codec_type", "");
            // 音频流只需标记存在。
            if ("audio".equals(type)) {
                // 有音轨。
                info.setHasAudio(true);
                // 继续看下一个流。
                continue;
            }
            // 不是视频流就跳过。
            if (!"video".equals(type)) {
                // 下一轮。
                continue;
            }
            // 已经有视频流了就不再覆盖（取第一条）。
            if (foundVideo) {
                // 下一轮。
                continue;
            }
            // 标记已找到。
            foundVideo = true;
            // 宽高。
            info.setWidth((int) Json.num(s, "width", 0));
            // 高。
            info.setHeight((int) Json.num(s, "height", 0));
            // 容器时长缺失时用流时长兜底。
            if (info.getDuration() <= 0) {
                // 流级 duration 字段。
                info.setDuration(Json.num(s, "duration", 0));
            }
            // 旧字段 tags.rotate（部分 mp4 才有）。
            String rot = Json.str(Json.asMap(s.get("tags")), "rotate", null);
            // 非空则解析成整数。
            if (rot != null) {
                // 容错解析：可能是 "90" 或 "90.0"。
                try {
                    // 先按 double 再取整，兼容 "90.0"。
                    rotation = (int) Double.parseDouble(rot);
                } catch (NumberFormatException ignored) {
                    // 解析失败保持 0。
                }
            }
            // 新字段 side_data_list[].rotation（手机竖拍视频常见）。
            for (Object sd : Json.asList(s.get("side_data_list"))) {
                // 单条 side data。
                Map<String, Object> m = Json.asMap(sd);
                // 有 rotation 就取。
                if (m.containsKey("rotation")) {
                    // 四舍五入取整。
                    rotation = (int) Math.rint(Json.num(m, "rotation", rotation));
                }
            }
        }
        // 画面旋转 90/270 度（手机竖拍）时交换宽高，保证比例计算正确。
        if (Math.abs(rotation) % 360 == 90 || Math.abs(rotation) % 360 == 270) {
            // 交换宽高。
            int w = info.getWidth();
            // 宽度取旧高度。
            info.setWidth(info.getHeight());
            // 高度取旧宽度。
            info.setHeight(w);
        }
        // 没有可用视频流时给出明确错误。
        if (!foundVideo || info.getWidth() <= 0 || info.getHeight() <= 0) {
            // 提示文案与原版一致。
            info.setError("文件中没有可用的视频流");
        }
        // 返回结果。
        return info;
    }

    /**
     * 从 {@code ffmpeg -i} 的文本里解析分辨率、时长、音轨；ffprobe 缺失时的兜底实现。
     */
    private static MediaInfo parseFfmpegInfo(String text) {
        // 结果对象。
        MediaInfo info = new MediaInfo();
        // 时长匹配。
        Matcher m = DURATION.matcher(text);
        // 找到 Duration 行。
        if (m.find()) {
            // 时、分、秒分别解析；秒可能带小数点，且逗号是某些本地化版本的写法。
            double sec = Double.parseDouble(m.group(3).replace(",", "."));
            // 换算成总秒数。
            info.setDuration(Integer.parseInt(m.group(1)) * 3600 + Integer.parseInt(m.group(2)) * 60 + sec);
        }
        // 是否已匹配到视频流。
        boolean videoFound = false;
        // 逐行扫描：只取第一条 Video 流，并跳过 attached pic（封面图）。
        for (String line : text.split("\\r?\\n")) {
            // 去掉首尾空白，便于关键字判断。
            String t = line.trim();
            // 音轨关键字。
            if (t.contains("Audio:")) {
                // 标记有音频。
                info.setHasAudio(true);
            }
            // 还没找到视频流且这一行是 Video 流。
            if (!videoFound && t.contains("Video:") && !t.contains("attached pic")) {
                // 标记找到。
                videoFound = true;
                // 在这行里找分辨率。
                Matcher sm = SIZE.matcher(t);
                // 命中则赋值。
                if (sm.find()) {
                    // 宽。
                    info.setWidth(Integer.parseInt(sm.group(1)));
                    // 高。
                    info.setHeight(Integer.parseInt(sm.group(2)));
                }
            }
        }
        // 旋转 90/270 度时交换宽高。
        Matcher rm = ROTATION.matcher(text);
        // 有 rotation 信息。
        if (rm.find()) {
            // 取角度并对 360 取模，处理 -90 的情况。
            int deg = Math.abs(Integer.parseInt(rm.group(1))) % 360;
            // 90 或 270 度需要交换。
            if (deg == 90 || deg == 270) {
                // 暂存宽度。
                int w = info.getWidth();
                // 宽度换高度。
                info.setWidth(info.getHeight());
                // 高度换宽度。
                info.setHeight(w);
            }
        }
        // 没找到视频流或宽高非法时给出错误说明。
        if (!videoFound || info.getWidth() <= 0 || info.getHeight() <= 0) {
            // 提示文案。
            info.setError("文件中没有可用的视频流");
        }
        // 返回结果。
        return info;
    }

    /**
     * 读取导出产物的时长（秒），用于“长视频导出是否完整”的二次校验。
     */
    public static double probeDuration(String path) {
        // 直接复用完整探测，时长字段足够。
        MediaInfo info = probe(path);
        // 返回时长（未知为 0）。
        return info.getDuration();
    }

    /**
     * 列出候选 ffmpeg 的可读状态文本，供“关于/导出”页显示。
     */
    public static List<String> toolStatus() {
        // 结果行列表。
        List<String> lines = new ArrayList<>();
        // ffmpeg 路径（可能为 null）。
        String ffmpeg = FfmpegTools.findFfmpeg();
        // ffprobe 路径。
        String ffprobe = FfmpegTools.findFfprobe();
        // 加入 ffmpeg 状态。
        lines.add("ffmpeg：" + (ffmpeg == null ? "未找到" : ffmpeg));
        // 加入 ffprobe 状态。
        lines.add("ffprobe：" + (ffprobe == null ? "未找到（将用 ffmpeg -i 兜底解析）" : ffprobe));
        // 返回列表。
        return lines;
    }
}
