set pagination off
python
import gdb
names = ['xu_ui_create','xu_ui_create_from_table','xu_ui_layout','xu_ui_labels','xu_ui_loop',
         'xu_ui_canvas_proc','xu_ui_wndproc','xu_atlas_init','xu_gp_init']
for n in names:
    try:
        b = gdb.Breakpoint(n, internal=True)
        class P(gdb.Breakpoint):
            pass
        print('bp set: ' + n)
    except Exception as e:
        print('bp fail %s: %s' % (n, e))
class Trace(gdb.Breakpoint):
    def __init__(self, name):
        super().__init__(name, internal=True)
        self.name = name
    def stop(self):
        print('HIT ' + self.name, flush=True)
        return False
for n in names:
    try:
        Trace(n)
    except Exception as e:
        print('trace fail %s' % n)
end
run
echo \n==== CRASH ====\n
bt 10
x/40gx $rsp
quit
