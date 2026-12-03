set pagination off
python
import gdb
names = ['xu_ui_create','xu_ui_layout','xu_ui_labels','xu_ui_loop','xu_ui_wndproc','xu_ui_center','xu_status_refresh','xu_status_text']
class Trace(gdb.Breakpoint):
    def __init__(self, name):
        super().__init__(name, internal=True)
        self.name = name
    def stop(self):
        return False
for n in names:
    try:
        Trace(n)
    except Exception:
        pass
end
run
echo \n==== SYMBOLS ====\n
info symbol 0x7ff7c6d5c2fe
echo \n
info symbol 0x7ff7c6d514ca
echo \n==== near rip ====\n
info symbol $rip-1
quit
