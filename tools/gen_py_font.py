# -*- coding: utf-8 -*-
"""把 shared/font_data.json 转成各语言可直接内嵌的常量文件（开发期工具）"""
import json  # 读取字体数据
from pathlib import Path  # 路径处理

ROOT = Path(__file__).resolve().parents[1]  # 工程根目录
data = json.loads((ROOT / "shared" / "font_data.json").read_text(encoding="utf-8"))  # 载入数据
py = ROOT / "versions" / "01_python_tk" / "src" / "xyx_font.py"  # Python 版本输出
py.parent.mkdir(parents=True, exist_ok=True)  # 确保目录存在

lines = []  # 输出行
lines.append("# -*- coding: utf-8 -*-")  # 声明编码
lines.append('"""徐某 ASCII 视频工坊 · 点阵字库（自动生成，勿手改）"""')  # 模块说明
lines.append("RAMP = " + repr(data["ramp"]))  # 48 级字符梯度
lines.append("COVER = " + repr(tuple(data["cover"])))  # 每级覆盖率
lines.append("LUT = " + repr(tuple(data["lut"])))  # 256 项亮度查找表
lines.append("GLYPHS = bytes([")  # 48 个字形，每个 8x4 透明度，拼成扁平字节串
flat = []  # 扁平字节
for g in data["glyphs"]:  # 遍历字形
    for row in g:  # 每行 4 个透明度
        flat.extend(row)  # 追加
for i in range(0, len(flat), 16):  # 每行 16 字节，便于阅读
    lines.append("    " + ",".join(str(b) for b in flat[i:i + 16]) + ",")  # 写一行
lines.append("])")  # 收尾
py.write_text("\n".join(lines) + "\n", encoding="utf-8")  # 写文件
print("python font module ->", py)  # 提示
print("ramp:", data["ramp"])  # 打印梯度
