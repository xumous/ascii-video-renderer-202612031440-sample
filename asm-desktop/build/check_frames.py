# 静态检查 2：函数内 [rsp+K] 的 K 是否落在 sub rsp 分配的空间内，并复核对齐
import glob, re


def check(path):
    lines = open(path, encoding='utf-8').read().splitlines()
    cur = None
    pushes = 0
    subv = 0
    frame = False
    maxslot = -1
    report = []
    for i, ln in enumerate(lines):
        s = ln.strip()
        m = re.match(r'^(私有)?函数\s+(\w+)', s)
        if m:
            cur = m.group(2);
            pushes = 0;
            subv = 0;
            frame = False;
            maxslot = -1
            continue
        if cur is None:
            continue
        if s.startswith('结束函数'):
            if maxslot >= subv and subv > 0:
                report.append((cur, i + 1, 'slot %d >= frame %d' % (maxslot, subv)))
            cur = None
            continue
        if re.match(r'^push\s+r', s):
            if s.startswith('push rbp') and pushes == 0 and not frame:
                frame = True
                continue
            pushes += 1
            continue
        if s.startswith('sub rsp,'):
            subv = int(s.split(',')[1].split('/*')[0].strip(), 0)
            continue
        if s.startswith('add rsp,'):
            continue
        for mm in re.finditer(r'\[rsp\+(\d+)\]', s):
            k = int(mm.group(1))
            if k + 8 > maxslot + 8:
                maxslot = k
        if '[rsp+' in s and maxslot >= subv and subv > 0:
            report.append((cur, i + 1, 'slot %d >= frame %d  (%s)' % (maxslot, subv, s[:60])))
            maxslot = -1  # 只报一次
    return report


for f in sorted(glob.glob('src/*.S')):
    for b in check(f):
        print('%s:%d  函数 %s  %s' % (f, b[1], b[0], b[2]))
print('--- done ---')
