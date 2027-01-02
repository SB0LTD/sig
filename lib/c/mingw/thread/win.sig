//! What the threads use of Windows and of its C library.

const std = @import("std");

pub const HANDLE = *anyopaque;
pub const INFINITE: u32 = 0xffff_ffff;
pub const WAIT_TIMEOUT: u32 = 258;
pub const ERROR_ACCESS_DENIED: u32 = 5;
pub const TLS_OUT_OF_INDEXES: u32 = 0xffff_ffff;

/// 100 ns each, since 1601. In two halves because it is aligned like them.
pub const FileTime = extern struct {
    low: u32 = 0,
    high: u32 = 0,

    pub fn units(t: FileTime) u64 {
        return (@as(u64, t.high) << 32) | t.low;
    }
};

// Thread-local storage.
pub extern "kernel32" fn TlsAlloc() callconv(.winapi) u32;
pub extern "kernel32" fn TlsFree(u32) callconv(.winapi) c_int;
pub extern "kernel32" fn TlsGetValue(u32) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn TlsSetValue(u32, ?*const anyopaque) callconv(.winapi) c_int;

// Waiting.
pub extern "kernel32" fn CreateEventW(?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) c_int;
pub extern "kernel32" fn ResetEvent(HANDLE) callconv(.winapi) c_int;
pub extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
pub extern "kernel32" fn WaitForMultipleObjects(u32, [*]const HANDLE, all: c_int, u32) callconv(.winapi) u32;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn AcquireSRWLockExclusive(*Lock) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(*Lock) callconv(.winapi) void;
extern "kernel32" fn AcquireSRWLockShared(*Lock) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockShared(*Lock) callconv(.winapi) void;

/// SRWLOCK. Not recursive.
pub const Lock = extern struct {
    word: ?*anyopaque = null,

    pub fn acquire(l: *Lock) void {
        AcquireSRWLockExclusive(l);
    }
    pub fn release(l: *Lock) void {
        ReleaseSRWLockExclusive(l);
    }
    pub fn acquireShared(l: *Lock) void {
        AcquireSRWLockShared(l);
    }
    pub fn releaseShared(l: *Lock) void {
        ReleaseSRWLockShared(l);
    }
};

// Threads and processes.
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub extern "kernel32" fn GetCurrentThread() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
pub extern "kernel32" fn DuplicateHandle(HANDLE, HANDLE, HANDLE, *?HANDLE, u32, c_int, u32) callconv(.winapi) c_int;
pub extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) c_int;
pub extern "kernel32" fn OpenProcess(u32, c_int, u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GetThreadPriority(HANDLE) callconv(.winapi) c_int;
pub extern "kernel32" fn SetThreadPriority(?HANDLE, c_int) callconv(.winapi) c_int;
pub extern "kernel32" fn SuspendThread(HANDLE) callconv(.winapi) u32;
pub extern "kernel32" fn ResumeThread(HANDLE) callconv(.winapi) u32;
pub extern "kernel32" fn GetThreadContext(HANDLE, *std.os.windows.CONTEXT) callconv(.winapi) c_int;
pub extern "kernel32" fn SetThreadContext(HANDLE, *const std.os.windows.CONTEXT) callconv(.winapi) c_int;
pub extern "kernel32" fn GetProcessAffinityMask(HANDLE, *usize, *usize) callconv(.winapi) c_int;
pub extern "kernel32" fn SetProcessAffinityMask(HANDLE, usize) callconv(.winapi) c_int;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn SetLastError(u32) callconv(.winapi) void;

// Debuggers.
pub extern "kernel32" fn IsDebuggerPresent() callconv(.winapi) c_int;
pub extern "kernel32" fn RaiseException(u32, u32, u32, ?[*]const usize) callconv(.winapi) void;
pub extern "kernel32" fn AddVectoredExceptionHandler(u32, *const fn (*const ExceptionPointers) callconv(.winapi) c_long) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn RemoveVectoredExceptionHandler(*anyopaque) callconv(.winapi) u32;

/// The first field of each is enough here.
pub const ExceptionPointers = extern struct {
    record: *const extern struct { code: u32 },
    context: *anyopaque,
};

// Functions that not every version of Windows has.
pub extern "kernel32" fn GetModuleHandleA([*:0]const u8) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

// Clocks.
pub extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
pub extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
pub extern "kernel32" fn GetSystemTimeAsFileTime(*FileTime) callconv(.winapi) void;
pub extern "kernel32" fn GetSystemTimeAdjustment(*u32, *u32, *c_int) callconv(.winapi) c_int;
pub extern "kernel32" fn GetProcessTimes(HANDLE, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;
pub extern "kernel32" fn GetThreadTimes(HANDLE, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;
pub extern "kernel32" fn FileTimeToSystemTime(*const FileTime, *SystemTime) callconv(.winapi) c_int;
pub extern "kernel32" fn SetSystemTime(*const SystemTime) callconv(.winapi) c_int;

pub const SystemTime = [8]u16;

// The C library.
pub extern "c" fn calloc(usize, usize) callconv(.c) ?*anyopaque;
pub extern "c" fn malloc(usize) callconv(.c) ?*anyopaque;
pub extern "c" fn realloc(?*anyopaque, usize) callconv(.c) ?*anyopaque;
pub extern "c" fn free(?*anyopaque) callconv(.c) void;
pub extern "c" fn abort() callconv(.c) noreturn;
pub extern "c" fn _errno() callconv(.c) *c_int;
pub extern "c" fn _fpreset() callconv(.c) void;
pub extern "c" fn _beginthreadex(?*anyopaque, c_uint, *const fn (?*anyopaque) callconv(.winapi) c_uint, ?*anyopaque, c_uint, *c_uint) callconv(.c) usize;
pub extern "c" fn _endthreadex(c_uint) callconv(.c) noreturn;
pub extern "c" fn mbsrtowcs(?[*]u16, *?[*:0]const u8, usize, *anyopaque) callconv(.c) usize;

/// The number of an error.
pub fn no(e: std.c.E) c_int {
    return @backingInt(e);
}

/// For the functions that return -1 and set `errno`.
pub fn fail(e: std.c.E) c_int {
    _errno().* = no(e);
    return -1;
}

/// A cleared `T`, from `calloc`.
pub fn create(comptime T: type) ?*T {
    const t: *T = @ptrCast(@alignCast(calloc(1, @sizeOf(T)) orelse return null));
    t.* = .{};
    return t;
}
