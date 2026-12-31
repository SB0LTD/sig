.global dlsym
.hidden __dlsym
.type dlsym,%function
dlsym:
	hint #34 // bti c
	mov x2,x30
	b __dlsym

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
