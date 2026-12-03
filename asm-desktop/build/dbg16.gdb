set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10 cpu
python
import gdb
def wstr(addr, n=120):
    try:
        m = gdb.selected_inferior().read_memory(addr, n*2).tobytes()
        return m.decode('utf-16-le', errors='replace').split('\x00')[0]
    except Exception as e:
        return 'ERR ' + str(e)
def addr(name):
    return int(gdb.parse_and_eval('&%s' % name))
class TagBP(gdb.Breakpoint):
    def stop(self):
        print('random_tag base=[%s] target=[%s] dir=[%s]' % (wstr(addr('xu_g_exp_base')), wstr(addr('xu_g_exp_target')), wstr(addr('xu_g_exp_dir'))), flush=True)
        return False
class LenBP(gdb.Breakpoint):
    def stop(self):
        print('wlen arg=[%s]' % (wstr(int(gdb.parse_and_eval('$rcx'))),), flush=True)
        return False
TagBP('xu_random_tag', internal=False)
end
run
quit
