.intel_syntax noprefix
.macro 整型 名字, 大小
\名字: .long \大小
.endm
.macro 如果为零 标签
  jz \标签
.endm
.text
.globl testme
testme:
  整型 变量A, 7
  xor eax, eax
  如果为零 完成
  mov eax, 1
完成:
  ret
