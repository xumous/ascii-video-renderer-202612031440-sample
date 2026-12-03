set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10
break xu_spawn
run
echo \n==== at xu_spawn entry ====\n
info registers rsp rip
p/x $rsp & 15
bt 6
continue
echo \n==== second hit ====\n
info registers rsp rip
p/x $rsp & 15
bt 6
continue
quit
