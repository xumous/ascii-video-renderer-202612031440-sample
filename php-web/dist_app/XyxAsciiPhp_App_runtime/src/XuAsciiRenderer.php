<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 字符画渲染核心
 *
 * 本文件是 python-tk/src/xu_ascii.py 的逐行移植，必须做到“同一帧进来、同一批像素出去”，
 * 因此每一处公式都标注了与原版的对应关系，任何“顺手优化”都要先确认不影响像素值：
 *
 *   luma        = (0.2126R + 0.7152G + 0.0722B) / 255           Rec.709 亮度
 *   luma255     = round(0.2126R + 0.7152G + 0.0722B)            查表下标
 *   idx         = lookup[luma255]                               选中的字符序号
 *   wantFg      = min(1, luma + 0.26)                           前景目标亮度
 *   fg          = scaleColor(src, wantFg)                       保色相缩放
 *   cov         = coverage[idx]                                 该字符墨量
 *   bgY         = clamp((luma - cov*wantFg) / (1 - cov), 0, 1)  反推背景亮度
 *   bg          = fill ? scaleColor(src, bgY) : 黑
 *   pixel       = bg + (fg - bg) * mask/255                     按蒙版插值
 *
 * 性能说明：PHP 没有 numpy，逐像素循环只能靠“减少函数调用 + 数组下标访问”提速；
 * 输入用 unpack 一次性拆成整型数组（C 层实现），输出用字符串拼接（PHP 字符串追加是
 * 分摊 O(1)），实测 300 列 × 84 行一帧约 0.3~0.8 秒，导出属于离线任务可以接受。
 */
final class XuAsciiRenderer
{
    /** Rec.709 红色权重，与原版一致。 */
    private const WR = 0.2126;
    /** Rec.709 绿色权重。 */
    private const WG = 0.7152;
    /** Rec.709 蓝色权重。 */
    private const WB = 0.0722;
    /** 蒙版字节 → 0~1 浮点的乘数（1/255），避免每像素做除法。 */
    private const INV255 = 0.00392156862745098;

    /**
     * 把网格直接转成纯文本字符画（TXT 导出用）。
     *
     * 每个字符格输出一个 ASCII 字符，行间用 \n，末尾保留一个换行（与 Python 版一致）。
     */
    public static function textGrid(string $rgb, int $columns, int $rows): string
    {
        // 尺寸自检，避免把错误尺寸的数据导成乱码文本。
        if ($columns <= 0 || $rows <= 0 || strlen($rgb) !== $columns * $rows * 3) {
            // 空串表示失败，调用方按失败提示。
            return '';
        }
        // 图集单例。
        $atlas = XuAtlas::instance();
        /** @var string $order 95 个字符，按墨量升序。 */
        $order = $atlas->order();
        // 亮度查找表。
        $lookup = $atlas->lookup();
        // 一次性拆包成整型数组。
        $src = array_values(unpack('C*', $rgb));
        // 结果缓冲。
        $out = '';
        // 输入游标。
        $p = 0;
        // 逐行生成。
        for ($y = 0; $y < $rows; $y++) {
            // 本行字符缓冲。
            $line = '';
            // 逐列取字符。
            for ($x = 0; $x < $columns; $x++) {
                // 红通道。
                $r = $src[$p];
                // 绿通道。
                $g = $src[$p + 1];
                // 蓝通道。
                $b = $src[$p + 2];
                // 前进一个像素。
                $p += 3;
                // 亮度四舍五入成 0~255 下标。
                $luma255 = (int)round($r * self::WR + $g * self::WG + $b * self::WB);
                // 上限裁剪。
                if ($luma255 > 255) {
                    // 归 255。
                    $luma255 = 255;
                    // 下限裁剪。
                } elseif ($luma255 < 0) {
                    // 归 0。
                    $luma255 = 0;
                }
                // 用字符串下标取字符（PHP 字符串就是字节数组，ASCII 下天然一字一节）。
                $line .= $order[$lookup[$luma255]];
            }
            // 每行以换行结束。
            $out .= $line . "\n";
        }
        // 返回完整 TXT 文本。
        return $out;
    }

    /**
     * 从完整尺寸的 RGB 帧渲染字符画（图片预览用：ffmpeg 已缩放到网格，这里只做兜底）。
     *
     * 视频链路里 ffmpeg 的 scale 滤镜负责缩放，PHP 只处理“一格一像素”的网格；
     * 但万一上游给了原尺寸帧，用最近邻取平均会失真，所以这里先按格中心采样降采样。
     */
    public static function renderFrame(string $frameRgb, int $srcW, int $srcH, int $columns, bool $fill): string
    {
        // 行数按原分辨率比例算。
        $rows = self::rowCount($srcW, $srcH, $columns);
        // 算不出行数说明参数非法。
        if ($rows <= 0 || strlen($frameRgb) !== $srcW * $srcH * 3) {
            // 返回空串表示失败。
            return '';
        }
        // 已经是网格尺寸就不用再缩放，直接渲染（最常见路径）。
        if ($srcW === $columns && $srcH === $rows) {
            // 转调网格渲染。
            return self::renderGrid($frameRgb, $columns, $rows, $fill);
        }
        // 兜底降采样：按“格中心”取原图对应像素，逻辑与双线性缩放的取样点一致。
        $grid = '';
        // 逐行扫描目标网格。
        for ($y = 0; $y < $rows; $y++) {
            // 目标行中心对应的原图浮点行号。
            $sy = (int)(($y + 0.5) * $srcH / $rows);
            // 行号不能越界。
            if ($sy >= $srcH) {
                // 钳到最后一行。
                $sy = $srcH - 1;
            }
            // 逐列扫描。
            for ($x = 0; $x < $columns; $x++) {
                // 目标列中心对应的原图浮点列号。
                $sx = (int)(($x + 0.5) * $srcW / $columns);
                // 列号不能越界。
                if ($sx >= $srcW) {
                    // 钳到最后一列。
                    $sx = $srcW - 1;
                }
                // 源像素在 RGB 串中的字节偏移。
                $o = ($sy * $srcW + $sx) * 3;
                // 取三个通道拼进网格串。
                $grid .= $frameRgb[$o] . $frameRgb[$o + 1] . $frameRgb[$o + 2];
            }
        }
        // 网格拼好后走标准渲染。
        return self::renderGrid($grid, $columns, $rows, $fill);
    }

    /**
     * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
     *
     * 公式：rows = round(columns * srcH * cellW / (srcW * cellH))，最少 1 行。
     * 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行。
     */
    public static function rowCount(int $srcW, int $srcH, int $columns): int
    {
        // 参数非法（没打开视频、列数 0）时返回 0，调用方据此显示“无图像”。
        if ($srcW <= 0 || $srcH <= 0 || $columns <= 0) {
            // 0 行表示无法渲染，绝不是 1 行，避免出现空白画布被当成有效结果。
            return 0;
        }
        // 浮点计算后四舍五入，再取至少 1 行，和 Python 版 row_count 完全一致。
        return max(1, (int)round($columns * $srcH * XuConfig::CELL_W / ($srcW * XuConfig::CELL_H)));
    }

    /**
     * 把“列×行”的网格 RGB 字节渲染成字符画原始像素（rows*8 行 × columns*4 列 × RGB）。
     *
     * @param string $rgb 输入网格，长度必须正好是 columns*rows*3（ffmpeg 已经缩放好）
     * @param int $columns 列数
     * @param int $rows 行数
     * @param bool $fill 是否用同色暗光填充字符格底色
     * @return string 输出原始 RGB 字节，可直接喂给 ffmpeg 编码或写 PNG
     */
    public static function renderGrid(string $rgb, int $columns, int $rows, bool $fill): string
    {
        // 尺寸自检：上游算错行列数就立刻返回空串，让导出判定失败，而不是产出花屏视频。
        if ($columns <= 0 || $rows <= 0 || strlen($rgb) !== $columns * $rows * 3) {
            // 空串表示“渲染失败”，调用方统一按失败处理。
            return '';
        }
        // 取单例图集，下面把常用数组取到局部变量，减少属性查找开销。
        $atlas = XuAtlas::instance();
        // 3040 项蒙版字节。
        $masks = $atlas->masks();
        // 256 项亮度查找表。
        $lookup = $atlas->lookup();
        // 95 项字符墨量。
        $coverage = $atlas->coverage();
        // unpack('C*') 是 C 实现的批量拆包，比逐字节 ord() 快一个数量级。
        $src = array_values(unpack('C*', $rgb));
        // 输出缓冲区：逐行拼接，最后一次性返回。
        $out = '';
        // 输入字节游标，每读一个格子前进 3。
        $p = 0;
        // 逐字符行处理。
        for ($y = 0; $y < $rows; $y++) {
            // 本字符行每个格子的字符序号（用于定位 32 字节蒙版）。
            $idxRow = [];
            // 每格背景红。
            $bgRRow = [];
            // 每格背景绿。
            $bgGRow = [];
            // 每格背景蓝。
            $bgBRow = [];
            // 每格前景-背景的红差。
            $dRRow = [];
            // 每格绿差。
            $dGRow = [];
            // 每格蓝差。
            $dBRow = [];
            // 逐列算颜色（每格只算一次，随后复用 8 个像素行）。
            for ($x = 0; $x < $columns; $x++) {
                // 取本格 RGB（0~255 整数）。
                $r = $src[$p];
                // 绿通道。
                $g = $src[$p + 1];
                // 蓝通道。
                $b = $src[$p + 2];
                // 游标前进一个像素。
                $p += 3;
                // 0~1 亮度，除以 255 得到与 QColor.luminance 等价的浮点值。
                $luma = ($r * self::WR + $g * self::WG + $b * self::WB) / 255.0;
                // 0~255 亮度，四舍五入后作为查找表下标。
                $luma255 = (int)round($r * self::WR + $g * self::WG + $b * self::WB);
                // 裁剪上限，浮点误差可能算出 256。
                if ($luma255 > 255) {
                    // 归到 255，避免数组越界。
                    $luma255 = 255;
                    // 裁剪下限，理论上不会为负，防御性处理。
                } elseif ($luma255 < 0) {
                    // 归到 0。
                    $luma255 = 0;
                }
                // 查表得到字符序号（0~94），序号越大笔画越浓。
                $idx = $lookup[$luma255];
                // 前景目标亮度：比原色略亮，笔画才看得清（原版 +0.26）。
                $wantFg = $luma + 0.26;
                // 亮度上限 1.0，避免过曝。
                if ($wantFg > 1.0) {
                    // 钳到 1。
                    $wantFg = 1.0;
                }
                // 全黑格子：任何缩放都还是黑，直接赋 0，省掉除法（也规避 0 除）。
                if ($luma < 1e-6) {
                    // 前景黑。
                    $fr = 0;
                    // 前景黑（绿）。
                    $fgc = 0;
                    // 前景黑（蓝）。
                    $fb = 0;
                } else {
                    // 保色相缩放系数 = 目标亮度 / 当前亮度。
                    $scale = $wantFg / $luma;
                    // 三个通道同乘，色相不变。
                    $fr = $r * $scale;
                    // 绿通道。
                    $fgc = $g * $scale;
                    // 蓝通道。
                    $fb = $b * $scale;
                    // 找最大通道，用于溢出压回。
                    $peak = $fr;
                    // 绿色更大就换。
                    if ($fgc > $peak) {
                        // 记录新的峰值。
                        $peak = $fgc;
                    }
                    // 蓝色更大就换。
                    if ($fb > $peak) {
                        // 记录新的峰值。
                        $peak = $fb;
                    }
                    // 任一通道超过 255：整体等比压回，否则会先某个通道溢出导致偏色。
                    if ($peak > 255.0) {
                        // 压缩系数。
                        $k = 255.0 / $peak;
                        // 三通道同乘。
                        $fr *= $k;
                        // 绿通道。
                        $fgc *= $k;
                        // 蓝通道。
                        $fb *= $k;
                    }
                    // Python 版 astype(uint8) 是截断，这里必须同样截断，不能四舍五入。
                    $fr = (int)$fr;
                    // 绿通道截断。
                    $fgc = (int)$fgc;
                    // 蓝通道截断。
                    $fb = (int)$fb;
                }
                // 背景：勾选“背景颜色填充”时按墨量反推亮度，否则纯黑。
                if ($fill) {
                    // 该字符的墨量（0~1）。
                    $cov = $coverage[$idx];
                    // 分母 1-cov；cov 可能等于 1（极少数满格字符），用 1e-6 防除零。
                    $den = 1.0 - $cov;
                    // 下限保护，与 Python np.maximum(1e-6, 1-cov) 一致。
                    if ($den < 1e-6) {
                        // 抬到 1e-6。
                        $den = 1e-6;
                    }
                    // 平均亮度 = cov*前景 + (1-cov)*背景，解出背景亮度。
                    $bgY = ($luma - $cov * $wantFg) / $den;
                    // 背景亮度不能为负（否则会出现负色）。
                    if ($bgY < 0.0) {
                        // 钳到 0。
                        $bgY = 0.0;
                        // 也不能超过 1（否则背景比前景还亮）。
                    } elseif ($bgY > 1.0) {
                        // 钳到 1。
                        $bgY = 1.0;
                    }
                    // 全黑格子无法缩放（亮度 0），背景直接黑。
                    if ($luma < 1e-6) {
                        // 背景黑。
                        $br = 0;
                        // 背景黑（绿）。
                        $bgc = 0;
                        // 背景黑（蓝）。
                        $bb = 0;
                    } else {
                        // 背景缩放系数。
                        $scale2 = $bgY / $luma;
                        // 红通道。
                        $br = $r * $scale2;
                        // 绿通道。
                        $bgc = $g * $scale2;
                        // 蓝通道。
                        $bb = $b * $scale2;
                        // 峰值，用于溢出压回。
                        $peak2 = $br;
                        // 绿更大就换。
                        if ($bgc > $peak2) {
                            // 记录峰值。
                            $peak2 = $bgc;
                        }
                        // 蓝更大就换。
                        if ($bb > $peak2) {
                            // 记录峰值。
                            $peak2 = $bb;
                        }
                        // 超 255 时等比压回，保持色相。
                        if ($peak2 > 255.0) {
                            // 压缩系数。
                            $k2 = 255.0 / $peak2;
                            // 红通道。
                            $br *= $k2;
                            // 绿通道。
                            $bgc *= $k2;
                            // 蓝通道。
                            $bb *= $k2;
                        }
                        // 与 scaleColor 一样截断成整数。
                        $br = (int)$br;
                        // 绿通道。
                        $bgc = (int)$bgc;
                        // 蓝通道。
                        $bb = (int)$bb;
                    }
                } else {
                    // 不填充时背景恒为黑，形状与填充分支保持一致，方便统一插值。
                    $br = 0;
                    // 绿。
                    $bgc = 0;
                    // 蓝。
                    $bb = 0;
                }
                // 该字符 32 个蒙版字节的起始下标。
                $base = $idx * 32;
                // 前景与背景的差值，循环里复用，少做减法。
                $dr = $fr - $br;
                // 绿通道差值。
                $dg = $fgc - $bgc;
                // 蓝通道差值。
                $db = $fb - $bb;
                // 记下本格参数，供后续 8 个像素行复用（避免重复做浮点运算）。
                $idxRow[$x] = $base;
                // 背景红。
                $bgRRow[$x] = $br;
                // 背景绿。
                $bgGRow[$x] = $bgc;
                // 背景蓝。
                $bgBRow[$x] = $bb;
                // 红差。
                $dRRow[$x] = $dr;
                // 绿差。
                $dGRow[$x] = $dg;
                // 蓝差。
                $dBRow[$x] = $db;
            }
            // 输出本字符行的 8 个像素行：必须“先按像素行、再按格子”拼接，
            // 否则 4×8 的字符格会整块糊在一起（这是与 numpy transpose 等价的重排）。
            for ($py = 0; $py < XuConfig::CELL_H; $py++) {
                // 像素行缓冲。
                $line = '';
                // 同一像素行里逐格输出 4 个像素。
                for ($x = 0; $x < $columns; $x++) {
                    // 本格本像素行对应的蒙版起始下标（每像素行 4 字节）。
                    $mbase = $idxRow[$x] + $py * XuConfig::CELL_W;
                    // 取出本格颜色参数到局部变量，循环里少一次数组寻址。
                    $bgr = $bgRRow[$x];
                    // 背景绿。
                    $bgg = $bgGRow[$x];
                    // 背景蓝。
                    $bgb = $bgBRow[$x];
                    // 红差。
                    $dr = $dRRow[$x];
                    // 绿差。
                    $dg = $dGRow[$x];
                    // 蓝差。
                    $db = $dBRow[$x];
                    // 4 个像素（字符格宽）。
                    for ($px = 0; $px < XuConfig::CELL_W; $px++) {
                        // alpha = 蒙版字节 / 255，乘上预置倒数避免除法。
                        $a = $masks[$mbase + $px] * self::INV255;
                        // 红：bg + (fg-bg)*a，四舍五入后转字符追加；PHP 字符串追加是分摊 O(1)。
                        $line .= chr((int)($bgr + $dr * $a + 0.5));
                        // 绿通道。
                        $line .= chr((int)($bgg + $dg * $a + 0.5));
                        // 蓝通道。
                        $line .= chr((int)($bgb + $db * $a + 0.5));
                    }
                }
                // 像素行拼进总缓冲（输出是行优先的原始像素，不能有任何额外字节）。
                $out .= $line;
            }
        }
        // 返回 rows*8 × columns*4 × 3 字节的原始像素。
        return $out;
    }
}
