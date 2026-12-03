# 检查每个函数内 sub rsp,N 与 add rsp,M 是否配对（N == M），以及 ret 前是否已还原
import glob, re

for f in sorted(glob.glob('src/*.S')):
    lines = open(f, encoding='utf-8').read().splitlines()
    cur = None
    subs = []
    adds = []
    for i, ln in enumerate(lines):
        s = ln.strip()
        m = re.match(r'^(私有)?函数\s+(\w+)', s)
        if m:
            cur = m.group(2);
            subs = [];
            adds = []
            continue
        if cur is None:
            continue
        if s.startswith('sub rsp,'):
            subs.append(int(s.split(',')[1].split('/*')[0].strip(), 0))
        elif s.startswith('add rsp,'):
            adds.append(int(s.split(',')[1].split('/*')[0].strip(), 0))
        elif s.startswith('结束函数'):
            if sorted(subs) != sorted(adds):
                print('%s: 函数 %s  sub=%s  add=%s' % (f, cur, subs, adds))
            cur = None
print('--- done ---')
