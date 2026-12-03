set pagination off
break xu_engine_resample
run
printf "hit1 src=%p dst=%p srcN=%d\n", $rcx, $r9, $r8d
continue
printf "hit2 src=%p dst=%p srcN=%d\n", $rcx, $r9, $r8d
continue
printf "hit3 src=%p dst=%p srcN=%d\n", $rcx, $r9, $r8d
continue
printf "hit4 src=%p dst=%p srcN=%d\n", $rcx, $r9, $r8d
continue
quit
