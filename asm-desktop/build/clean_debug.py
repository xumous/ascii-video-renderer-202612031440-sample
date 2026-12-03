# -*- coding: utf-8 -*-
"""删除源码里 #ifdef XU_DBG_xxx / XU_DEBUG_xxx ... #endif 的调试块。

正式构建不需要这些调试输出（它们只在排错时用 -DXU_DBG_xxx 汇编才有意义），
留着会让人误以为程序会打印这些东西。用法：
    python build/clean_debug.py src/xu_media.S src/xu_export.S ...
"""
import io
import re
import sys

# 同时兼容 XU_DBG_*（本工程用的）和 XU_DEBUG_*（历史写法）
PATTERN = re.compile(r"#ifdef XU_D(?:BG|EBUG)_[A-Z_]+\n.*?#endif\n", re.S)

for path in sys.argv[1:]:
    text = io.open(path, encoding="utf-8").read()
    new = PATTERN.sub("", text)
    io.open(path, "w", encoding="utf-8", newline="").write(new)
    print("cleaned", path, len(text) - len(new), "chars")
