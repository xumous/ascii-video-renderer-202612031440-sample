import com.xumou.ascii.XuMouAsciiEngine;

import java.io.DataOutputStream;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.List;

/**
 * 跨语言一致性校验的 Java 侧驱动（不参与 APK 构建）。
 * <p>
 * 用法：java -cp out Harness &lt;grid.txt&gt; &lt;out.bin&gt; &lt;out.txt&gt; &lt;fill 0/1&gt;
 * <p>
 * grid.txt 每行是 "r,g,b" 三元组，共 rows 行、cols 列；
 * 输出 out.bin 为 renderGrid 产生的 ARGB 像素（大端 int），out.txt 为 textOfGrid 的文本。
 * Python 侧（python-tk/src/xu_ascii.py 的 render_grid / text_art_grid）用同一份 grid
 * 计算期望结果，两者逐像素比较，即可证明“算法与图集完全一致”。
 */
public final class Harness {

    /**
     * 工具类，禁止实例化。
     */
    private Harness() {
    }

    /**
     * 入口。
     */
    public static void main(String[] args) throws Exception {
        // 读取网格文本。
        List<String> lines = Files.readAllLines(Paths.get(args[0]), StandardCharsets.UTF_8);
        // 去掉末尾空行。
        while (!lines.isEmpty() && lines.get(lines.size() - 1).trim().isEmpty()) {
            lines.remove(lines.size() - 1);
        }
        // 行数 = 字符行数。
        int rows = lines.size();
        // 列数 = 第一行的三元组个数。
        String[] first = lines.get(0).split(",");
        // 每行 3 个值一组。
        int cols = first.length / 3;
        // 网格像素（ARGB）。
        int[] grid = new int[cols * rows];
        // 逐行解析。
        for (int y = 0; y < rows; y++) {
            // 拆成整数。
            String[] parts = lines.get(y).split(",");
            // 逐列。
            for (int x = 0; x < cols; x++) {
                // 红。
                int r = Integer.parseInt(parts[x * 3].trim());
                // 绿。
                int g = Integer.parseInt(parts[x * 3 + 1].trim());
                // 蓝。
                int b = Integer.parseInt(parts[x * 3 + 2].trim());
                // 打包成不透明 ARGB。
                grid[y * cols + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        // 是否填充背景。
        boolean fill = args.length > 3 && "1".equals(args[3]);
        // 调用与 Android 端完全相同的方法。
        int[] out = XuMouAsciiEngine.renderGrid(grid, cols, rows, fill);
        // 写二进制像素结果。
        try (DataOutputStream dos = new DataOutputStream(new FileOutputStream(args[1]))) {
            // 逐像素写 int（大端，与 Python 的 >I 对应）。
            for (int v : out) {
                dos.writeInt(v);
            }
        }
        // 写文本结果。
        Files.write(Paths.get(args[2]),
                XuMouAsciiEngine.textOfGrid(grid, cols, rows).getBytes(StandardCharsets.UTF_8));
        // 粗略测一次性能：连续渲染 100 帧，输出每帧平均毫秒数（用于确认浮点插值不会拖垮 24fps）。
        long t0 = System.nanoTime();
        for (int i = 0; i < 100; i++) {
            XuMouAsciiEngine.renderGrid(grid, cols, rows, fill);
        }
        double msPerFrame = (System.nanoTime() - t0) / 1e6 / 100;
        // 打印尺寸与耗时，便于人工确认。
        System.out.println("cols=" + cols + " rows=" + rows
                + " out=" + (cols * XuMouAsciiEngine.CELL_W) + "x" + (rows * XuMouAsciiEngine.CELL_H)
                + " pixels=" + out.length + String.format(" avg=%.3fms/frame(小网格)", msPerFrame));
    }
}
