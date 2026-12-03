set pagination off
break xu_ui_create
run
python
import gdb
inf = gdb.selected_inferior()
def sym(v):
    try:
        return gdb.execute('info symbol 0x%x' % v, to_string=True).strip().split(' in section')[0]
    except Exception:
        return '?'
last = []
for i in range(2000):
    try:
        pc = int(gdb.parse_and_eval('$pc'))
        last.append((pc, sym(pc)))
        if len(last) > 12:
            last.pop(0)
        gdb.execute('ni')
    except gdb.error as e:
        print('STOP at step %d: %s' % (i, e), flush=True)
        break
print('---- last 12 instructions ----', flush=True)
for pc, s in last:
    print('0x%x %s' % (pc, s), flush=True)
end
quit
