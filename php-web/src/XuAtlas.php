<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 图集解码器
 *
 * 知识背景（SPEC 第 2 节）：
 *   图集是 95 个可打印 ASCII 字符在 4×8 像素上的 alpha 蒙版，由“6 倍超采样 + LANCZOS
 *   缩到 4×8”生成；字符按墨量（alpha 均值，叫 coverage）升序排列，因此字符序号越大
 *   笔画越浓。渲染时用“亮度 → 字符序号”的 256 项查找表挑字符，再用 coverage 反推底色。
 *
 * 为什么做成单例：一张图集 3391 字节，解码一次就够；后端导出时要渲染成千上万帧，
 * 每帧重新 unpack 数组会白白浪费 CPU。
 */
final class XuAtlas
{
    /** 单例实例；null 表示还没解码。 */
    private static ?XuAtlas $instance = null;

    /** 3040 个 0~255 的蒙版字节，按字符序号顺序平铺（每字符 32 字节）。 */
    private array $masks;

    /** 95 个字符的排序结果，直接用下标取字符。 */
    private string $order;

    /** 256 项亮度查找表，下标 0~255 → 字符序号。 */
    private array $lookup;

    /** 每个字符的墨量（0~1 浮点），用于计算背景色。 */
    private array $coverage;

    /** 私有构造：外部只能通过 instance() 拿单例。 */
    private function __construct()
    {
        // base64 解码图集；第二个参数 true 表示严格模式，坏字符直接返回 false。
        $raw = base64_decode(XuAtlasData::BLOB_BASE64, true);
        // 长度不对说明常量被改坏了，直接抛出可读错误，而不是后面算出花屏。
        if ($raw === false || strlen($raw) !== 3391) {
            // 3391 = 95×4×8 + 95 + 256，与 SPEC 完全一致。
            throw new RuntimeException('ASCII 图集数据损坏：长度应为 3391 字节');
        }
        // 前 3040 字节是蒙版：unpack('C*') 得到 1 起下标的整型数组，用 array_values 重排成 0 起。
        $this->masks = array_values(unpack('C*', substr($raw, 0, XuConfig::GLYPH_COUNT * XuConfig::CELL_W * XuConfig::CELL_H)));
        // 接下来 95 字节是排序后的字符顺序，原样保存成字符串即可按偏移取字符。
        $this->order = substr($raw, XuConfig::GLYPH_COUNT * XuConfig::CELL_W * XuConfig::CELL_H, XuConfig::GLYPH_COUNT);
        // 最后 256 字节是亮度查找表，同样重排成 0 起下标。
        $this->lookup = array_values(unpack(
            'C*',
            substr($raw, XuConfig::GLYPH_COUNT * XuConfig::CELL_W * XuConfig::CELL_H + XuConfig::GLYPH_COUNT)
        ));
        // 逐字符计算墨量：32 个蒙版字节求和 / (32*255)，与 Python 版 _MASKS.mean() 等价。
        $this->coverage = [];
        // 每字符 32 像素，循环 95 次。
        for ($g = 0; $g < XuConfig::GLYPH_COUNT; $g++) {
            // 该字符蒙版在平铺数组里的起始下标。
            $base = $g * 32;
            // 累加 32 个像素的 alpha 值。
            $sum = 0;
            // 内层循环只做整数加法，很快。
            for ($i = 0; $i < 32; $i++) {
                // 直接读数组，避免函数调用。
                $sum += $this->masks[$base + $i];
            }
            // 除以 32*255 得到 0~1 的覆盖率。
            $this->coverage[$g] = $sum / 8160.0;
        }
    }

    /** 取单例；第一次调用时完成解码。 */
    public static function instance(): self
    {
        // 懒加载：只有真正要渲染时才付解码成本。
        if (self::$instance === null) {
            // new self 在类内部可以直接调用私有构造。
            self::$instance = new self();
        }
        // 返回复用的实例。
        return self::$instance;
    }

    /** 蒙版平铺数组（3040 项）。 */
    public function masks(): array
    {
        // 返回引用语义的数组（PHP 数组是值语义，这里为了性能由调用方一次性取走）。
        return $this->masks;
    }

    /** 字符顺序字符串（95 个字符）。 */
    public function order(): string
    {
        // 直接返回字符串，按 $order[$idx] 取下标的字符。
        return $this->order;
    }

    /** 亮度查找表（256 项）。 */
    public function lookup(): array
    {
        // 下标为 0~255 的亮度，值为字符序号。
        return $this->lookup;
    }

    /** 每个字符的墨量数组（95 项浮点）。 */
    public function coverage(): array
    {
        // 供渲染器反推背景亮度使用。
        return $this->coverage;
    }

    /** 按 0~255 亮度取字符序号；越界自动裁剪，绝不抛异常。 */
    public function glyphForLuma(int $luma255): int
    {
        // 亮度低于 0 按 0 处理（浮点误差或调用方传负数）。
        if ($luma255 < 0) {
            // 归零，保证数组下标合法。
            $luma255 = 0;
            // 亮度高于 255 按 255 处理。
        } elseif ($luma255 > 255) {
            // 裁剪到上限。
            $luma255 = 255;
        }
        // 查表得到字符序号。
        return $this->lookup[$luma255];
    }
}
