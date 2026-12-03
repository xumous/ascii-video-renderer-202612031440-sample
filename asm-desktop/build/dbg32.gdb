set pagination off
break xu_ui_labels
run
set $ra = $rsp
watch *(long*)$ra
continue
echo \n==== WATCH TRIGGER ====\n
info registers rip rsp rbp rax rbx rcx rdx r8 r9
echo \n---- ra ----\n
p/x $ra
bt 6
x/4i $rip-6
quit
