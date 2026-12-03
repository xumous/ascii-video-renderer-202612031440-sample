set pagination off
run
echo \n==== CRASH ====\n
bt 20
info registers rip rcx rdx r8 r9 rsp rbp
x/6i $rip-8
quit
