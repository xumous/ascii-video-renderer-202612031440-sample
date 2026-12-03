set pagination off
break xu_ui_create
run
python
import gdb
inf = gdb.selected_inferior()
for name in ['xu_s_app_title', 'xu_s_cls_main', 'xu_s_menu_open', 'xu_s_btn_open']:
    try:
        a = int(gdb.parse_and_eval('(char*)&%s' % name))
        d = inf.read_memory(a, 80).tobytes()
        s = d.decode('utf-16-le', errors='replace').split('\x00')[0]
        print('%-16s @0x%x = [%s]' % (name, a, s), flush=True)
    except Exception as e:
        print(name, 'ERR', e, flush=True)
end
quit
