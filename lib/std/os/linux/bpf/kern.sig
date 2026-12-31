const std = @import("../../../std.sig");
const builtin = @import("builtin");

const in_bpf_program = switch (builtin.cpu.arch) {
    .bpfel, .bpfeb => true,
    else => false,
};

pub const helpers = if (in_bpf_program) @import("helpers.sig") else struct {};

pub const BinPrm = opaque {};
pub const BTFPtr = opaque {};
pub const BpfDynPtr = opaque {};
pub const BpfRedirNeigh = opaque {};
pub const BpfSock = opaque {};
pub const BpfSockAddr = opaque {};
pub const BpfSockOps = opaque {};
pub const BpfTimer = opaque {};
pub const Cgroup = opaque {};
pub const FibLookup = opaque {};
pub const File = opaque {};
pub const Inode = opaque {};
pub const IpHdr = opaque {};
pub const Ipv6Hdr = opaque {};
pub const MapDef = opaque {};
pub const MpTcpSock = opaque {};
pub const Path = opaque {};
pub const PerfEventData = opaque {};
pub const PerfEventValue = opaque {};
pub const PidNsInfo = opaque {};
pub const SeqFile = opaque {};
pub const SkBuff = opaque {};
pub const SkMsgMd = opaque {};
pub const SkReusePortMd = opaque {};
pub const Sock = opaque {};
pub const Socket = opaque {};
pub const SockAddr = opaque {};
pub const SockOps = opaque {};
pub const SockTuple = opaque {};
pub const SpinLock = opaque {};
pub const SysCtl = opaque {};
pub const Task = opaque {};
pub const Tcp6Sock = opaque {};
pub const TcpRequestSock = opaque {};
pub const TcpSock = opaque {};
pub const TcpTimewaitSock = opaque {};
pub const TunnelKey = opaque {};
pub const Udp6Sock = opaque {};
pub const UnixSock = opaque {};
pub const XdpMd = opaque {};
pub const XfrmState = opaque {};

/// What a map is, for `Map`.
pub const MapOptions = struct {
    type: std.os.linux.BPF.MapType,
    key: ?type = null,
    value: ?type = null,
    /// 0: the kernel does not ask for it, or whoever loads the program says it.
    max_entries: u32 = 0,
    flags: u32 = 0,
    /// It stays in the BPF file system under its name.
    pinned: bool = false,
};
/// The type of a variable that libbpf makes a map of: the types of its fields say which one, their
/// values do not matter.
///
///     export var counts: kern.Map(.{ .type = .hash, .key = u32, .value = u64, .max_entries = 1024 }) linksection(".maps") = .{};
///
///     const n = kern.helpers.map_lookup_elem(counts.def(), &key);
pub fn Map(comptime options: MapOptions) type {
    // Only then is their size known to who writes the file.
    if (options.key) |T| if (@sizeOf(T) == 0) @compileError("a key without a size");
    if (options.value) |T| if (@sizeOf(T) == 0) @compileError("a value without a size");
    return extern struct {
        type: Number(@backingInt(options.type)) = none(Number(@backingInt(options.type))),
        key: Field(options.key) = none(Field(options.key)),
        value: Field(options.value) = none(Field(options.value)),
        max_entries: Number(options.max_entries) = none(Number(options.max_entries)),
        map_flags: Number(options.flags) = none(Number(options.flags)),
        pinning: Number(@intFromBool(options.pinned)) = none(Number(@intFromBool(options.pinned))),

        /// For the kernel's functions.
        pub fn def(map: *const @This()) *const MapDef {
            return @ptrCast(map);
        }

        /// A number is the length of an array.
        fn Number(comptime n: u32) type {
            return if (n == 0) void else ?*const [n]c_int;
        }
        fn Field(comptime T: ?type) type {
            return if (T) |x| ?*x else void;
        }
        fn none(comptime T: type) T {
            return if (T == void) {} else null;
        }
    };
}
