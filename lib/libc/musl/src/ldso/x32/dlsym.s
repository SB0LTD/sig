.text
.global dlsym
.hidden __dlsym
.type dlsym,@function
dlsym:
	endbr64
	mov (%rsp),%rdx
	jmp __dlsym

/* Indirect branches to this object reach only instructions that allow it. */
.section .note.gnu.property,"a",@note
	.p2align 2
	.long 4
	.long 12
	.long 5
	.asciz "GNU"
	.long 0xc0000002
	.long 4
	.long 1
