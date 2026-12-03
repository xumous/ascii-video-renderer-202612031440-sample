set pagination off
python
import gdb
names = ['xu_ui_create','xu_ui_loop']
class Trace(gdb.Breakpoint):
    def __init__(self, name):
        super().__init__(name, internal=True)
    def stop(self):
        print('HIT ' + self.location, flush=True)
        return False
for n in names:
    try:
        Trace(n)
    except Exception:
        pass
end
run
python
import gdb
inf = gdb.selected_inferior()
rip = int(gdb.parse_and_eval('$rip'))
rbp = int(gdb.parse_and_eval('$rbp'))
rsp = int(gdb.parse_and_eval('$sp'))
def sym(v):
    try:
        return gdb.execute('info symbol 0x%x' % v, to_string=True).strip()
    except Exception:
        return '?'
print('RIP 0x%x  %s' % (rip, sym(rip-1)), flush=True)
print('RBP 0x%x  RSP 0x%x' % (rbp, rsp), flush=True)
p = rbp
for i in range(8):
    try:
        d = inf.read_memory(p, 16).tobytes()
        nxt = int.from_bytes(d[0:8], 'little')
        ret = int.from_bytes(d[8:16], 'little')
        print('  frame %d rbp=0x%x next=0x%x ret=0x%x %s' % (i, p, nxt, ret, sym(ret)), flush=True)
        if nxt <= p:
            break
        p = nxt
    except Exception as e:
        print('  read fail at 0x%x: %s' % (p, e), flush=True)
        break
end
quit
