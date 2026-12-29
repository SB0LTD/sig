//! `-fstack-protector` in the self-hosted backends: which functions get a guard value between their
//! variables and the return address, checked before they return.
//!
//! A function gets one if an array of at least `Module.stack_protector` bytes is on its stack, by
//! itself or inside of another variable. (LLVM's `sspstrong` also takes every function where the
//! address of a variable is used for anything but plain access.)

const std = @import("std");
const Air = @import("../Air.sig");
const Module = @import("../Module.sig");
const Type = @import("../Type.sig");
const Zcu = @import("../Zcu.sig");

pub fn needed(zcu: *const Zcu, mod: *const Module, air: Air) bool {
    if (mod.stack_protector == 0) return false;
    for (air.instructions.items(.tag), air.instructions.items(.data)) |tag, data| switch (tag) {
        .alloc, .ret_ptr => if (holdsArray(data.ty.childType(zcu), mod.stack_protector, zcu)) return true,
        else => {},
    };
    return false;
}

fn holdsArray(ty: Type, min_size: u32, zcu: *const Zcu) bool {
    switch (ty.zigTypeTag(zcu)) {
        .array => return ty.abiSize(zcu) >= min_size,
        .optional => return holdsArray(ty.optionalChild(zcu), min_size, zcu),
        .error_union => return holdsArray(ty.errorUnionPayload(zcu), min_size, zcu),
        .@"struct", .@"union" => {
            if (ty.abiSize(zcu) < min_size or ty.containerLayout(zcu) == .@"bitpack") return false;
            const ip = &zcu.intern_pool;
            const count = switch (ip.indexToKey(ty.toIntern())) {
                .union_type => ip.loadUnionType(ty.toIntern()).field_types.len,
                else => ty.structFieldCount(zcu),
            };
            for (0..count) |i| if (holdsArray(ty.fieldType(i, zcu), min_size, zcu)) return true;
            return false;
        },
        else => return false,
    }
}
