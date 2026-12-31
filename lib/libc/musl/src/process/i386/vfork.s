.global vfork
.type vfork,@function
vfork:
	endbr32
	pop %edx
	mov $190,%eax
	int $128
	push %edx
	push %eax
	.hidden __syscall_ret
	call __syscall_ret
	pop %edx
	ret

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
