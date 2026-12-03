set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10 cpu
python
import gdb
def wstr(addr, n=60):
    try:
        m = gdb.selected_inferior().read_memory(int(addr), n*2).tobytes()
        return m.decode('utf-16-le', errors='replace').split('\x00')[0]
    except Exception as e:
        return 'ERR ' + str(e)
class BaseBP(gdb.Breakpoint):
    def stop(self):
        gdb.set_convenience_variable('tg', gdb.parse_and_eval('$rcx'))
        print('basename in=[%s]' % (wstr(gdb.parse_and_eval('$rcx')),), flush=True)
        gdb.execute('watch *(char*)$tg')
        return False
class WatchDone(gdb.Breakpoint):
    pass
end
run
echo \n==== WATCH HIT ====\n
info registers rip
bt 8
x/2i $rip-4
quit
