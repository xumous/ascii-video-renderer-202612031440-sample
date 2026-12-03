set pagination off
break xu_ui_labels
run
watch *(long*)$rsp
continue
echo \n==== WATCH TRIGGER ====\n
info registers rip rsp rbp rbx rcx rdx r8 r9
bt 6
x/4i $rip-4
quit
