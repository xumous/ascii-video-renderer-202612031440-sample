.intel_syntax noprefix
.struct 0
.a: .space 8
.b: .space 4
.globl t2
t2:
  mov eax, .b
  ret
