set pagination off
break xu_engine_resample
run
delete 1
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
stepi
echo \n---- after prologue ----\n
info registers rbx rbp rsp
watch $rbx
continue
echo \n---- rbx changed ----\n
info registers rbx rip
x/3i $rip-8
quit
