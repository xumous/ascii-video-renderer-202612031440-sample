set pagination off
run
echo \n---- regs ----\n
info registers rcx rdx r12 r13 r14 rsi
echo \n---- codec entry ----\n
x/12gx $rsi
echo \n---- mime ptr ----\n
x/1gx $rsi+56
quit
