.global llrintl
.type llrintl,@function
llrintl:
	endbr64
	fldt 8(%esp)
	fistpll 8(%esp)
	mov 8(%esp),%rax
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
