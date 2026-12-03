set pagination off
break xu_ui_labels
run
python
import gdb
# 计算 ret 指令地址（函数内 +155）
base = int(gdb.parse_and_eval('(char*)&xu_ui_labels'))
ret_addr = base + 155
print('ret at 0x%x' % ret_addr, flush=True)
gdb.execute('break *0x%x' % ret_addr)
end
continue
python
import gdb
inf = gdb.selected_inferior()
sp = int(gdb.parse_and_eval('$sp'))
d = inf.read_memory(sp, 8*8).tobytes()
print('STACK at ret (sp=0x%x):' % sp, flush=True)
for i in range(8):
    v = int.from_bytes(d[i*8:(i+1)*8], 'little')
    try:
        s = gdb.execute('info symbol 0x%x' % v, to_string=True).strip().split(' in section')[0]
    except Exception:
        s = '?'
    print('  [%d] 0x%016x %s' % (i, v, s), flush=True)
print('expected ret = 0x%x' % (int(gdb.parse_and_eval('(char*)&xu_ui_labels')) + 0), flush=True)
end
quit
