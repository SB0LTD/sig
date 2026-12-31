.global atan2f
.type atan2f,@function
atan2f:
	endbr32
	flds 4(%esp)
	flds 8(%esp)
	fpatan
	fstps 4(%esp)
	flds 4(%esp)
	mov 4(%esp),%eax
	add %eax,%eax
	cmp $0x01000000,%eax
	jae 1f
		# subnormal x, return x with underflow
	fld %st(0)
	fmul %st(1)
	fstps 4(%esp)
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
