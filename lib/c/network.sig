//! Sockets, names and addresses: what musl has in `src/network`.

comptime {
    _ = @import("network/common.sig");
    _ = @import("network/dns.sig");
    _ = @import("network/errors.sig");
    _ = @import("network/inet.sig");
    _ = @import("network/interfaces.sig");
    _ = @import("network/names.sig");
    _ = @import("network/resolver.sig");
    _ = @import("network/socket.sig");
}
