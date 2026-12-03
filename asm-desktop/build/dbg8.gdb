set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10
run
echo \n==== BT ====\n
bt 30
echo \n==== REGS ====\n
info registers rip rcx rdx r8 r9 rsp rbp
echo \n==== CODE ====\n
x/8i $rip-16
quit
