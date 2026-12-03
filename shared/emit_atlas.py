# -*- coding: utf-8 -*-
"""
把共享图集 blob 转写成各语言可直接编译的源码常量。
这样做的好处：所有版本运行时不依赖外部文件，单文件发布时不用带数据文件；
同时避免人工复制 4524 个 base64 字符时出现笔误。
"""
import base64
import os

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BLOB = open(os.path.join(HERE, "atlas_base64.txt"), "r", encoding="ascii").read().strip()
RAW = base64.b64decode(BLOB)
assert len(RAW) == 3391, len(RAW)

# 按 76 列折行，便于 C/Java 源码阅读；解码时忽略换行。
WRAPPED = "\n".join(BLOB[i:i + 76] for i in range(0, len(BLOB), 76))


def write(rel, text):
    path = os.path.join(ROOT, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print("wrote", rel, len(text))


# ---------- Python：base64 字符串，标准库解码 ----------
write("python-tk/src/xu_atlas_data.py", f'''# -*- coding: utf-8 -*-
"""徐某字符图集数据（自动生成，请勿手改）。

图集布局（共 3391 字节）：
  0    .. 3039 : 95 个字符 × 32 字节（4×8）alpha 蒙版，按墨量升序
  3040 .. 3134 : 95 字节字符顺序（ASCII）
  3135 .. 3390 : 256 字节亮度查找表
生成脚本：shared/gen_atlas.py + shared/emit_atlas.py
"""
import base64

# 一行 base64 包含全部图集数据；解码后正好 3391 字节，启动时校验长度防损坏。
ATLAS_BASE64 = (
{chr(10).join('    "' + BLOB[i:i + 76] + '"' for i in range(0, len(BLOB), 76))}
)

def load_blob() -> bytes:
    """解码图集并做长度断言；长度不对说明源码被破坏，直接抛异常而不是画出错误字符。"""
    data = base64.b64decode(ATLAS_BASE64)
    if len(data) != 3391:
        raise RuntimeError("图集数据损坏：期望 3391 字节，实际 %d" % len(data))
    return data
''')

# ---------- C/C++：无符号字节数组 ----------
c_bytes = ",\n".join(
    "    " + ",".join(str(b) for b in RAW[i:i + 20]) for i in range(0, len(RAW), 20)
)
write("shared/atlas_blob.h", f'''/* 徐某 ASCII 图集原始字节（自动生成，请勿手改）。
 * 布局：95*32 蒙版 + 95 字符顺序 + 256 查找表，共 3391 字节。
 * 直接以 static const 数组链进程序，运行时零文件依赖。 */
#ifndef XU_ATLAS_BLOB_H
#define XU_ATLAS_BLOB_H
#define XU_ATLAS_BLOB_SIZE 3391
static const unsigned char xu_atlas_blob[XU_ATLAS_BLOB_SIZE] = {{
{c_bytes}
}};
#endif /* XU_ATLAS_BLOB_H */
''')

# ---------- Java：base64 字符串 ----------
write("shared/AtlasData.java", f'''/** 徐某 ASCII 图集数据（自动生成，请勿手改）。布局见 shared/ascii_atlas.json。 */
public final class AtlasData {{
    /** 构造工具类实例没有意义，私有化构造器。 */
    private AtlasData() {{}}

    /** 3391 字节图集的 base64 文本；Java 端启动时解码并校验长度。 */
    public static final String BASE64 =
{chr(10).join('        "' + BLOB[i:i + 76] + '" +' for i in range(0, len(BLOB), 76))}
        "";
}}
''')

# ---------- C#：base64 字符串 ----------
write("shared/AtlasData.cs", f'''// 徐某 ASCII 图集数据（自动生成，请勿手改）。布局见 shared/ascii_atlas.json。
namespace XuMouAscii {{
    /// <summary>图集常量：3391 字节的 base64 文本，运行时解码后校验长度。</summary>
    internal static class AtlasData {{
        internal const string Base64 =
{chr(10).join('            "' + BLOB[i:i + 76] + '" +' for i in range(0, len(BLOB), 76))}
            "";
    }}
}}
''')
print("done")
