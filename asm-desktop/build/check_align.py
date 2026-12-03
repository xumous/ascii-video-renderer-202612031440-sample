# 静态检查：函数入口处栈是否按 Win64 ABI 16 字节对齐（调用前 rsp%16 == 0）
# 规则：进入函数时 rsp%16 == 8（call 压入返回地址）；
#       有栈帧 push rbp 后为 0，此后每 push 一次翻转 8；sub rsp 再减 S。
import glob, os, re


def check(path):
    lines = open(path, encoding='utf-8').read().splitlines()
    cur = None
    pushes = 0
    subv = 0
    seen_sub = False
    first_call = None
    frame = False
    report = []
    for i, ln in enumerate(lines):
        s = ln.strip()
        m = re.match(r'^(私有)?函数\s+(\w+)', s)
        if m:
            cur = m.group(2);
            pushes = 0;
            subv = 0;
            seen_sub = False;
            first_call = None;
            frame = False
            continue
        if cur is None:
            continue
        if re.match(r'^push\s+r', s):
            if s.startswith('push rbp') and pushes == 0 and not frame:
                frame = True
                continue
            pushes += 1
            continue
        if s.startswith('sub rsp,'):
            v = s.split(',')[1].split('/*')[0].strip()
            subv = int(v, 0)
            seen_sub = True
            continue
        if s.startswith('call '):
            if first_call is None:
                first_call = i + 1
                # 计算对齐
                if frame:
                    off = (8 * pushes - subv) % 16
                else:
                    off = (8 - 8 * pushes - subv) % 16
                if off != 0:
                    report.append((cur, i + 1, off, frame, pushes, subv))
            continue
        if s.startswith('ret') or s.startswith('结束函数'):
            if first_call is None and not s.startswith('结束函数'):
                first_call = i + 1  # 叶子函数无需检查
            cur = None
            continue
    return report


for f in sorted(glob.glob('src/*.S')):
    bad = check(f)
    for b in bad:
        print('%s:%d  函数 %s  调用前偏移=%d  帧=%s pushes=%d sub=%d' % (f, b[1], b[0], b[2], b[3], b[4], b[5]))
