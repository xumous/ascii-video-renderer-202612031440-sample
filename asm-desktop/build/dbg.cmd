set pagination off
run
echo \n---- all registers ----\n
info registers rax rbx rcx rdx rsi rdi r8 r9 r10 r11 rsp rbp rip
echo \n---- fault address ----\n
print $_siginfo._sifields._sigfault.si_addr
echo \n---- code at rip ----\n
x/3i $rip
echo \n---- stack args ----\n
x/8gx $rbp+8
quit
