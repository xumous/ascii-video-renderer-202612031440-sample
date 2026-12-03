# -*- coding: utf-8 -*-
"""一次性工具：把 shared/atlas_blob.h 的字节数组转成 GAS 汇编数据段。"""
import re

SRC = r"d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\shared\atlas_blob.h"
DST = r"d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\src\xu_atlas_data.S"

s = open(SRC, encoding="utf-8").read()
body = s[s.index("{") + 1:s.rindex("}")]
nums = [int(x) for x in re.findall(r"\d+", body)]
assert len(nums) == 3391, len(nums)

MASK_BYTES = 95 * 32
lines = []
lines.append('/* ============================================================================')
lines.append(' * xu_atlas_data.S —— 徐某 ASCII 图集原始字节（由 shared/atlas_blob.h 机械转换，请勿手改）')
lines.append(' *')
lines.append(' * 布局（共 3391 字节，与 SPEC 第 2 节完全一致）：')
lines.append(' *   偏移 0000..3039：95 个字符 × 32 字节的 4×8 alpha 蒙版（行优先，字符 32..126）；')
lines.append(' *   偏移 3040..3134：95 字节的字符顺序（按墨量 coverage 升序，已排序）；')
lines.append(' *   偏移 3135..3390：256 字节亮度查找表（下标 = 整数亮度 0..255，值 = 字符序号）。')
lines.append(' *')
lines.append(' * 为什么用汇编数据段内嵌：目标机不允许有外部数据文件依赖，直接链进 exe 的只读段，')
lines.append(' * 加载即用；所有语言版本共用同一份字节，保证字符画逐像素一致。')
lines.append(' * ==========================================================================*/')
lines.append('    .section .rdata,"dr"          /* 放进 PE 的只读数据段（不会被执行/写入） */')
lines.append('    .globl xu_atlas_blob          /* 导出符号，供渲染引擎按基址 + 偏移取用 */')
lines.append('    .p2align 4                    /* 16 字节对齐：浮点读取与缓存行都更友好 */')
lines.append('xu_atlas_blob:')
lines.append('                              /* 每行 20 字节；左侧注释给出该行在 blob 中的偏移与含义 */')
for i in range(0, len(nums), 20):
    chunk = nums[i:i + 20]
    off = i
    if off < MASK_BYTES:
        g = off // 32
        rel = off % 32
        note = "字符 #%d（ASCII %d）蒙版第 %d..%d 字节" % (g, 32 + g, rel, rel + len(chunk) - 1)
    elif off < MASK_BYTES + 95:
        note = "字符顺序表第 %d..%d 项（按墨量升序）" % (off - MASK_BYTES, off - MASK_BYTES + len(chunk) - 1)
    else:
        note = "亮度查找表下标 %d..%d" % (off - MASK_BYTES - 95, off - MASK_BYTES - 95 + len(chunk) - 1)
    lines.append(
        "    .byte " + ",".join(str(n) for n in chunk) + "   /* %04d-%04d：%s */" % (off, off + len(chunk) - 1, note))
lines.append('    .globl xu_atlas_blob_size     /* 供自检断言“图集长度必须是 3391” */')
lines.append('    .set   xu_atlas_blob_size, 3391')
lines.append('')
open(DST, "w", encoding="utf-8", newline="\r\n").write("\n".join(lines))
print("wrote", DST, len(lines), "lines")
