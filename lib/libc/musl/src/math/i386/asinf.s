.global asinf
.type asinf,@function
asinf:
	endbr32
	flds 4(%esp)
	mov 4(%esp),%eax
	add %eax,%eax
	cmp $0x01000000,%eax
	jb 1f
	fld %st(0)
	fld1
	fsub %st(0),%st(1)
	fadd %st(2)
	fmulp
	fsqrt
	fpatan
	fstps 4(%esp)
	flds 4(%esp)
	ret
		# subnormal x, return x with underflow
1:	fld %st(0)
	fmul %st(1)
	fstps 4(%esp)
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
