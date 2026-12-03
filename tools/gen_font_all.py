# -*- coding: utf-8 -*-
"""把字体图集导出成各语言的常量文件（开发期工具）"""
import json  # 读取
from pathlib import Path  # 路径

ROOT = Path(__file__).resolve().parents[1]  # 根
d = json.loads((ROOT / "shared" / "font_data.json").read_text(encoding="utf-8"))  # 数据
flat = [b for g in d["glyphs"] for row in g for b in row]  # 48*32
cover = d["cover"]  # 覆盖率
lut = d["lut"]  # 查找表
ramp = d["ramp"]  # 梯度
ramp_c = ramp.replace("\\", "\\\\").replace('"', '\\"')  # C/C#/Java 字符串转义
ramp_vb = ramp.replace('"', '""')  # VB 用两个双引号转义


def fmt_nums(nums, per=24, indent="    "):  # 数字排版
    lines = []  # 行
    for i in range(0, len(nums), per):  # 分段
        lines.append(indent + ", ".join(str(n) for n in nums[i:i + per]) + ",")  # 一行
    return "\n".join(lines)  # 拼接


def write(path, text):  # 写文件
    p = ROOT / path  # 全路径
    p.parent.mkdir(parents=True, exist_ok=True)  # 建目录
    p.write_text(text, encoding="utf-8")  # 写
    print("wrote", p)  # 提示


# C#
write("versions/05_csharp_winforms/src/FontData.cs", f"""// 徐某 ASCII 视频工坊 · 点阵图集（自动生成，勿手改）
// 48 级梯度，每级 8x4 像素透明度；所有语言版本共用，保证画面一致。
namespace XyxAscii {{ // 命名空间
public static class XuFont {{ // 字体常量类（徐某命名）
    public const string Ramp = "{ramp_c}"; // 字符梯度
    public static readonly float[] Cover = new float[] {{ // 覆盖率
{fmt_nums([str(c) + "f" for c in cover])}
    }};
    public static readonly byte[] Lut = new byte[] {{ // 亮度查找表
{fmt_nums(lut)}
    }};
    public static readonly byte[] Glyphs = new byte[] {{ // 48×8×4 透明度
{fmt_nums(flat)}
    }};
}} }} // 结束
""")

# VB
vb_flat = ",\n".join("            " + ", ".join(str(n) for n in flat[i:i + 24]) for i in range(0, len(flat), 24))
vb_lut = ",\n".join("            " + ", ".join(str(n) for n in lut[i:i + 24]) for i in range(0, len(lut), 24))
vb_cover = ",\n".join("            " + ", ".join(str(n) for n in cover[i:i + 8]) for i in range(0, len(cover), 8))
write("versions/06_vb_winforms/src/FontData.vb", f"""' 徐某 ASCII 视频工坊 · 点阵图集（自动生成，勿手改）
' 48 级梯度，每级 8x4 像素透明度；与其它语言版本共用同一份数据。
Public Module XuFont ' 字体常量模块
    Public Const Ramp As String = "{ramp_vb}" ' 字符梯度
    Public ReadOnly Cover As Single() = New Single() {{ ' 覆盖率
{vb_cover}
    }}
    Public ReadOnly Lut As Byte() = New Byte() {{ ' 亮度查找表
{vb_lut}
    }}
    Public ReadOnly Glyphs As Byte() = New Byte() {{ ' 48×8×4 透明度
{vb_flat}
    }}
End Module ' 结束
""")

# C / C++
write("shared/font_data.h", f"""/* 徐某 ASCII 视频工坊 · 点阵图集（自动生成，勿手改）
   48 级梯度，每级 8x4 像素透明度；C 与 C++ 版本共用。 */
#ifndef XYX_FONT_DATA_H /* 防重复包含 */
#define XYX_FONT_DATA_H /* 标记 */
static const char XYX_RAMP[] = "{ramp_c}"; /* 字符梯度 */
static const float XYX_COVER[48] = {{ /* 覆盖率 */
{fmt_nums(cover, 8)}
}};
static const unsigned char XYX_LUT[256] = {{ /* 亮度查找表 */
{fmt_nums(lut, 24)}
}};
static const unsigned char XYX_GLYPHS[48 * 32] = {{ /* 48×8×4 透明度 */
{fmt_nums(flat, 24)}
}};
#endif /* XYX_FONT_DATA_H */
""")

# Java：byte 有符号，用 int[] 更直观
write("versions/02_java_swing/src/XuFont.java", f"""// 徐某 ASCII 视频工坊 · 点阵图集（自动生成，勿手改）
// 48 级梯度，每级 8x4 像素透明度；与其它语言版本共用同一份数据，保证画面一致。
final class XuFont {{ // 字体常量（包内可见）
    static final String RAMP = "{ramp_c}"; // 字符梯度
    static final float[] COVER = new float[] {{ // 覆盖率
{fmt_nums([str(c) + "f" for c in cover], 8)}
    }};
    static final int[] LUT = new int[] {{ // 亮度查找表
{fmt_nums(lut, 24)}
    }};
    static final int[] GLYPHS = new int[] {{ // 48×8×4 透明度
{fmt_nums(flat, 24)}
    }};
}} // 结束
""")
