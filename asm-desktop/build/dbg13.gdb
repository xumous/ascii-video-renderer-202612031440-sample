set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10 cpu
python
import gdb
def wstr(p, n=120):
    try:
        m = gdb.selected_inferior().read_memory(int(gdb.parse_and_eval(p)), n*2).tobytes()
        return m.decode('utf-16-le', errors='replace').split('\x00')[0]
    except Exception as e:
        return 'ERR ' + str(e)
class UniqueBP(gdb.Breakpoint):
    def stop(self):
        print('unique_path target=[%s] out_ptr=%s' % (wstr('$rcx'), hex(int(gdb.parse_and_eval('$rdx')))), flush=True)
        return False
class MoveBP(gdb.Breakpoint):
    def stop(self):
        print('MoveFileW src=[%s] dst=[%s]' % (wstr('$rcx'), wstr('$rdx')), flush=True)
        return False
UniqueBP('xu_unique_path', internal=False)
MoveBP('MoveFileW', internal=False)
end
run
quit
