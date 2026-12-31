export fn _start() noreturn {
    const port: *volatile u8 = @ptrFromInt(0x25);
    while (true) port.* ^= 0x20;
}
