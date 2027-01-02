.text
.global __unmapself
.type   __unmapself,@function
__unmapself:
	endbr32
	movl $91,%eax
	movl 4(%esp),%ebx
	movl 8(%esp),%ecx
	int $128
	xorl %ebx,%ebx
	movl $1,%eax
	int $128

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
