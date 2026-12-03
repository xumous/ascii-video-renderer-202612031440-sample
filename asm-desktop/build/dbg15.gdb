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
class DirBP(gdb.Breakpoint):
    def stop(self):
        print('dirname in=%s out=%s' % (wstr(int(gdb.parse_and_eval('$rcx'))), wstr(int(gdb.parse_and_eval('$rdx')))), flush=True)
        return False
class DexBP(gdb.Breakpoint):
    def stop(self):
        print('dir_exists arg=[%s]  dir=[%s] base=[%s] target=[%s]' % (wstr(int(gdb.parse_and_eval('$rcx'))), wstr(addr('xu_g_exp_dir')), wstr(addr('xu_g_exp_base')), wstr(addr('xu_g_exp_target'))), flush=True)
        return False
class BaseBP(gdb.Breakpoint):
    def stop(self):
        print('basename in=[%s]' % (wstr(int(gdb.parse_and_eval('$rcx'))),), flush=True)
        return False
DirBP('xu_path_dirname', internal=False)
DexBP('xu_dir_exists', internal=False)
BaseBP('xu_path_basename', internal=False)
end
run
quit
