set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10 cpu
python
import gdb
def wstr(addr, n=60):
    try:
        m = gdb.selected_inferior().read_memory(addr, n*2).tobytes()
        return m.decode('utf-16-le', errors='replace').split('\x00')[0]
    except Exception as e:
        return 'ERR ' + str(e)
def addr(name):
    return int(gdb.parse_and_eval('&%s' % name))
class BaseBP(gdb.Breakpoint):
    def stop(self):
        print('ADDROF base=%x target=%x dir=%x' % (addr('xu_g_exp_base'), addr('xu_g_exp_target'), addr('xu_g_exp_dir')), flush=True)
        print('basename in=[%s] outptr=%x cap=%d' % (wstr(int(gdb.parse_and_eval('$rcx'))), int(gdb.parse_and_eval('$rdx')), int(gdb.parse_and_eval('$r8d'))), flush=True)
        return False
class CopyBP(gdb.Breakpoint):
    def stop(self):
        print('wcpy_n src=[%s] dst=%x cap=%d' % (wstr(int(gdb.parse_and_eval('$rdx'))), int(gdb.parse_and_eval('$rcx')), int(gdb.parse_and_eval('$r8d'))), flush=True)
        return False
BaseBP('xu_path_basename', internal=False)
end
run
quit
