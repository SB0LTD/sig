.global __restore
.hidden __restore
.type __restore,@function
__restore:
	popl %eax
	movl $119, %eax
	int $0x80

.global __restore_rt
.hidden __restore_rt
.type __restore_rt,@function
__restore_rt:
	movl $173, %eax
	int $0x80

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
