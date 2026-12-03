package xu.web;

import java.util.Map;

/**
 * 轻量模板引擎（StringTemplate 风格的极小子集，纯 Java 实现，全项目不使用 JSP）。
 * <p>
 * 为什么自己做模板：
 * 1. 本项目只能拿 JDK + servlet-api 编译，没有 Maven 也就没有 Thymeleaf 的 jar；
 * 2. 页面只有一个主界面 + 一个错误页，需要的能力只有“变量替换”和“条件渲染”，
 * 自己实现 100 行足够，而且能把 HTML 转义做成默认行为，避免 XSS；
 * 3. 视图文件放在 web/templates/*.html，改样式不需要重新编译 Java。
 * <p>
 * 支持的语法（刻意保持最小，够用即可）：
 * ${name}          输出变量并做 HTML 转义（默认安全）
 * ${name:raw}      输出变量但不转义（仅用于服务端生成的合法 HTML/图集 base64）
 * ${#if name}...${#else}...${/if}   条件渲染；支持 ${#if !name} 取反，支持嵌套
 * <p>
 * 未知变量输出空串而不是报错：模板里写错字段时页面应“少一块”，不该整站 500。
 */
public final class TemplateEngine {

    /**
     * 工具类不需要实例。
     */
    private TemplateEngine() {
    }

    /**
     * 用给定的变量表渲染模板文本。
     *
     * @param template 模板原文（从 web/templates/*.html 读进来）
     * @param model    变量表；值可以是 String/Number/Boolean，null 视为空串
     * @return 渲染后的 HTML 文本
     */
    public static String render(String template, Map<String, Object> model) {
        // 模板为空时直接返回空串，调用方据此提示“模板缺失”。
        if (template == null || template.isEmpty()) {
            // 空模板没有内容可渲染。
            return "";
        }
        // 递归下降解析：从第 0 个字符开始一直处理到模板结尾。
        return renderRange(template, model, 0, template.length());
    }

    /**
     * 渲染 [start, end) 区间的模板片段（递归处理 #if 嵌套）。
     */
    private static String renderRange(String tpl, Map<String, Object> model, int start, int end) {
        // 用 StringBuilder 累积输出，比字符串相加快得多。
        StringBuilder out = new StringBuilder(end - start + 64);
        // 当前扫描位置。
        int i = start;
        // 顺序扫描，遇到 "${" 才停下来解析指令。
        while (i < end) {
            // 找下一个占位符起点。
            int p = tpl.indexOf("${", i);
            // 区间内没有占位符了：剩余内容原样输出。
            if (p < 0 || p >= end) {
                // 追加尾部纯文本。
                out.append(tpl, i, end);
                // 扫描结束。
                break;
            }
            // 追加占位符之前的纯文本（模板里的固定 HTML）。
            out.append(tpl, i, p);
            // 找占位符结束的右花括号。
            int close = tpl.indexOf('}', p + 2);
            // 没闭合说明模板写错，剩余部分原样输出，方便开发者一眼看出问题。
            if (close < 0 || close >= end) {
                // 输出剩余内容。
                out.append(tpl, p, end);
                // 结束解析。
                break;
            }
            // 取出占位符内部的指令文本，并去掉首尾空白。
            String token = tpl.substring(p + 2, close).trim();
            // 分支处理三种指令。
            if (token.startsWith("#if ")) {
                // 条件变量名（可能带 ! 前缀表示取反）。
                String cond = token.substring(4).trim();
                // 找到对应的 ${#else} 和 ${/if}（要正确处理嵌套，否则内层 #if 会被误判成外层结尾）。
                int[] marks = findIfBounds(tpl, close + 1, end);
                // marks[0] = #else 的位置（-1 表示没有），marks[1] = #/if 的位置。
                int elsePos = marks[0];
                // 结束位置。
                int endIf = marks[1];
                // 模板不完整时把剩下的原样输出，避免死循环。
                if (endIf < 0) {
                    // 原样输出未闭合部分。
                    out.append(tpl, p, end);
                    // 结束解析。
                    break;
                }
                // 计算条件真假：支持 "!name" 取反，其它按“非空即真”处理。
                boolean value = truthy(model, cond);
                // 真值分支的文本区间：从 ${#if} 之后到 #else（或 #/if）之前。
                int trueEnd = (elsePos >= 0 && elsePos < endIf) ? elsePos : endIf;
                // 有 #else 时假值分支从 #else 的 "}" 之后开始。
                int falseStart = (elsePos >= 0 && elsePos < endIf) ? elsePos + 7 : endIf;
                // 该渲染哪一段。
                int segStart = value ? close + 1 : falseStart;
                // 对应的结束位置。
                int segEnd = value ? trueEnd : endIf;
                // 递归渲染选中的分支（分支里还可能嵌套 ${...} 或 ${#if}）。
                out.append(renderRange(tpl, model, segStart, segEnd));
                // 跳过整个 if 块，从 ${/if} 之后继续。
                i = endIf + 5;
            } else if (token.startsWith("#else") || token.startsWith("/if")) {
                // 游离的 #else / #/if（正常情况下由上面的 if 分支整体跳过），
                // 直接忽略指令本身，避免把 "${#else}" 当文本输出。
                i = close + 1;
            } else {
                // 普通变量：支持 "name:raw" 表示不转义。
                String name = token;
                // 是否禁用 HTML 转义。
                boolean raw = false;
                // 找冒号分隔的修饰符。
                int colon = token.indexOf(':');
                // 有明显是 ":raw" 时才按 raw 处理。
                if (colon > 0 && "raw".equals(token.substring(colon + 1).trim())) {
                    // 截出真正的变量名。
                    name = token.substring(0, colon).trim();
                    // 标记不转义。
                    raw = true;
                }
                // 从模型里取值并转成字符串。
                String text = stringOf(model.get(name));
                // raw 模式直接拼，普通模式做 HTML 转义。
                out.append(raw ? text : escapeHtml(text));
                // 继续扫描下一个占位符。
                i = close + 1;
            }
        }
        // 返回该片段渲染结果。
        return out.toString();
    }

    /**
     * 从 from 开始查找与当前 #if 匹配的 ${#else} 与 ${/if} 位置。
     * 用嵌套计数器保证内层 #if 不会把外层的 #/if 当成自己的结尾（否则页面结构会错乱）。
     *
     * @return int[2]：{else 位置或 -1, /if 位置或 -1}
     */
    private static int[] findIfBounds(String tpl, int from, int end) {
        // 嵌套深度：遇到新的 #if 加 1，遇到 #/if 减 1，减到 0 就是当前块的结尾。
        int depth = 1;
        // 记录与当前块同层的 #else（只认第一次）。
        int elsePos = -1;
        // 从 #if 之后开始找。
        int i = from;
        // 一直扫到区间末尾。
        while (i < end) {
            // 下一个占位符。
            int p = tpl.indexOf("${", i);
            // 没有更多占位符，说明模板未闭合。
            if (p < 0 || p >= end) {
                // 返回“没找到”。
                break;
            }
            // 占位符结束位置。
            int close = tpl.indexOf('}', p + 2);
            // 未闭合时同样返回没找到。
            if (close < 0 || close >= end) {
                // 结束查找。
                break;
            }
            // 指令内容。
            String token = tpl.substring(p + 2, close).trim();
            // 内层 #if：深度加一。
            if (token.startsWith("#if ")) {
                // 进入更深一层。
                depth++;
            } else if (token.equals("/if")) {
                // 遇到 #/if，深度减一。
                depth--;
                // 归零说明找到了当前块的结尾。
                if (depth == 0) {
                    // 返回 else 与结尾位置。
                    return new int[]{elsePos, p};
                }
            } else if (token.equals("#else") && depth == 1 && elsePos < 0) {
                // 只记录最外层（当前块）的第一个 #else。
                elsePos = p;
            }
            // 前进到下一个占位符。
            i = close + 1;
        }
        // 没找到 #/if（模板错误）。
        return new int[]{elsePos, -1};
    }

    /**
     * 条件求值：支持 "!name" 取反；空值、false、数字 0、空串都视为假。
     */
    private static boolean truthy(Map<String, Object> model, String expr) {
        // 是否取反。
        boolean negate = false;
        // 表达式以 ! 开头就是取反。
        if (expr.startsWith("!")) {
            // 标记取反。
            negate = true;
            // 去掉 ! 取真正的变量名。
            expr = expr.substring(1).trim();
        }
        // 取值。
        Object v = model.get(expr);
        // 默认假。
        boolean value;
        // 按类型判断真假。
        if (v == null) {
            // null 为假。
            value = false;
        } else if (v instanceof Boolean) {
            // 布尔直接用。
            value = (Boolean) v;
        } else if (v instanceof Number) {
            // 数字 0 为假（帧数、时长为 0 时正好走这个分支）。
            value = ((Number) v).doubleValue() != 0.0;
        } else {
            // 字符串非空为真。
            value = !v.toString().isEmpty();
        }
        // 应用取反。
        return negate ? !value : value;
    }

    /**
     * 把任意对象转成字符串；null → 空串。
     */
    private static String stringOf(Object o) {
        // null 统一输出空串，模板里不会出现 "null" 字样。
        return o == null ? "" : o.toString();
    }

    /**
     * HTML 转义：& < > " '，防止把用户输入（例如本地路径）当 HTML 执行。
     */
    public static String escapeHtml(String s) {
        // 空值直接返回空串。
        if (s == null || s.isEmpty()) {
            // 无需转义。
            return "";
        }
        // 预分配容量减少扩容。
        StringBuilder b = new StringBuilder(s.length() + 16);
        // 逐字符替换。
        for (int i = 0; i < s.length(); i++) {
            // 当前字符。
            char c = s.charAt(i);
            // 分支处理 5 个危险字符。
            switch (c) {
                case '&':
                    // & 必须最先转义，否则会把后面生成的实体再转一次。
                    b.append("&amp;");
                    // 处理下一个字符。
                    break;
                case '<':
                    // 小于号会开启标签。
                    b.append("&lt;");
                    // 处理下一个字符。
                    break;
                case '>':
                    // 大于号用于闭合标签。
                    b.append("&gt;");
                    // 处理下一个字符。
                    break;
                case '"':
                    // 双引号会跳出属性值。
                    b.append("&quot;");
                    // 处理下一个字符。
                    break;
                case '\'':
                    // 单引号同理。
                    b.append("&#39;");
                    // 处理下一个字符。
                    break;
                default:
                    // 普通字符原样输出。
                    b.append(c);
            }
        }
        // 返回转义结果。
        return b.toString();
    }
}
