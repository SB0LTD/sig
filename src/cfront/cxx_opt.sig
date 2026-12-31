//! Module `opt` of `sig_cxx`: zpm's C++ front end knows the optimizer by that name, the rest of
//! this compiler as `sig_opt`. A file belongs to one module only, so this one hands it on; the
//! types are the same.

const opt = @import("sig_opt");

pub const ir = opt.ir;
pub const cfg = opt.cfg;
pub const inliner = opt.inliner;
pub const whole = opt.whole;
pub const lto = opt.lto;
pub const cabi = opt.cabi;
pub const select = opt.select;
pub const mem2reg = opt.mem2reg;
pub const protect = opt.protect;
pub const simplify = opt.simplify;
pub const testing = opt.testing;
pub const optimize = opt.optimize;
pub const x86_lower = opt.x86_lower;
pub const avr_asm = opt.avr_asm;
pub const m68k_asm = opt.m68k_asm;
pub const m68k_long = opt.m68k_long;
pub const wasm = opt.wasm;
pub const arm32 = opt.arm32;
pub const x86_32 = opt.x86_32;
pub const regalloc = opt.regalloc;
pub const bpf_asm = opt.bpf_asm;
pub const ubsan = opt.ubsan;
pub const coverage = opt.coverage;
pub const sanitize = opt.sanitize;
pub const prefetch = opt.prefetch;
pub const sparc64 = opt.sparc64;
pub const arm64 = opt.arm64;
pub const machine = opt.machine;
pub const fuse = opt.fuse;
pub const passes = opt.passes;
