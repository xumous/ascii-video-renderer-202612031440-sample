set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10 cpu
break xu_path_basename
commands
silent
printf "basename hit, rcx=%p\n", $rcx
watch *(char*)$rcx
continue
end
run
echo \n==== WATCH HIT ====\n
info registers rip rcx rdx r8
bt 6
x/6i $rip-8
quit
