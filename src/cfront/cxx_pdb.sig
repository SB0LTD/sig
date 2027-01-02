//! Module `pdb` of `sig_cxx`: the records of debuggers, which the rest of this compiler knows as
//! `sig_pdb`. As cxx_opt.sig does for the optimizer.

const pdb = @import("sig_pdb");

pub const cv = pdb.cv;
pub const model = pdb.model;
pub const codeview = pdb.codeview;
pub const dwarf = pdb.dwarf;
