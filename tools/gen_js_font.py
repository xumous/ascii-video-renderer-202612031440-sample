# -*- coding: utf-8 -*-
"""生成 Node 版本内嵌的点阵字库模块（开发期工具）"""
import base64  # 把字形打包成 base64，避免 JS 里写 760 个数字
import json  # 读取字体数据
from pathlib import Path  # 路径

ROOT = Path(__file__).resolve().parents[1]  # 工程根目录
data = json.loads((ROOT / "shared" / "font_data.json").read_text(encoding="utf-8"))  # 载入
flat = bytes(b for g in data["glyphs"] for row in g for b in row)  # 48 个字形展平
js = f"""// 徐某 ASCII 视频工坊 · 点阵字库（自动生成，勿手改）
// 数据来源：font8x8（公共领域）+ 48 级亮度梯度；所有语言版本共用同一份数据，保证画面一致。
const RAMP = {json.dumps(data["ramp"], ensure_ascii=False)};  // 48 级字符梯度
const COVER = {json.dumps(data["cover"])};  // 每级墨迹覆盖率
const LUT = {json.dumps(data["lut"])};  // 256 项亮度 -> 梯度下标
const GLYPHS = Buffer.from("{base64.b64encode(flat).decode()}", "base64");  // 95×8 字节点阵
module.exports = {{ RAMP, COVER, LUT, GLYPHS }};  // 供核心引擎 require
"""
for name in ("07_node_web_js", "08_node_web_vue"):  # 两个 Node 版本共用
    out = ROOT / "versions" / name / "src" / "font.js"  # 输出路径
    out.parent.mkdir(parents=True, exist_ok=True)  # 建目录
    out.write_text(js, encoding="utf-8")  # 写文件
    print("wrote", out)  # 提示
