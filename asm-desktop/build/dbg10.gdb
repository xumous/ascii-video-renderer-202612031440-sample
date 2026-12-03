set pagination off
set args --export-video probe_test.mp4 exp_out.mp4 60 10
break CreateFileW
run
echo \n==== CreateFileW hit 1 ====\n
printf "mis=%d\n", ((unsigned long)$rsp)&15
bt 4
continue
echo \n==== CreateFileW hit 2 ====\n
printf "mis=%d\n", ((unsigned long)$rsp)&15
bt 4
continue
echo \n==== CreateFileW hit 3 ====\n
printf "mis=%d\n", ((unsigned long)$rsp)&15
bt 4
continue
echo \n==== CreateFileW hit 4 ====\n
printf "mis=%d\n", ((unsigned long)$rsp)&15
bt 4
continue
quit
