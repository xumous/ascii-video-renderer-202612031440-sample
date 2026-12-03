package xu.web;

/**
 * 极简 JSON 构造器（避免为了几个接口引入 Jackson/Gson 之类第三方依赖）。
 * <p>
 * 为什么手写：本项目要求“只用 JDK + servlet-api 编译”，不引 Maven 依赖；
 * 而接口返回的都是扁平对象，手写一个 40 行的构造器比打一个 jar 更省事。
 * 注意：只支持对象（{...}），不支持数组——需要数组时用 {@link #raw} 拼进去。
 */
public final class Json {

    /**
     * 内部拼接缓冲，最终 toString() 即为 JSON 文本。
     */
    private final StringBuilder sb = new StringBuilder(256);

    /**
     * 私有构造：统一用 {@link #object()} 创建。
     */
    private Json() {
        // 以左花括号开始，配合 toString() 的右花括号形成完整对象。
        sb.append('{');
    }

    /**
     * 新建一个 JSON 对象构造器。
     */
    public static Json object() {
        // 每次调用都是独立实例，天然线程安全（不共享状态）。
        return new Json();
    }

    /**
     * JSON 字符串转义：反斜杠、双引号、换行、回车、制表符和控制字符。
     */
    public static String escape(String s) {
        // 空值按空串处理。
        if (s == null) {
            // 返回空串，调用方无需判空。
            return "";
        }
        // 预估容量，减少扩容。
        StringBuilder b = new StringBuilder(s.length() + 16);
        // 逐字符处理。
        for (int i = 0; i < s.length(); i++) {
            // 当前字符。
            char c = s.charAt(i);
            // 分支处理各种需要转义的字符。
            switch (c) {
                case '"':
                    // 双引号必须转义，否则 JSON 结构被破坏。
                    b.append("\\\"");
                    // 结束本字符处理。
                    break;
                case '\\':
                    // 反斜杠是转义符本身，必须双写。
                    b.append("\\\\");
                    // 结束本字符处理。
                    break;
                case '\n':
                    // 换行用 \n 表示。
                    b.append("\\n");
                    // 结束本字符处理。
                    break;
                case '\r':
                    // 回车用 \r 表示。
                    b.append("\\r");
                    // 结束本字符处理。
                    break;
                case '\t':
                    // 制表符用 \t 表示。
                    b.append("\\t");
                    // 结束本字符处理。
                    break;
                default:
                    // 其它控制字符（小于 0x20）用四位十六进制转义形式。
                    if (c < 0x20) {
                        // 格式化成四位十六进制（"反斜杠 u" + 4 位）。
                        b.append(String.format("\\u%04x", (int) c));
                    } else {
                        // 普通字符（含中文）原样输出，响应头已声明 UTF-8。
                        b.append(c);
                    }
            }
        }
        // 返回转义后的文本。
        return b.toString();
    }

    /**
     * 追加字段前的公共处理：逗号分隔 + 键名转义。
     */
    private Json key(String name) {
        // 第一个字段前不加逗号，后续字段都补逗号。
        if (sb.length() > 1) {
            // 对象里已有内容，补逗号。
            sb.append(',');
        }
        // 键名同样要转义（本项目的键都是 ASCII，但统一处理更安全）。
        sb.append('"').append(escape(name)).append('"').append(':');
        // 返回自身，支持链式调用。
        return this;
    }

    /**
     * 写入字符串字段；null 写成空串，避免前端拿到 "null" 字面量。
     */
    public Json put(String name, String value) {
        // 键名 + 冒号。
        key(name);
        // 值加引号并转义。
        sb.append('"').append(escape(value == null ? "" : value)).append('"');
        // 支持链式调用。
        return this;
    }

    /**
     * 写入整数字段（帧数、宽高等）。
     */
    public Json put(String name, long value) {
        // 键名 + 冒号。
        key(name);
        // 数字直接拼，不加引号。
        sb.append(value);
        // 支持链式调用。
        return this;
    }

    /**
     * 写入浮点字段（时长、进度百分比），固定 3 位小数，避免 0.30000000000000004。
     */
    public Json put(String name, double value) {
        // 键名 + 冒号。
        key(name);
        // NaN/Infinity 不是合法 JSON，统一降级为 0，防止前端 JSON.parse 失败。
        if (Double.isNaN(value) || Double.isInfinite(value)) {
            // 非法数值写 0。
            sb.append('0');
        } else {
            // Locale.ROOT 保证小数点一定是 '.'，不会因区域设置变成逗号。
            sb.append(String.format(java.util.Locale.ROOT, "%.3f", value));
        }
        // 支持链式调用。
        return this;
    }

    /**
     * 写入布尔字段。
     */
    public Json put(String name, boolean value) {
        // 键名 + 冒号。
        key(name);
        // JSON 的布尔字面量就是 true/false。
        sb.append(value);
        // 支持链式调用。
        return this;
    }

    /**
     * 写入一段已经是合法 JSON 的文本（对象/数组都可以），用于嵌套结构。
     */
    public Json raw(String name, String jsonText) {
        // 键名 + 冒号。
        key(name);
        // 原样拼入，调用方保证它是合法 JSON。
        sb.append(jsonText == null || jsonText.isEmpty() ? "null" : jsonText);
        // 支持链式调用。
        return this;
    }

    /**
     * 结束对象并返回完整 JSON 文本。
     */
    @Override
    public String toString() {
        // 拷贝一份再加右花括号，避免重复调用时拼出两个括号。
        return sb.toString() + "}";
    }
}
