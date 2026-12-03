package com.xumou.xuascii;

import java.io.File;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;

/**
 * 媒体登记表（DAO 层）：把“用户打开过的媒体”登记成短 ID，页面之间只传 ID 不传路径。
 *
 * <p>为什么不让页面直接传绝对路径：那样每次请求都要重新做白名单校验，也容易把
 * 服务器文件结构暴露在 URL 里。改成 ID 之后，路径只存在于服务端内存中，
 * 播放、探测、导出、下载都通过 ID 反查，天然避免路径注入。</p>
 *
 * <p>声明周期：随 Web 应用启动创建，最多保留 50 条（超出淘汰最早的），
 * 页面刷新后 ID 依然有效，Tomcat 重启后失效（这是可接受的，重新打开即可）。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class MediaRegistry {

    /**
     * 单例。
     */
    private static final MediaRegistry INSTANCE = new MediaRegistry();
    /**
     * ID → 记录。
     * 用 ConcurrentHashMap：多个浏览器标签可能同时打开媒体。
     */
    private final Map<String, Entry> entries = new ConcurrentHashMap<>();

    /**
     * 私有构造：单例模式，外部只能通过 {@link #get()} 取得实例。
     */
    private MediaRegistry() {
        // 什么也不做：字段已初始化。
    }

    /**
     * 取单例。
     */
    public static MediaRegistry get() {
        // 返回静态常量。
        return INSTANCE;
    }

    /**
     * 登记一个已校验的媒体文件：相同路径复用旧 ID，避免表无限增长。
     */
    public synchronized Entry register(File file) {
        // 绝对路径作为去重键。
        String path = file.getAbsolutePath();
        // 先查是否已登记过同路径的媒体。
        for (Entry e : entries.values()) {
            // 路径相同直接复用（用户反复打开同一文件不会产生新记录）。
            if (e.getPath().equalsIgnoreCase(path)) {
                // 返回旧记录。
                return e;
            }
        }
        // 生成 8 位十六进制 ID。
        String id = UUID.randomUUID().toString().replace("-", "").substring(0, 8);
        // 探测媒体信息（一次性，之后复用，避免每次播放都跑 ffprobe）。
        MediaInfo info = MediaProbe.probe(path);
        // 创建记录。
        Entry e = new Entry(id, file, info, System.currentTimeMillis());
        // 存入表。
        entries.put(id, e);
        // 超出上限时淘汰最早的记录，防止内存与探测结果无限堆积。
        if (entries.size() > 50) {
            // 找最早的一条。
            Entry oldest = null;
            // 遍历比较。
            for (Entry x : entries.values()) {
                // 记录最小时间。
                if (oldest == null || x.getOpenedAt() < oldest.getOpenedAt()) {
                    // 更新。
                    oldest = x;
                }
            }
            // 移除最早的一条。
            if (oldest != null) {
                // 从表里删掉。
                entries.remove(oldest.getId());
            }
        }
        // 返回新记录。
        return e;
    }

    /**
     * 按 ID 取记录；不存在返回 null。
     */
    public Entry find(String id) {
        // 空 ID 直接 null。
        if (id == null || id.isEmpty()) {
            return null;
        }
        // 查表。
        return entries.get(id);
    }

    /**
     * 最近打开的媒体列表（倒序），首页“最近打开”区域展示。
     */
    public List<Entry> recent() {
        // 复制后排序，避免并发修改。
        List<Entry> list = new ArrayList<>(entries.values());
        // 打开时间倒序。
        list.sort(Comparator.comparingLong(Entry::getOpenedAt).reversed());
        // 最多 10 条。
        return list.size() > 10 ? new ArrayList<>(list.subList(0, 10)) : list;
    }

    /**
     * 直接把路径登记（控制器里配合 PathGuard 使用）。
     */
    public Entry registerPath(String path) {
        // 先做白名单与扩展名校验，非法会抛 SecurityException。
        File f = PathGuard.resolveMedia(path);
        // 登记并返回。
        return register(f);
    }

    /**
     * 一条媒体记录：ID、文件、探测结果、打开时间。
     */
    public static final class Entry {
        /**
         * 短 ID（8 位十六进制），出现在 URL 上。
         */
        private final String id;
        /**
         * 媒体文件（已经过白名单校验）。
         */
        private final File file;
        /**
         * 探测结果（宽高、时长、音轨）。
         */
        private final MediaInfo info;
        /**
         * 打开时间（毫秒），用于淘汰与排序。
         */
        private final long openedAt;

        /**
         * 构造：一条记录创建后不可变（重新打开就生成新 ID）。
         */
        Entry(String id, File file, MediaInfo info, long openedAt) {
            // 保存 ID。
            this.id = id;
            // 保存文件。
            this.file = file;
            // 保存探测信息。
            this.info = info;
            // 保存时间。
            this.openedAt = openedAt;
        }

        /**
         * 任务/媒体 ID，JSP 里用 ${entry.id}。
         */
        public String getId() {
            // 返回字段。
            return id;
        }

        /**
         * 媒体文件对象。
         */
        public File getFile() {
            // 返回字段。
            return file;
        }

        /**
         * 绝对路径（导出配置、ffmpeg 命令都要用）。
         */
        public String getPath() {
            // File 的绝对路径形态。
            return file.getAbsolutePath();
        }

        /**
         * 文件名（含扩展名），页面标题用。
         */
        public String getName() {
            // 取文件名。
            return file.getName();
        }

        /**
         * 去掉扩展名的主体名，导出默认文件名用。
         */
        public String getBaseName() {
            // 文件名。
            String n = file.getName();
            // 最后一个点。
            int dot = n.lastIndexOf('.');
            // 有点就截断。
            return dot > 0 ? n.substring(0, dot) : n;
        }

        /**
         * 探测信息，JSP 里用 ${entry.info.width}。
         */
        public MediaInfo getInfo() {
            // 返回字段。
            return info;
        }

        /**
         * 打开时间。
         */
        public long getOpenedAt() {
            // 返回字段。
            return openedAt;
        }

        /**
         * 是否是视频（按扩展名判断，决定页面显示 <video> 还是 <img>）。
         */
        public boolean isVideo() {
            // 复用 PathGuard 的白名单判断。
            return PathGuard.isVideoName(file.getName());
        }

        /**
         * 按列数算出的字符行数，状态栏显示“列×行”用。
         */
        public int rowsFor(int columns) {
            // 委托给探测信息对象。
            return info.rowsFor(columns);
        }
    }
}
