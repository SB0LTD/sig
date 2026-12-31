.global vfork
.type vfork,@function
vfork:
	endbr64
	pop %rdx
	mov $0x4000003a,%eax /* SYS_vfork */
	syscall
	push %rdx
	mov %rax,%rdi
	.hidden __syscall_ret
	jmp __syscall_ret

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
