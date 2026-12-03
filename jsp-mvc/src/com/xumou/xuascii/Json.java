package com.xumou.xuascii;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 极简 JSON 工具（解析 + 生成）。
 *
 * <p>为什么自己写而不引入 Gson/Jackson：本项目最终交付一个 WAR，依赖越少部署越省事；
 * 我们只需要解析 ffprobe 的 JSON 输出、生成给前端 fetch 用的 JSON，
 * 用 200 行手写实现即可，而且能逐行加中文注释。</p>
 *
 * <p>支持范围：对象、数组、字符串（含 Unicode 反斜杠转义）、数字、true/false/null。
 * 不支持注释、NaN、尾随逗号——ffprobe 的输出都在这个范围内。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class Json {

    /**
     * 工具类不允许实例化。
     */
    private Json() {
        // 空实现。
    }

    // ------------------------------------------------------------------
    // 解析部分
    // ------------------------------------------------------------------

    /**
     * 解析入口：把 JSON 文本解析成 Map / List / String / Double / Boolean / null。
     */
    public static Object parse(String text) {
        // 文本为空直接返回 null，调用方需要判空。
        if (text == null || text.isEmpty()) {
            return null;
        }
        // 用内部游标类保存“当前读到第几个字符”，避免到处传下标。
        Parser p = new Parser(text);
        // 跳过开头的空白（ffprobe 输出可能带 BOM 已在读取层处理）。
        p.skipWs();
        // 递归下降解析一个值。
        Object v = p.readValue();
        // 返回结果（尾部多余字符忽略，保持宽松）。
        return v;
    }

    /**
     * 转义字符串并加引号；控制字符用 Unicode 转义形式，保证输出是合法 JSON。
     */
    public static String quote(String s) {
        // null 直接输出 JSON 的 null 字面量。
        if (s == null) {
            return "null";
        }
        // 预分配容量，减少扩容。
        StringBuilder sb = new StringBuilder(s.length() + 2);
        // 左引号。
        sb.append('"');
        // 逐字符转义。
        for (int i = 0; i < s.length(); i++) {
            // 取字符。
            char c = s.charAt(i);
            // 按需转义。
            switch (c) {
                case '"':
                    // 双引号。
                    sb.append("\\\"");
                    break;
                case '\\':
                    // 反斜杠。
                    sb.append("\\\\");
                    break;
                case '\n':
                    // 换行。
                    sb.append("\\n");
                    break;
                case '\r':
                    // 回车。
                    sb.append("\\r");
                    break;
                case '\t':
                    // 制表。
                    sb.append("\\t");
                    break;
                default:
                    // 控制字符与非法代理项转成 Unicode 转义序列。
                    if (c < 0x20) {
                        // 格式化成 4 位十六进制。
                        sb.append(String.format("\\u%04x", (int) c));
                    } else {
                        // 普通字符原样输出。
                        sb.append(c);
                    }
                    break;
            }
        }
        // 右引号。
        sb.append('"');
        // 返回带引号的转义结果。
        return sb.toString();
    }

    // ------------------------------------------------------------------
    // 生成部分
    // ------------------------------------------------------------------

    /**
     * 把 Java 对象序列化成 JSON：支持 Map / List / String / Number / Boolean / null。
     */
    public static String value(Object o) {
        // null 字面量。
        if (o == null) {
            return "null";
        }
        // 字符串走转义。
        if (o instanceof String) {
            return quote((String) o);
        }
        // 布尔与数字直接 toString（toString 产生的就是合法 JSON 数字）。
        if (o instanceof Boolean || o instanceof Number) {
            return o.toString();
        }
        // Map 序列化成对象。
        if (o instanceof Map) {
            // 拼接结果。
            StringBuilder sb = new StringBuilder("{");
            // 是否第一个键（控制逗号）。
            boolean first = true;
            // 遍历键值对。
            for (Map.Entry<?, ?> e : ((Map<?, ?>) o).entrySet()) {
                // 非首个元素前加逗号。
                if (!first) {
                    sb.append(',');
                }
                // 键必须是字符串，这里统一转成字符串再转义。
                sb.append(quote(String.valueOf(e.getKey())));
                // 冒号分隔。
                sb.append(':');
                // 递归序列化值。
                sb.append(value(e.getValue()));
                // 后续元素要加逗号。
                first = false;
            }
            // 收尾右花括号。
            sb.append('}');
            // 返回 JSON 对象文本。
            return sb.toString();
        }
        // List 序列化成数组。
        if (o instanceof List) {
            // 拼接结果。
            StringBuilder sb = new StringBuilder("[");
            // 元素索引。
            int n = 0;
            // 遍历元素。
            for (Object item : (List<?>) o) {
                // 非首元素前加逗号。
                if (n++ > 0) {
                    sb.append(',');
                }
                // 递归序列化。
                sb.append(value(item));
            }
            // 收尾右方括号。
            sb.append(']');
            // 返回 JSON 数组文本。
            return sb.toString();
        }
        // 未识别类型退化成字符串，保证不抛异常。
        return quote(String.valueOf(o));
    }

    /**
     * 便捷构造：用 key/value 交替的参数创建有序 Map，写 JSON 时更简洁。
     */
    public static Map<String, Object> obj(Object... kv) {
        // 有序映射，保证前端看到的字段顺序稳定。
        Map<String, Object> map = new LinkedHashMap<>();
        // 两两消费参数。
        for (int i = 0; i + 1 < kv.length; i += 2) {
            // 键统一转字符串。
            map.put(String.valueOf(kv[i]), kv[i + 1]);
        }
        // 返回映射（交给 Json.value 序列化）。
        return map;
    }

    /**
     * 从解析结果里安全取 Map 子节点。
     */
    @SuppressWarnings("unchecked")
    public static Map<String, Object> asMap(Object o) {
        // 是 Map 就返回，否则返回空映射，避免调用方到处判空。
        return o instanceof Map ? (Map<String, Object>) o : new LinkedHashMap<>();
    }

    /**
     * 从解析结果里安全取 List 子节点。
     */
    @SuppressWarnings("unchecked")
    public static List<Object> asList(Object o) {
        // 是 List 就返回，否则返回空列表。
        return o instanceof List ? (List<Object>) o : new ArrayList<>();
    }

    /**
     * 从 Map 里取字符串值，缺失时返回默认值。
     */
    public static String str(Map<String, Object> m, String key, String def) {
        // 取值。
        Object v = m.get(key);
        // 缺失或 null 用默认值。
        if (v == null) {
            return def;
        }
        // 字符串原样返回，数字等转成文本。
        return v instanceof String ? (String) v : String.valueOf(v);
    }

    /**
     * 从 Map 里取 double 值，缺失或非数字时返回默认值。
     */
    public static double num(Map<String, Object> m, String key, double def) {
        // 取值。
        Object v = m.get(key);
        // 数字直接取值。
        if (v instanceof Number) {
            return ((Number) v).doubleValue();
        }
        // 字符串尝试解析（ffprobe 有时把 duration 写成字符串）。
        if (v instanceof String) {
            try {
                // 解析失败会抛 NumberFormatException。
                return Double.parseDouble((String) v);
            } catch (NumberFormatException e) {
                // 解析失败用默认值。
                return def;
            }
        }
        // 缺失用默认值。
        return def;
    }

    /**
     * 内部解析器：持有文本与位置游标。
     */
    private static final class Parser {
        /**
         * 待解析文本。
         */
        private final String s;
        /**
         * 当前字符下标。
         */
        private int i;

        /**
         * 构造：保存文本，下标从 0 开始。
         */
        Parser(String s) {
            // 保存引用。
            this.s = s;
            // 初始位置。
            this.i = 0;
        }

        /**
         * 跳过空白字符（空格、制表、换行、回车）。
         */
        void skipWs() {
            // 逐个字符判断，直到遇到非空白。
            while (i < s.length()) {
                // 取出当前字符。
                char c = s.charAt(i);
                // 四种空白都跳过。
                if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                    // 前进一位。
                    i++;
                } else {
                    // 遇到有效字符，结束跳过。
                    break;
                }
            }
        }

        /**
         * 读取一个 JSON 值：按首字符决定类型。
         */
        Object readValue() {
            // 先跳过空白。
            skipWs();
            // 越界说明文本不完整。
            if (i >= s.length()) {
                return null;
            }
            // 取首字符分派。
            char c = s.charAt(i);
            // 对象以 { 开头。
            if (c == '{') {
                return readObject();
            }
            // 数组以 [ 开头。
            if (c == '[') {
                return readArray();
            }
            // 字符串以双引号开头。
            if (c == '"') {
                return readString();
            }
            // 其余按字面量处理（数字 / true / false / null）。
            return readLiteral();
        }

        /**
         * 读取对象：返回 LinkedHashMap 以保留键顺序，便于调试。
         */
        Map<String, Object> readObject() {
            // 结果容器。
            Map<String, Object> map = new LinkedHashMap<>();
            // 跳过 '{'。
            i++;
            // 跳过空白。
            skipWs();
            // 空对象直接结束。
            if (i < s.length() && s.charAt(i) == '}') {
                // 吃掉 '}'。
                i++;
                // 返回空映射。
                return map;
            }
            // 循环读键值对。
            while (i < s.length()) {
                // 跳过空白。
                skipWs();
                // 键必须是字符串。
                if (s.charAt(i) == ',') {
                    // 容忍多余逗号（宽松解析）。
                    i++;
                    // 继续下一轮。
                    continue;
                }
                // 读到 '}' 表示对象结束。
                if (s.charAt(i) == '}') {
                    // 吃掉 '}'。
                    i++;
                    // 结束循环。
                    break;
                }
                // 解析键名（可能带引号，也可能裸写；ffprobe 总是带引号）。
                String key = s.charAt(i) == '"' ? readString() : readLiteral().toString();
                // 跳过空白。
                skipWs();
                // 冒号分隔。
                if (i < s.length() && s.charAt(i) == ':') {
                    // 吃掉冒号。
                    i++;
                }
                // 解析值。
                Object val = readValue();
                // 放入映射。
                map.put(key, val);
                // 跳过空白准备下一轮。
                skipWs();
                // 遇到逗号则吃掉落，继续。
                if (i < s.length() && s.charAt(i) == ',') {
                    // 吃掉逗号。
                    i++;
                }
            }
            // 返回对象。
            return map;
        }

        /**
         * 读取数组。
         */
        List<Object> readArray() {
            // 结果容器。
            List<Object> list = new ArrayList<>();
            // 跳过 '['。
            i++;
            // 跳过空白。
            skipWs();
            // 空数组直接返回。
            if (i < s.length() && s.charAt(i) == ']') {
                // 吃掉 ']'。
                i++;
                // 返回空列表。
                return list;
            }
            // 循环读元素。
            while (i < s.length()) {
                // 跳过空白。
                skipWs();
                // 遇到 ']' 结束。
                if (i < s.length() && s.charAt(i) == ']') {
                    // 吃掉 ']'。
                    i++;
                    // 退出循环。
                    break;
                }
                // 读一个值并加入列表。
                list.add(readValue());
                // 跳过空白。
                skipWs();
                // 吃掉分隔逗号。
                if (i < s.length() && s.charAt(i) == ',') {
                    // 前进一位。
                    i++;
                }
            }
            // 返回列表。
            return list;
        }

        /**
         * 读取字符串：处理 \" \\ \/ \n \t \r \b \f 以及 Unicode（反斜杠 + u + 4 位十六进制）转义。
         */
        String readString() {
            // 跳过开头引号。
            i++;
            // 结果缓冲。
            StringBuilder sb = new StringBuilder();
            // 逐字符读取。
            while (i < s.length()) {
                // 取当前字符。
                char c = s.charAt(i);
                // 前进一位（无论是否转义都要消费）。
                i++;
                // 遇到未转义的双引号表示字符串结束。
                if (c == '"') {
                    // 结束循环。
                    break;
                }
                // 处理转义序列。
                if (c == '\\') {
                    // 越界保护。
                    if (i >= s.length()) {
                        break;
                    }
                    // 取转义字符。
                    char e = s.charAt(i);
                    // 消费转义字符。
                    i++;
                    // 按类型分派。
                    switch (e) {
                        case 'n':
                            // 换行。
                            sb.append('\n');
                            break;
                        case 't':
                            // 制表。
                            sb.append('\t');
                            break;
                        case 'r':
                            // 回车。
                            sb.append('\r');
                            break;
                        case 'b':
                            // 退格。
                            sb.append('\b');
                            break;
                        case 'f':
                            // 换页。
                            sb.append('\f');
                            break;
                        case 'u':
                            // Unicode 转义：后面 4 位十六进制。
                            if (i + 4 <= s.length()) {
                                // 解析十六进制码位。
                                sb.append((char) Integer.parseInt(s.substring(i, i + 4), 16));
                                // 跳过 4 位。
                                i += 4;
                            }
                            break;
                        default:
                            // \" \\ \/ 等直接取字符本身。
                            sb.append(e);
                            break;
                    }
                } else {
                    // 普通字符直接追加。
                    sb.append(c);
                }
            }
            // 返回字符串内容。
            return sb.toString();
        }

        /**
         * 读取字面量：数字 / true / false / null；用缓冲逐字符收集。
         */
        Object readLiteral() {
            // 收集字面量字符。
            StringBuilder sb = new StringBuilder();
            // 一直读到分隔符（, : } ] 或空白）。
            while (i < s.length()) {
                // 取当前字符。
                char c = s.charAt(i);
                // 遇到分隔符结束。
                if (c == ',' || c == ':' || c == '}' || c == ']' || c == ' ' || c == '\t'
                        || c == '\n' || c == '\r') {
                    // 退出循环。
                    break;
                }
                // 追加字符。
                sb.append(c);
                // 前进一位。
                i++;
            }
            // 取出字面量文本。
            String t = sb.toString();
            // null 字面量。
            if ("null".equals(t)) {
                return null;
            }
            // 布尔字面量。
            if ("true".equals(t)) {
                return Boolean.TRUE;
            }
            // 布尔字面量。
            if ("false".equals(t)) {
                return Boolean.FALSE;
            }
            // 其余当数字解析；解析失败返回 0 而不是抛异常（宽松策略）。
            try {
                // Double 能同时覆盖整数与小数。
                return Double.valueOf(t);
            } catch (NumberFormatException e) {
                // 非数字（例如裸键名）返回原文，调用方按字符串处理。
                return t;
            }
        }
    }
}
