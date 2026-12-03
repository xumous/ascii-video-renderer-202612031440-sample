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
        gdb.set_convenience_variable('outp', gdb.parse_and_eval('$rdx'))
        gdb.set_convenience_variable('tg', gdb.parse_and_eval('$rcx'))
        print('basename in=[%s] out=%s' % (wstr(gdb.parse_and_eval('$rcx')), hex(int(gdb.parse_and_eval('$rdx')))), flush=True)
        return False
class TagBP(gdb.Breakpoint):
    def stop(self):
        print('at random_tag: base=[%s] target=[%s]' % (wstr(gdb.parse_and_eval('$outp')), wstr(gdb.parse_and_eval('$tg'))), flush=True)
        return False
BaseBP('xu_path_basename', internal=False)
TagBP('xu_random_tag', internal=False)
end
run
quit
