set pagination off
python
import gdb
names = ['xu_ui_create','xu_ui_layout','xu_ui_labels','xu_ui_loop','xu_ui_wndproc','xu_ui_center',
         'xu_status_refresh','xu_status_text','xu_ui_create_from_table','xu_ui_paint_canvas']
class Trace(gdb.Breakpoint):
    def __init__(self, name):
        super().__init__(name, internal=True)
    def stop(self):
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
sp = int(gdb.parse_and_eval('$sp'))
data = inf.read_memory(sp, 8*24).tobytes()
print('==== STACK ====', flush=True)
for i in range(24):
    v = int.from_bytes(data[i*8:(i+1)*8], 'little')
    try:
        sym = gdb.execute('info symbol 0x%x' % v, to_string=True).strip()
    except Exception:
        sym = '?'
    print('  [%2d] 0x%016x  %s' % (i, v, sym), flush=True)
print('==== RIP ====', flush=True)
print(gdb.execute('info symbol $rip-1', to_string=True).strip(), flush=True)
end
quit
