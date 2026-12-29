//! How a program for AVR starts when no C library does it: at the first vector the processor jumps
//! to `_start`, which makes the register that is always zero and the stack, brings the variables
//! from the program memory to the RAM, clears those that begin as zeros, and calls `main`. After
//! that the processor waits forever with interrupts off.
//!
//! The linker defines `__stack` (the last address of the RAM), `__data_start`, `__data_end`,
//! `__data_load_start`, `__bss_start` and `__bss_end`. Handlers of interrupts are functions with
//! the names `__vector_1`, `__vector_2` and so on, and the calling convention `.avr_signal`:
//!
//!     export fn __vector_16() callconv(.avr_signal) void { ... }

const builtin = @import("builtin");
const cpu = &builtin.cpu;
const root = @import("root");

comptime {
    @export(&run, .{ .name = "__sig_avr_main", .visibility = .hidden });
    @export(&_start, .{ .name = "_start" });
}

/// Reads a byte of the program memory at Z (and RAMPZ) into r0 and goes to the next one.
const read = if (cpu.has(.avr, .elpmx))
    \\ elpm r0, Z+
    \\
else if (cpu.has(.avr, .elpm))
    \\ elpm
    \\ adiw r30, 1
    \\ in r24, 0x3b
    \\ adc r24, r1
    \\ out 0x3b, r24
    \\
else if (cpu.has(.avr, .lpmx))
    \\ lpm r0, Z+
    \\
else
    \\ lpm
    \\ adiw r30, 1
    \\
;
const far = cpu.has(.avr, .elpm);

fn _start() callconv(.naked) noreturn {
    asm volatile (
        // SREG, and the stack.
        \\ clr r1
        \\ out 0x3f, r1
        \\ ldi r28, lo8(__stack)
        \\ ldi r29, hi8(__stack)
        \\
    ++ (if (cpu.has(.avr, .smallstack)) "" else " out 0x3e, r29\n") ++
        \\ out 0x3d, r28
        \\ ldi r30, lo8(__data_load_start)
        \\ ldi r31, hi8(__data_load_start)
        \\
    ++ (if (far) " ldi r24, hh8(__data_load_start)\n out 0x3b, r24\n" else "") ++
        \\ ldi r26, lo8(__data_start)
        \\ ldi r27, hi8(__data_start)
        \\ ldi r25, hi8(__data_end)
        \\ rjmp 2f
        \\1:
        \\
    ++ read ++
        \\ st X+, r0
        \\2:
        \\ cpi r26, lo8(__data_end)
        \\ cpc r27, r25
        \\ brne 1b
        \\
    ++ (if (far) " out 0x3b, r1\n" else "") ++
        \\ ldi r26, lo8(__bss_start)
        \\ ldi r27, hi8(__bss_start)
        \\ ldi r25, hi8(__bss_end)
        \\ rjmp 4f
        \\3:
        \\ st X+, r1
        \\4:
        \\ cpi r26, lo8(__bss_end)
        \\ cpc r27, r25
        \\ brne 3b
        \\
    ++ (if (cpu.has(.avr, .jmpcall)) " call __sig_avr_main\n" else " rcall __sig_avr_main\n") ++
        \\ cli
        \\5:
        \\ rjmp 5b
    );
}

fn run() callconv(.c) void {
    const result = root.main();
    switch (@typeInfo(@TypeOf(result))) {
        .error_union => _ = result catch |err| @panic(@errorName(err)),
        else => {},
    }
}
