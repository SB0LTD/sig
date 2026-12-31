.global __unmapself
.type   __unmapself,%function
__unmapself:
	hint #34 // bti c
	mov x8,#215 // SYS_munmap
	svc 0
	mov x8,#93 // SYS_exit
	svc 0

/* Indirect branches to this object reach only instructions that allow it. */
.section .note.gnu.property,"a",%note
	.p2align 3
	.long 4
	.long 16
	.long 5
	.asciz "GNU"
	.long 0xc0000000
	.long 4
	.long 3
	.long 0
