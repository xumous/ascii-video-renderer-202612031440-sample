set pagination off
break xu_engine_render_frame
run
echo \n---- entry args ----\n
info registers rcx rdx r8 r9
echo \n---- first bytes of frame ----\n
x/8bx $rcx
echo \n---- frame+1000 ----\n
x/4bx $rcx+6800
quit
