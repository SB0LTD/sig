.global atan2l
.type atan2l,@function
atan2l:
	endbr32
	fldt 4(%esp)
	fldt 16(%esp)
	fpatan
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
