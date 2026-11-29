//! Shared EL1 boot for the aarch64-sb0 runtime probes (`test/sb0_*_probe.sig`) on QEMU `virt`.
//!
//! A probe imports this file from a `comptime` block and declares
//! `pub export fn mainNative() callconv(.c) noreturn` in its root file (clear the BSS, run the checks,
//! print the PASS or FAIL marker, park). `_start` here sets the stack and FP access, installs the
//! exception vectors, turns the MMU and caches on and calls `mainNative`.
//!
//! With the MMU off every data access is Device-nGnRnE, where any unaligned access takes an alignment
//! fault. Compiled code makes unaligned accesses (byte arrays, `align(1)` data, `std.Io.Writer`
//! buffers and their memmove). QEMU 10.2 enforces the fault as real hardware does (QEMU 8.2 does
//! not): the database probe took an alignment fault (ESR 0x96000061) and, with no vectors
//! installed, looped printing nothing until the harness timed out. So `_start` maps memory before
//! calling Sig code.
//!
//! Any exception reports `SB0-PROBE-FAULT vector=... esr=... far=... elr=...` on the PL011 and parks,
//! so a fault fails the probe with its syndrome instead of a silent timeout.
//!
//! Layout (QEMU `virt` with `-m 128M`, see `test/sb0_runner.ld`): the image loads at 0x40200000,
//! the stack grows down from 0x41000000 and the fault reporter runs on its own stack below
//! 0x41100000, so a bad stack pointer still reports.

const root = @import("root");

/// PL011 UART of QEMU `virt`: data register and flag register (bit 5 = transmit FIFO full).
const uart_data: *volatile u32 = @ptrFromInt(0x0900_0000);
const uart_flags: *volatile u32 = @ptrFromInt(0x0900_0018);

/// One-level identity map with 1 GiB blocks (TCR_EL1.T0SZ 25: 39-bit addresses, 4 KiB granule, the
/// walk starts at level 1). Below 0x40000000 is Device-nGnRnE and never executable (the PL011 at
/// 0x09000000); from 0x40000000 is Normal write-back memory for the image, data and stacks. Every
/// other block is unmapped. It is initialized data, so clearing the BSS leaves it intact.
export var sb0ProbeTranslation: [512]u64 align(4096) = table: {
    var table = [_]u64{0} ** 512;
    // Block, AF, AttrIndx 0 (Device-nGnRnE), UXN and PXN.
    table[0] = 0x0000_0000 | (1 << 54) | (1 << 53) | (1 << 10) | (0 << 2) | 0b01;
    // Block, AF, inner shareable, AttrIndx 1 (Normal write-back).
    table[1] = 0x4000_0000 | (1 << 10) | (3 << 8) | (1 << 2) | 0b01;
    break :table table;
};

/// The entry point named by the SB0K header (`test/sb0_runner.ld`).
///
/// MAIR_EL1 = 0xff00 (attribute 0 = Device-nGnRnE, attribute 1 = Normal write-back). TCR_EL1 =
/// 0x803519 (T0SZ 25, write-back inner/outer walks, inner shareable, 4 KiB granule, EPD1 so TTBR1
/// walks fault). SCTLR_EL1 gains M, C and I and loses A, so Normal memory accepts unaligned
/// accesses. QEMU resets the TLBs invalid; real hardware would also need TLBI VMALLE1 first.
/// System registers that the native assembler has no name for use their generic encodings:
/// s3_0_c10_c2_0 = MAIR_EL1, s3_0_c2_c0_2 = TCR_EL1, s3_0_c2_c0_0 = TTBR0_EL1,
/// s3_0_c1_c0_0 = SCTLR_EL1.
export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ movz x0, #0x4100, lsl #16
        \\ mov sp, x0
        \\ movz x1, #0x30, lsl #16
        \\ msr cpacr_el1, x1
        \\ adrp x1, sb0ProbeVectors
        \\ add x1, x1, :lo12:sb0ProbeVectors
        \\ msr vbar_el1, x1
        \\ isb
        \\ movz x1, #0xff00
        \\ msr s3_0_c10_c2_0, x1
        \\ movz x1, #0x3519
        \\ movk x1, #0x80, lsl #16
        \\ msr s3_0_c2_c0_2, x1
        \\ adrp x1, sb0ProbeTranslation
        \\ add x1, x1, :lo12:sb0ProbeTranslation
        \\ msr s3_0_c2_c0_0, x1
        \\ dsb sy
        \\ isb
        \\ mrs x1, s3_0_c1_c0_0
        \\ movz x2, #0x1007
        \\ orr x1, x1, x2
        \\ movz x2, #0x2
        \\ eor x1, x1, x2
        \\ msr s3_0_c1_c0_0, x1
        \\ isb
        \\ bl %[main]
        \\ b .
        :
        : [main] "S" (&root.mainNative),
        : .{ .memory = true });
}

/// The 16 EL1 vectors, 128 bytes each. Every entry passes its offset in x0, moves to the fault stack
/// and branches to the reporter. The table is a naked function so only inline asm is needed (the
/// native assembler takes no section or alignment directives). The text is built without std.fmt:
/// formatting it at comptime still put std.Io.Writer code, with a call to memmove, in the image, and
/// the ReleaseSafe probes (built with -fno-compiler-rt) do not all provide memmove.
const vector_table = table: {
    const hex = "0123456789abcdef";
    var text: []const u8 = "";
    for (0..16) |index| {
        const offset = index * 0x80;
        const digits = [_]u8{ hex[offset >> 8], hex[(offset >> 4) & 0xf], hex[offset & 0xf] };
        text = text ++ " movz x0, #0x" ++ digits ++ "\n" ++
            " movz x1, #0x4110, lsl #16\n mov sp, x1\n b %[fault]\n" ++ (" nop\n" ** 28);
    }
    break :table text;
};

export fn sb0ProbeVectors() align(2048) callconv(.naked) noreturn {
    asm volatile (vector_table
        :
        : [fault] "S" (&sb0ProbeFault),
    );
}

fn putByte(byte: u8) void {
    while (uart_flags.* & 0x20 != 0) {}
    uart_data.* = byte;
}

fn putString(bytes: []const u8) void {
    for (bytes) |byte| putByte(byte);
}

fn putHex(label: []const u8, value: u64, comptime digits: u7) void {
    putString(label);
    var shift: u7 = digits * 4;
    while (shift != 0) {
        shift -= 4;
        const digit: u8 = @truncate((value >> @as(u6, @intCast(shift))) & 0xf);
        putByte(if (digit < 10) '0' + digit else 'a' + digit - 10);
    }
}

/// Writes the fault marker with the vector offset, ESR_EL1, FAR_EL1 and ELR_EL1 (generic encodings
/// s3_0_c5_c2_0, s3_0_c6_c0_0 and s3_0_c4_c0_1), then parks. Uses only aligned 32-bit UART stores
/// and byte loads, so it also works if the MMU is still off.
export fn sb0ProbeFault(vector: u64) callconv(.c) noreturn {
    const esr = asm volatile ("mrs %[r], s3_0_c5_c2_0"
        : [r] "=r" (-> u64),
    );
    const far = asm volatile ("mrs %[r], s3_0_c6_c0_0"
        : [r] "=r" (-> u64),
    );
    const elr = asm volatile ("mrs %[r], s3_0_c4_c0_1"
        : [r] "=r" (-> u64),
    );
    putHex("\nSB0-PROBE-FAULT vector=0x", vector, 3);
    putHex(" esr=0x", esr, 16);
    putHex(" far=0x", far, 16);
    putHex(" elr=0x", elr, 16);
    putByte('\n');
    while (true) asm volatile ("wfe");
}
