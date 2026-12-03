set pagination off
run
echo \n---- regs ----\n
info registers rsi rdi rbx r12 r13 r14 rbp rsp rax
echo \n---- try read ----\n
x/1bx $rsi
echo \n---- mappings ----\n
info proc mappings
quit
