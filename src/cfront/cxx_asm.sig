//! Module `assembler` of `sig_cxx`: zpm's C++ front end knows the assembler by that name, the rest
//! of this compiler as `sig_asm`. As cxx_opt.sig does for the optimizer.

const assembler = @import("sig_asm");

pub const inline_asm = assembler.inline_asm;
pub const constraints = assembler.constraints;
pub const Target = assembler.Target;
pub const Arch = assembler.Arch;
pub const Format = assembler.Format;
pub const Diag = assembler.Diag;
pub const Error = assembler.Error;
