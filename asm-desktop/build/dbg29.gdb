set pagination off
break xu_ui_labels
run
python
import gdb
def sym(v):
    try:
        return gdb.execute('info symbol 0x%x' % v, to_string=True).strip().split(' in section')[0]
    except Exception:
        return '?'
last = []
for i in range(3000):
    try:
        pc = int(gdb.parse_and_eval('$pc'))
        last.append((pc, sym(pc), gdb.execute('x/i $pc', to_string=True).strip()))
        if len(last) > 25:
            last.pop(0)
        gdb.execute('ni')
    except gdb.error as e:
        print('STOP at step %d: %s' % (i, e), flush=True)
        break
print('---- last 25 ----', flush=True)
for pc, s, ins in last:
    print('0x%x %s | %s' % (pc, s, ins), flush=True)
end
quit
