set pagination off
set print elements 0
set args --export-video probe_test.mp4 exp_out.mp4 60 10
break xu_spawn
commands
silent
printf "SPAWN flags=%d\n", $r8d
output *(wchar_t*)$rcx
printf "\n"
continue
end
break CreateFileW
commands
silent
output *(wchar_t*)$rcx
printf "\n"
continue
end
run
quit
