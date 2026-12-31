.global atan2
.type atan2,@function
atan2:
	endbr32
	fldl 4(%esp)
	fldl 12(%esp)
	fpatan
	fstpl 4(%esp)
	fldl 4(%esp)
	mov 8(%esp),%eax
	add %eax,%eax
	cmp $0x00200000,%eax
	jae 1f
		# subnormal x, return x with underflow
	fsts 4(%esp)
1:	ret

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
