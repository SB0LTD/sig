.global __set_thread_area
.hidden __set_thread_area
.type   __set_thread_area,@function
__set_thread_area:
	hint #34 // bti c
	msr tpidr_el0,x0
	mov w0,#0
	ret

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
