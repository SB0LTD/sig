.global atan2l
.type atan2l,@function
atan2l:
	endbr64
	fldt 8(%rsp)
	fldt 24(%rsp)
	fpatan
	ret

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
