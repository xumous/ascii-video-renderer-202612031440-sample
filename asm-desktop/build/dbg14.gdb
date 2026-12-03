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
class ExpBP(gdb.Breakpoint):
    def stop(self):
        t = int(gdb.parse_and_eval('&xu_g_exp_target'))
        d = int(gdb.parse_and_eval('&xu_g_exp_dir'))
        b = int(gdb.parse_and_eval('&xu_g_exp_base'))
        print('ENTER target=[%s] dir=[%s] base=[%s]' % (wstr(t), wstr(d), wstr(b)), flush=True)
        return False
class ProbeBP(gdb.Breakpoint):
    def stop(self):
        t = int(gdb.parse_and_eval('&xu_g_exp_target'))
        print('probe_media enter target=[%s]' % (wstr(t),), flush=True)
        return False
class ProbeRBP(gdb.FinishBreakpoint):
    def stop(self):
        t = int(gdb.parse_and_eval('&xu_g_exp_target'))
        print('probe_media exit target=[%s]' % (wstr(t),), flush=True)
        return False
ExpBP('xu_export_run', internal=False)
ProbeBP('xu_probe_media', internal=False)
end
run
quit
