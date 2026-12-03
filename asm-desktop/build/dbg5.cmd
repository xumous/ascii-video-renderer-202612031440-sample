set pagination off
break xu_engine_resample
run
echo \n---- locals at entry ----\n
print/d $rbp-56
x/1gx $rbp-56
x/1gx $rbp-64
x/1gx $rbp-72
x/1gx $rbp-80
x/1gx $rbp-88
echo \n---- stack args ----\n
x/5gx $rbp+48
break xu_engine.S:694
continue
info registers rbx rax
quit
