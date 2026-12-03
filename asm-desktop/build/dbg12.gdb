set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10
python
import gdb
def wstr(p, n=160):
    try:
        m = gdb.selected_inferior().read_memory(int(gdb.parse_and_eval(p)), n*2).tobytes()
        return m.decode('utf-16-le', errors='replace').split('\x00')[0]
    except Exception as e:
        return 'ERR ' + str(e)
class SpawnBP(gdb.Breakpoint):
    def stop(self):
        print('SPAWN flags=%d cmd=%s' % (int(gdb.parse_and_eval('$r8d')), wstr('$rcx')), flush=True)
        return False
class FileBP(gdb.Breakpoint):
    def stop(self):
        print('CreateFileW path=%s' % (wstr('$rcx')), flush=True)
        return False
SpawnBP('xu_spawn', internal=False)
FileBP('CreateFileW', internal=False)
end
run
quit
