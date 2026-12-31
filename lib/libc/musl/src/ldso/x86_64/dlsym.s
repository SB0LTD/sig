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
	.p2align 3
	.long 4
	.long 16
	.long 5
	.asciz "GNU"
	.long 0xc0000002
	.long 4
	.long 1
	.long 0
