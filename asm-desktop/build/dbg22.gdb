set pagination off
python
import gdb
for n in ['WinMain','xu_ui_create','xu_ui_create_from_table','xu_ui_layout','xu_ui_labels',
          'xu_ui_loop','xu_ui_canvas_proc','xu_ui_wndproc','xu_ui_show_controls','xu_ui_center']:
    try:
        b = gdb.Breakpoint(n, internal=False)
        b.silent = True
        print('bp ' + n)
    except Exception as e:
        print('no ' + n)
end
run
echo \n==== CRASH ====\n
bt 12
info registers rip rsp rbp
quit
