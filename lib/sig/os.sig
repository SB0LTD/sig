//! OS Primitives — raw syscall/FFI layer for sig's freestanding I/O.
//!
//! Uses @import("builtin") for platform detection and native OS calls. Linux
//! without libc uses the allocation-free standard syscall/vDSO primitives.
//! Provides the foundation for
//! sig.io (File, Dir, Mutex, Condition, Clock, Thread).
//!
//! Supported platforms:
//!   - Windows x86_64 (kernel32 + ntdll)
//!   - Linux x86_64 / aarch64 (inline syscalls)

const builtin = @import("builtin");
const native_os = builtin.os.tag;
const native_arch = builtin.cpu.arch;
const linux = @import("std").os.linux;
const direct_linux = native_os == .linux and !builtin.link_libc;
/// SB0 native processes (`aarch64-sb0`) have no libc and no POSIX layer: the
/// functions below reach the SB0 ABI trap gate (`svc #0`, opcode in x8) for
/// what it offers, read the generic timer for the clock, and report anything
/// else as unsupported at run time (an error, 0 or null, as each function's
/// contract allows) instead of referencing libc symbols that do not exist.
const sb0_native = native_os == .sb0;

// ══════════════════════════════════════════════════════════════════════════════
// Common Types
// ══════════════════════════════════════════════════════════════════════════════

pub const INVALID_HANDLE: fd_t = if (native_os == .windows)
    @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))))
else
    -1;

pub const fd_t = if (native_os == .windows) HANDLE else i32;

// ══════════════════════════════════════════════════════════════════════════════
// Windows Types & Externs
// ══════════════════════════════════════════════════════════════════════════════

pub const HANDLE = *anyopaque;
pub const BOOL = i32;
pub const DWORD = u32;
pub const LPDWORD = *DWORD;
pub const LPVOID = *anyopaque;
pub const LPCVOID = *const anyopaque;
pub const ULONG_PTR = usize;
pub const SIZE_T = usize;
pub const LARGE_INTEGER = i64;
pub const LPCWSTR = [*:0]const u16;
pub const LPWSTR = [*]u16;

// Windows constants
pub const GENERIC_READ: DWORD = 0x80000000;
pub const GENERIC_WRITE: DWORD = 0x40000000;
pub const FILE_SHARE_READ: DWORD = 0x00000001;
pub const FILE_SHARE_WRITE: DWORD = 0x00000002;
pub const FILE_SHARE_DELETE: DWORD = 0x00000004;
pub const CREATE_ALWAYS: DWORD = 2;
pub const OPEN_EXISTING: DWORD = 3;
pub const OPEN_ALWAYS: DWORD = 4;
pub const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
pub const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
pub const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x400;
pub const INVALID_FILE_SIZE: DWORD = 0xFFFFFFFF;
pub const STD_INPUT_HANDLE: DWORD = @as(DWORD, @bitCast(@as(i32, -10)));
pub const STD_OUTPUT_HANDLE: DWORD = @as(DWORD, @bitCast(@as(i32, -11)));
pub const STD_ERROR_HANDLE: DWORD = @as(DWORD, @bitCast(@as(i32, -12)));
pub const INFINITE: DWORD = 0xFFFFFFFF;
pub const WAIT_OBJECT_0: DWORD = 0;
pub const CREATE_NO_WINDOW: DWORD = 0x08000000;
pub const STARTF_USESTDHANDLES: DWORD = 0x00000100;
pub const PROCESS_INFORMATION_SIZE = 24; // placeholder — real struct below
pub const FILE_BEGIN: DWORD = 0;
pub const FILE_CURRENT: DWORD = 1;
pub const FILE_END: DWORD = 2;
pub const DUPLICATE_SAME_ACCESS: DWORD = 0x00000002;
pub const HANDLE_FLAG_INHERIT: DWORD = 0x00000001;
pub const ERROR_FILE_NOT_FOUND: DWORD = 2;
pub const ERROR_PATH_NOT_FOUND: DWORD = 3;
pub const ERROR_ALREADY_EXISTS: DWORD = 183;
pub const ERROR_NO_MORE_FILES: DWORD = 18;
pub const MAX_PATH: usize = 260;
pub const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;
pub const PAGE_READWRITE: DWORD = 0x04;
pub const MEM_COMMIT: DWORD = 0x1000;
pub const MEM_RESERVE: DWORD = 0x2000;
pub const MEM_RELEASE: DWORD = 0x8000;
pub const MEM_DECOMMIT: DWORD = 0x4000;

// SRWLOCK is a pointer-sized value (initialized to 0)
pub const SRWLOCK = usize;
pub const SRWLOCK_INIT: SRWLOCK = 0;

// CONDITION_VARIABLE is a pointer-sized value (initialized to 0)
pub const CONDITION_VARIABLE = usize;
pub const CONDITION_VARIABLE_INIT: CONDITION_VARIABLE = 0;

// Security attributes
pub const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD,
    lpSecurityDescriptor: ?LPVOID,
    bInheritHandle: BOOL,
};

// Byte-range locks (LockFileEx/UnlockFileEx): only Offset/OffsetHigh are
// used, the rest stays zero.
pub const OVERLAPPED = extern struct {
    Internal: ULONG_PTR = 0,
    InternalHigh: ULONG_PTR = 0,
    Offset: DWORD = 0,
    OffsetHigh: DWORD = 0,
    hEvent: ?HANDLE = null,
};
pub const LOCKFILE_EXCLUSIVE_LOCK: DWORD = 0x00000002;

// ── Windows Kernel32 Externs ────────────────────────────────────────────────

pub const kernel32 = if (native_os == .windows) struct {
    pub extern "kernel32" fn CreateFileW(
        lpFileName: LPCWSTR,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;

    pub extern "kernel32" fn ReadFile(
        hFile: HANDLE,
        lpBuffer: [*]u8,
        nNumberOfBytesToRead: DWORD,
        lpNumberOfBytesRead: ?LPDWORD,
        lpOverlapped: ?LPVOID,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn WriteFile(
        hFile: HANDLE,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: DWORD,
        lpNumberOfBytesWritten: ?LPDWORD,
        lpOverlapped: ?LPVOID,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn CloseHandle(
        hObject: HANDLE,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn GetStdHandle(
        nStdHandle: DWORD,
    ) callconv(.winapi) HANDLE;

    pub extern "kernel32" fn GetFileSize(
        hFile: HANDLE,
        lpFileSizeHigh: ?LPDWORD,
    ) callconv(.winapi) DWORD;

    pub extern "kernel32" fn SetFilePointerEx(
        hFile: HANDLE,
        liDistanceToMove: LARGE_INTEGER,
        lpNewFilePointer: ?*LARGE_INTEGER,
        dwMoveMethod: DWORD,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn LockFileEx(
        hFile: HANDLE,
        dwFlags: DWORD,
        dwReserved: DWORD,
        nNumberOfBytesToLockLow: DWORD,
        nNumberOfBytesToLockHigh: DWORD,
        lpOverlapped: *OVERLAPPED,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn UnlockFileEx(
        hFile: HANDLE,
        dwReserved: DWORD,
        nNumberOfBytesToUnlockLow: DWORD,
        nNumberOfBytesToUnlockHigh: DWORD,
        lpOverlapped: *OVERLAPPED,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;

    pub extern "kernel32" fn CreateDirectoryW(
        lpPathName: LPCWSTR,
        lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn GetCurrentDirectoryW(
        nBufferLength: DWORD,
        lpBuffer: LPWSTR,
    ) callconv(.winapi) DWORD;

    pub extern "kernel32" fn GetFileAttributesW(
        lpFileName: LPCWSTR,
    ) callconv(.winapi) DWORD;

    pub extern "kernel32" fn FindFirstFileW(
        lpFileName: LPCWSTR,
        lpFindFileData: *WIN32_FIND_DATAW,
    ) callconv(.winapi) HANDLE;

    pub extern "kernel32" fn FindNextFileW(
        hFindFile: HANDLE,
        lpFindFileData: *WIN32_FIND_DATAW,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn FindClose(
        hFindFile: HANDLE,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn CreateProcessW(
        lpApplicationName: ?LPCWSTR,
        lpCommandLine: ?LPWSTR,
        lpProcessAttributes: ?*SECURITY_ATTRIBUTES,
        lpThreadAttributes: ?*SECURITY_ATTRIBUTES,
        bInheritHandles: BOOL,
        dwCreationFlags: DWORD,
        lpEnvironment: ?LPVOID,
        lpCurrentDirectory: ?LPCWSTR,
        lpStartupInfo: *STARTUPINFOW,
        lpProcessInformation: *PROCESS_INFORMATION,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn WaitForSingleObject(
        hHandle: HANDLE,
        dwMilliseconds: DWORD,
    ) callconv(.winapi) DWORD;

    pub extern "kernel32" fn GetExitCodeProcess(
        hProcess: HANDLE,
        lpExitCode: LPDWORD,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn TerminateProcess(
        hProcess: HANDLE,
        uExitCode: u32,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn CreateThread(
        lpThreadAttributes: ?*SECURITY_ATTRIBUTES,
        dwStackSize: SIZE_T,
        lpStartAddress: *const fn (?LPVOID) callconv(.winapi) DWORD,
        lpParameter: ?LPVOID,
        dwCreationFlags: DWORD,
        lpThreadId: ?LPDWORD,
    ) callconv(.winapi) ?HANDLE;

    pub extern "kernel32" fn WaitForSingleObjectEx(
        hHandle: HANDLE,
        dwMilliseconds: DWORD,
        bAlertable: BOOL,
    ) callconv(.winapi) DWORD;

    pub extern "kernel32" fn QueryPerformanceCounter(
        lpPerformanceCount: *LARGE_INTEGER,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn QueryPerformanceFrequency(
        lpFrequency: *LARGE_INTEGER,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

    pub extern "kernel32" fn ExitProcess(
        uExitCode: u32,
    ) callconv(.winapi) noreturn;

    pub extern "kernel32" fn CreatePipe(
        hReadPipe: *HANDLE,
        hWritePipe: *HANDLE,
        lpPipeAttributes: ?*SECURITY_ATTRIBUTES,
        nSize: DWORD,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn SetHandleInformation(
        hObject: HANDLE,
        dwMask: DWORD,
        dwFlags: DWORD,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;

    pub extern "kernel32" fn DuplicateHandle(
        hSourceProcessHandle: HANDLE,
        hSourceHandle: HANDLE,
        hTargetProcessHandle: HANDLE,
        lpTargetHandle: *HANDLE,
        dwDesiredAccess: DWORD,
        bInheritHandle: BOOL,
        dwOptions: DWORD,
    ) callconv(.winapi) BOOL;

    // SRWLOCK functions (slim reader/writer lock — fast, no kernel transition for uncontested)
    pub extern "kernel32" fn AcquireSRWLockExclusive(
        SRWLock: *SRWLOCK,
    ) callconv(.winapi) void;

    pub extern "kernel32" fn ReleaseSRWLockExclusive(
        SRWLock: *SRWLOCK,
    ) callconv(.winapi) void;

    // Condition variable functions
    pub extern "kernel32" fn SleepConditionVariableSRW(
        ConditionVariable: *CONDITION_VARIABLE,
        SRWLock: *SRWLOCK,
        dwMilliseconds: DWORD,
        Flags: ULONG_PTR,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn WakeConditionVariable(
        ConditionVariable: *CONDITION_VARIABLE,
    ) callconv(.winapi) void;

    pub extern "kernel32" fn WakeAllConditionVariable(
        ConditionVariable: *CONDITION_VARIABLE,
    ) callconv(.winapi) void;

    pub extern "kernel32" fn GetEnvironmentVariableW(
        lpName: LPCWSTR,
        lpBuffer: ?LPWSTR,
        nSize: DWORD,
    ) callconv(.winapi) DWORD;

    // Virtual memory management
    pub extern "kernel32" fn VirtualAlloc(
        lpAddress: ?LPVOID,
        dwSize: SIZE_T,
        flAllocationType: DWORD,
        flProtect: DWORD,
    ) callconv(.winapi) ?LPVOID;

    pub extern "kernel32" fn VirtualFree(
        lpAddress: LPVOID,
        dwSize: SIZE_T,
        dwFreeType: DWORD,
    ) callconv(.winapi) BOOL;

    // Memory accounting
    pub extern "kernel32" fn GlobalMemoryStatusEx(
        lpBuffer: *MEMORYSTATUSEX,
    ) callconv(.winapi) BOOL;

    pub extern "kernel32" fn K32GetProcessMemoryInfo(
        Process: HANDLE,
        ppsmemCounters: *PROCESS_MEMORY_COUNTERS,
        cb: DWORD,
    ) callconv(.winapi) BOOL;
} else struct {};

pub const MEMORYSTATUSEX = extern struct {
    dwLength: DWORD = @sizeOf(MEMORYSTATUSEX),
    dwMemoryLoad: DWORD = 0,
    ullTotalPhys: u64 = 0,
    ullAvailPhys: u64 = 0,
    ullTotalPageFile: u64 = 0,
    ullAvailPageFile: u64 = 0,
    ullTotalVirtual: u64 = 0,
    ullAvailVirtual: u64 = 0,
    ullAvailExtendedVirtual: u64 = 0,
};

pub const PROCESS_MEMORY_COUNTERS = extern struct {
    cb: DWORD = @sizeOf(PROCESS_MEMORY_COUNTERS),
    PageFaultCount: DWORD = 0,
    PeakWorkingSetSize: SIZE_T = 0,
    WorkingSetSize: SIZE_T = 0,
    QuotaPeakPagedPoolUsage: SIZE_T = 0,
    QuotaPagedPoolUsage: SIZE_T = 0,
    QuotaPeakNonPagedPoolUsage: SIZE_T = 0,
    QuotaNonPagedPoolUsage: SIZE_T = 0,
    PagefileUsage: SIZE_T = 0,
    PeakPagefileUsage: SIZE_T = 0,
};

// STARTUPINFOW and PROCESS_INFORMATION — needed for CreateProcessW
pub const STARTUPINFOW = extern struct {
    cb: DWORD = @sizeOf(STARTUPINFOW),
    lpReserved: ?LPWSTR = null,
    lpDesktop: ?LPWSTR = null,
    lpTitle: ?LPWSTR = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: DWORD,
    dwThreadId: DWORD,
};

pub const FILETIME = extern struct {
    dwLowDateTime: DWORD,
    dwHighDateTime: DWORD,
};

pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: DWORD,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: DWORD,
    nFileSizeLow: DWORD,
    dwReserved0: DWORD,
    dwReserved1: DWORD,
    cFileName: [MAX_PATH]u16,
    cAlternateFileName: [14]u16,
};

// ══════════════════════════════════════════════════════════════════════════════
// POSIX / Linux — C Library Externs
// ══════════════════════════════════════════════════════════════════════════════
//
// sig_build is a hosted binary that links libc. We use C library functions
// rather than raw syscalls to avoid inline assembly syntax portability issues.
// For the freestanding kernel (nexus), raw syscalls are in the kernel's own
// entry code — not in this shared library.

pub const posix = if (native_os != .windows) struct {
    // File descriptor type
    pub const mode_t = u32;

    // Open flags
    pub const O_RDONLY: c_int = 0;
    pub const O_WRONLY: c_int = 1;
    pub const O_RDWR: c_int = 2;
    pub const O_CREAT: c_int = if (native_os == .macos) 0x0200 else 0o100;
    pub const O_TRUNC: c_int = if (native_os == .macos) 0x0400 else 0o1000;
    pub const O_CLOEXEC: c_int = if (native_os == .macos) 0x01000000 else 0o2000000;

    // Mode bits
    pub const S_IRWXU: mode_t = 0o700;
    pub const S_IRWXG: mode_t = 0o070;
    pub const S_IRWXO: mode_t = 0o007;

    // Clock IDs
    pub const CLOCK_MONOTONIC: c_int = if (native_os == .macos) 6 else 1;

    pub const DIR = opaque {};
    pub const Dirent = if (native_os == .macos) extern struct {
        d_ino: u64,
        d_seekoff: u64,
        d_reclen: u16,
        d_namlen: u16,
        d_type: u8,
        d_name: [1024]u8,
    } else extern struct {
        d_ino: u64,
        d_off: i64,
        d_reclen: u16,
        d_type: u8,
        d_name: [256]u8,
    };

    pub const DT_UNKNOWN: u8 = 0;
    pub const DT_DIR: u8 = 4;
    pub const DT_REG: u8 = 8;
    pub const DT_LNK: u8 = 10;

    // Linux `struct stat` as filled by `fstat` / `fstat64` below. The layout
    // is per architecture (three different ones). Only fields up to
    // `st_size` are read (fileSize), but every layout is complete so the libc
    // never writes past the buffer.
    pub const Stat = if (native_os != .linux)
        // Darwin and the BSDs: fileSize uses std.c.Stat / std.c.fstat, which
        // know each system's layout and symbol (fstat$INODE64 on x86_64 macOS).
        void
    else switch (native_arch) {
        // x86_64 (glibc, musl, Bionic): <asm/stat.h> x86_64 layout.
        .x86_64 => extern struct {
            st_dev: u64,
            st_ino: u64,
            st_nlink: u64,
            st_mode: u32,
            st_uid: u32,
            st_gid: u32,
            __pad0: u32,
            st_rdev: u64,
            st_size: i64,
            st_blksize: i64,
            st_blocks: i64,
            st_atim: timespec,
            st_mtim: timespec,
            st_ctim: timespec,
            __unused: [3]i64,
        },
        // aarch64, riscv64, loongarch64: the asm-generic layout (glibc, musl,
        // Bionic). `st_mode`/`st_nlink` are 32-bit and swapped relative to
        // x86_64, and `st_size` follows a padding word.
        .aarch64, .aarch64_be, .riscv64, .loongarch64 => extern struct {
            st_dev: u64,
            st_ino: u64,
            st_mode: u32,
            st_nlink: u32,
            st_uid: u32,
            st_gid: u32,
            st_rdev: u64,
            __pad1: u64,
            st_size: i64,
            st_blksize: i32,
            __pad2: i32,
            st_blocks: i64,
            st_atim: timespec,
            st_mtim: timespec,
            st_ctim: timespec,
            __unused: [2]u32,
        },
        // 32-bit arm and x86 (glibc, Bionic): `struct stat64`, filled by
        // `fstat64` (plain `fstat` has a 32-bit size on glibc). Field
        // alignment is the target's C ABI: `st_size` is at 48 on arm, 44 on x86.
        // Not musl: its 32-bit `struct stat` has 64-bit times (152 / 144
        // bytes) behind the `__fstat_time64` symbol; this layout would
        // overflow it.
        .arm, .armeb, .thumb, .thumbeb, .x86 => if (builtin.abi.isMusl())
            @compileError("lib/sig/os.sig: struct stat for 32-bit musl (time64) is not defined")
        else extern struct {
            st_dev: u64,
            __pad0: [4]u8,
            __st_ino: u32,
            st_mode: u32,
            st_nlink: u32,
            st_uid: u32,
            st_gid: u32,
            st_rdev: u64,
            __pad3: [4]u8,
            st_size: i64,
            st_blksize: u32,
            st_blocks: u64,
            st_atim: timespec,
            st_mtim: timespec,
            st_ctim: timespec,
            st_ino: u64,
        },
        else => @compileError("lib/sig/os.sig: struct stat layout not defined for " ++ @tagName(native_arch) ++ "-linux"),
    };

    /// C `struct timespec` with `long` fields (32-bit on 32-bit Linux, 64-bit
    /// elsewhere). Used by `clock_gettime` and the Linux `Stat` above.
    pub const timespec = extern struct {
        tv_sec: c_long,
        tv_nsec: c_long,
    };

    // ── C library extern declarations ───────────────────────────────────

    pub extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) callconv(.c) c_int;
    pub extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) callconv(.c) isize;
    pub extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) callconv(.c) isize;
    pub extern "c" fn close(fd: c_int) callconv(.c) c_int;
    /// Linux 64-bit. Darwin and other libcs go through std.c.fstat.
    pub extern "c" fn fstat(fd: c_int, statbuf: *Stat) callconv(.c) c_int;
    /// Linux 32-bit (glibc, Bionic): fills the 64-bit-size `Stat` above.
    pub extern "c" fn fstat64(fd: c_int, statbuf: *Stat) callconv(.c) c_int;
    pub extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) callconv(.c) i64;
    pub extern "c" fn mkdir(path: [*:0]const u8, mode: mode_t) callconv(.c) c_int;
    pub extern "c" fn getcwd(buf: [*]u8, size: usize) callconv(.c) ?[*]u8;
    pub extern "c" fn opendir(name: [*:0]const u8) callconv(.c) ?*DIR;
    pub extern "c" fn readdir(dirp: *DIR) callconv(.c) ?*Dirent;
    pub extern "c" fn closedir(dirp: *DIR) callconv(.c) c_int;
    pub extern "c" fn clock_gettime(clk_id: c_int, tp: *timespec) callconv(.c) c_int;
    pub extern "c" fn nanosleep(req: *const timespec, rem: ?*timespec) callconv(.c) c_int;
    /// BSD advisory lock on a whole file (glibc, musl, Bionic, Darwin).
    pub extern "c" fn flock(fd: c_int, operation: c_int) callconv(.c) c_int;
    pub const LOCK_EX: c_int = 2;
    pub const LOCK_UN: c_int = 8;
    pub extern "c" fn _exit(status: c_int) callconv(.c) noreturn;
    pub extern "c" fn pthread_create(
        thread: *u64,
        attr: ?*const anyopaque,
        start_routine: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
        arg: ?*anyopaque,
    ) callconv(.c) c_int;
    pub extern "c" fn pthread_join(thread: u64, retval: ?*?*anyopaque) callconv(.c) c_int;

    // pthread_attr_t is opaque: 64 bytes on macOS, 56 on glibc. Oversized,
    // pointer-aligned buffer accommodates both ABIs. Used to give worker
    // threads a large stack — the build runner keeps ~1 MiB fixed-capacity
    // buffers (Command_Buffer) on the stack, which overflows the small default
    // thread stack (512 KiB on macOS) and aborts.
    pub const PthreadAttr = extern struct {
        __data: [64]u8 align(@alignOf(usize)) = @as([64]u8, @splat(0)),
    };
    pub extern "c" fn pthread_attr_init(attr: *PthreadAttr) callconv(.c) c_int;
    pub extern "c" fn pthread_attr_destroy(attr: *PthreadAttr) callconv(.c) c_int;
    pub extern "c" fn pthread_attr_setstacksize(attr: *PthreadAttr, stacksize: usize) callconv(.c) c_int;

    pub extern "c" fn pthread_mutex_init(mutex: *PthreadMutex, attr: ?*const anyopaque) callconv(.c) c_int;
    pub extern "c" fn pthread_mutex_lock(mutex: *PthreadMutex) callconv(.c) c_int;
    pub extern "c" fn pthread_mutex_unlock(mutex: *PthreadMutex) callconv(.c) c_int;
    pub extern "c" fn pthread_cond_init(cond: *PthreadCond, attr: ?*const anyopaque) callconv(.c) c_int;
    pub extern "c" fn pthread_cond_wait(cond: *PthreadCond, mutex: *PthreadMutex) callconv(.c) c_int;
    pub extern "c" fn pthread_cond_signal(cond: *PthreadCond) callconv(.c) c_int;
    pub extern "c" fn pthread_cond_broadcast(cond: *PthreadCond) callconv(.c) c_int;
    /// `abstime` is on CLOCK_REALTIME, the clock of a default condition.
    pub extern "c" fn pthread_cond_timedwait(cond: *PthreadCond, mutex: *PthreadMutex, abstime: *const timespec) callconv(.c) c_int;
    pub const CLOCK_REALTIME: c_int = 0;

    // ── Memory accounting ───────────────────────────────────────────────

    /// struct rusage: two timevals (16 bytes each on Linux and macOS), then
    /// 14 longs of which the first is ru_maxrss: kilobytes on Linux, bytes on
    /// macOS.
    pub const Rusage = extern struct {
        ru_utime: [2]i64 = .{ 0, 0 },
        ru_stime: [2]i64 = .{ 0, 0 },
        ru_maxrss: c_long = 0,
        ru_other: [13]c_long = @splat(0),
    };
    /// waitpid that also reports the resources the child (and the children it
    /// waited for) used.
    pub extern "c" fn wait4(pid: c_int, status: *c_int, options: c_int, usage: *Rusage) callconv(.c) c_int;

    // macOS (libSystem): host-wide page counts and per-process usage.
    pub const HOST_VM_INFO64: c_int = 4;
    /// struct vm_statistics64. The kernel fills as many 32-bit words as
    /// `count` says the buffer holds.
    pub const VmStatistics64 = extern struct {
        free_count: u32 = 0,
        active_count: u32 = 0,
        inactive_count: u32 = 0,
        wire_count: u32 = 0,
        counters: [9]u64 = @splat(0),
        purgeable_count: u32 = 0,
        speculative_count: u32 = 0,
        more_counters: [4]u64 = @splat(0),
        compressor_page_count: u32 = 0,
        throttled_count: u32 = 0,
        external_page_count: u32 = 0,
        internal_page_count: u32 = 0,
        total_uncompressed_pages_in_compressor: u64 = 0,
    };
    pub extern "c" fn mach_host_self() callconv(.c) u32;
    pub extern "c" fn host_statistics64(host: u32, flavor: c_int, info: *VmStatistics64, count: *u32) callconv(.c) c_int;
    pub extern "c" fn host_page_size(host: u32, out_page_size: *usize) callconv(.c) c_int;
    /// struct rusage_info_v0: a 16-byte UUID, then 64-bit counters of which
    /// the seventh is ri_resident_size (bytes).
    pub const RusageInfoV0 = extern struct {
        ri_uuid: [16]u8 = @splat(0),
        ri_user_time: u64 = 0,
        ri_system_time: u64 = 0,
        ri_pkg_idle_wkups: u64 = 0,
        ri_interrupt_wkups: u64 = 0,
        ri_pageins: u64 = 0,
        ri_wired_size: u64 = 0,
        ri_resident_size: u64 = 0,
        ri_phys_footprint: u64 = 0,
        ri_proc_start_abstime: u64 = 0,
        ri_proc_exit_abstime: u64 = 0,
    };
    pub extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *RusageInfoV0) callconv(.c) c_int;

    // ── Process control externs ─────────────────────────────────────────

    pub extern "c" fn fork() callconv(.c) c_int;
    pub extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) callconv(.c) c_int;
    pub extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) callconv(.c) c_int;
    pub extern "c" fn pipe(pipefd: *[2]c_int) callconv(.c) c_int;
    pub extern "c" fn dup2(oldfd: c_int, newfd: c_int) callconv(.c) c_int;

    // ── posix_spawn (macOS-safe process creation) ───────────────────────
    // fork()-without-exec is unsafe on Apple platforms: the child may abort
    // the moment it touches malloc/libdispatch/CoreFoundation between fork
    // and exec. posix_spawn performs the fork+exec atomically inside libc
    // using vfork/spawn primitives that are safe on macOS and Linux alike.
    //
    // posix_spawn_file_actions_t and posix_spawnattr_t are opaque. glibc uses
    // 80 and 336 bytes respectively; macOS uses a single pointer (8 bytes) for
    // file_actions and 8 for attr. A generously oversized, pointer-aligned
    // fixed buffer safely accommodates both ABIs.
    pub const PosixSpawnFileActions = extern struct {
        __data: [80]u8 align(@alignOf(usize)) = @as([80]u8, @splat(0)),
    };
    pub const PosixSpawnAttr = extern struct {
        __data: [512]u8 align(@alignOf(usize)) = @as([512]u8, @splat(0)),
    };

    pub extern "c" fn posix_spawn(
        pid: *c_int,
        path: [*:0]const u8,
        file_actions: ?*const PosixSpawnFileActions,
        attrp: ?*const PosixSpawnAttr,
        argv: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
    ) callconv(.c) c_int;
    pub extern "c" fn posix_spawnp(
        pid: *c_int,
        file: [*:0]const u8,
        file_actions: ?*const PosixSpawnFileActions,
        attrp: ?*const PosixSpawnAttr,
        argv: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
    ) callconv(.c) c_int;
    pub extern "c" fn posix_spawn_file_actions_init(file_actions: *PosixSpawnFileActions) callconv(.c) c_int;
    pub extern "c" fn posix_spawn_file_actions_destroy(file_actions: *PosixSpawnFileActions) callconv(.c) c_int;
    pub extern "c" fn posix_spawn_file_actions_adddup2(
        file_actions: *PosixSpawnFileActions,
        fildes: c_int,
        newfildes: c_int,
    ) callconv(.c) c_int;
    pub extern "c" fn posix_spawn_file_actions_addclose(
        file_actions: *PosixSpawnFileActions,
        fildes: c_int,
    ) callconv(.c) c_int;
    pub extern "c" fn posix_spawn_file_actions_addchdir_np(
        file_actions: *PosixSpawnFileActions,
        path: [*:0]const u8,
    ) callconv(.c) c_int;

    // Access to the process environment for posix_spawn's envp argument.
    pub extern "c" var environ: [*:null]const ?[*:0]const u8;
    pub extern "c" fn kill(pid: c_int, sig: c_int) callconv(.c) c_int;
    pub extern "c" fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]const u8;

    // POSIX signal constants
    pub const SIGKILL: c_int = 9;

    // waitpid status macros (Linux)
    pub fn WIFEXITED(status: c_int) bool {
        return (status & 0x7f) == 0;
    }
    pub fn WEXITSTATUS(status: c_int) u8 {
        return @intCast((@as(u32, @bitCast(status)) >> 8) & 0xff);
    }
    pub fn WIFSIGNALED(status: c_int) bool {
        return ((status & 0x7f) + 1) >> 1 > 0;
    }
    pub fn WTERMSIG(status: c_int) u8 {
        return @intCast(@as(u32, @bitCast(status)) & 0x7f);
    }
    pub fn WIFSTOPPED(status: c_int) bool {
        return (status & 0xff) == 0x7f;
    }
    pub fn WSTOPSIG(status: c_int) u8 {
        return @intCast((@as(u32, @bitCast(status)) >> 8) & 0xff);
    }

    // pthread_mutex_t and pthread_cond_t are opaque structures.
    // On Linux x86_64: pthread_mutex_t = 40 bytes, pthread_cond_t = 48 bytes.
    // On Linux aarch64: same sizes.
    // We use a fixed-size byte array to hold them.
    pub const PTHREAD_MUTEX_SIZE = if (native_os == .macos) 64 else 40;
    pub const PTHREAD_COND_SIZE = if (native_os == .macos) 48 else 48;

    // macOS/Darwin does NOT treat an all-zero pthread_mutex_t/pthread_cond_t as
    // a valid initialized object the way glibc does. Apple's libpthread stores a
    // magic signature in the leading `long` of each object; locking/waiting on a
    // zeroed object trips __pthread_mutex_global_init and aborts (SIGABRT). The
    // C macros PTHREAD_MUTEX_INITIALIZER / PTHREAD_COND_INITIALIZER expand to a
    // struct whose first field is that signature with the remaining bytes zero.
    // These signature values are stable, long-standing constants in Apple's
    // open-source libpthread (pthread_impl.h).
    const DARWIN_MUTEX_SIG_init: u64 = 0x32AAABA7; // _PTHREAD_MUTEX_SIG_init
    const DARWIN_COND_SIG_init: u64 = 0x3CB0B1BB; //  _PTHREAD_COND_SIG_init

    fn darwinPthreadInit(comptime size: usize, comptime sig: u64) [size]u8 {
        var bytes: [size]u8 = @splat(0);
        // Signature occupies the first `long` (8 bytes on arm64/x86_64), LE.
        const sig_bytes = @as([8]u8, @bitCast(sig));
        @memcpy(bytes[0..8], &sig_bytes);
        return bytes;
    }

    pub const PthreadMutex = extern struct {
        __data: [PTHREAD_MUTEX_SIZE]u8 align(8) = if (native_os == .macos)
            darwinPthreadInit(PTHREAD_MUTEX_SIZE, DARWIN_MUTEX_SIG_init)
        else
            @as([PTHREAD_MUTEX_SIZE]u8, @splat(0)),
    };

    pub const PthreadCond = extern struct {
        __data: [PTHREAD_COND_SIZE]u8 align(8) = if (native_os == .macos)
            darwinPthreadInit(PTHREAD_COND_SIZE, DARWIN_COND_SIG_init)
        else
            @as([PTHREAD_COND_SIZE]u8, @splat(0)),
    };

    // ── Virtual memory management ───────────────────────────────────────

    // mmap protection flags
    pub const PROT_NONE: c_int = 0;
    pub const PROT_READ: c_int = 1;
    pub const PROT_WRITE: c_int = 2;

    // mmap flags
    pub const MAP_PRIVATE: c_int = 0x02;
    pub const MAP_ANONYMOUS: c_int = if (native_os == .macos) 0x1000 else 0x20;

    // madvise flags
    pub const MADV_DONTNEED: c_int = 4;

    // MAP_FAILED sentinel
    pub const MAP_FAILED: usize = ~@as(usize, 0);

    pub extern "c" fn mmap(
        addr: ?*anyopaque,
        length: usize,
        prot: c_int,
        flags: c_int,
        fd: c_int,
        offset: i64,
    ) callconv(.c) usize;

    pub extern "c" fn munmap(
        addr: [*]align(4096) u8,
        length: usize,
    ) callconv(.c) c_int;

    pub extern "c" fn mprotect(
        addr: [*]align(4096) u8,
        length: usize,
        prot: c_int,
    ) callconv(.c) c_int;

    pub extern "c" fn madvise(
        addr: [*]align(4096) u8,
        length: usize,
        advice: c_int,
    ) callconv(.c) c_int;
} else struct {};

// ══════════════════════════════════════════════════════════════════════════════
// UTF-8 → UTF-16 Conversion (Windows only, bounded buffer)
// ══════════════════════════════════════════════════════════════════════════════

/// Maximum path length in UTF-16 code units for Windows APIs.
pub const MAX_PATH_WIDE = 32768;

/// Convert a UTF-8 path to a null-terminated UTF-16LE buffer for Windows APIs.
/// Returns the number of u16 code units written (excluding null terminator),
/// or null if the path is too long or contains invalid UTF-8.
pub fn utf8ToWide(utf8: []const u8, out: []u16) ?usize {
    const len = utf8ToWideText(utf8, out) orelse return null;
    for (out[0..len]) |*unit| {
        if (unit.* == '/') unit.* = '\\';
    }
    return len;
}

/// Convert text to null-terminated UTF-16 without interpreting path separators.
/// Command lines and environment names are text; URLs must retain their '/'.
pub fn utf8ToWideText(utf8: []const u8, out: []u16) ?usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < utf8.len) {
        const byte = utf8[i];
        var codepoint: u32 = undefined;
        var seq_len: usize = undefined;

        if (byte < 0x80) {
            codepoint = byte;
            seq_len = 1;
        } else if (byte & 0xE0 == 0xC0) {
            if (i + 1 >= utf8.len) return null;
            codepoint = (@as(u32, byte & 0x1F) << 6) | @as(u32, utf8[i + 1] & 0x3F);
            seq_len = 2;
        } else if (byte & 0xF0 == 0xE0) {
            if (i + 2 >= utf8.len) return null;
            codepoint = (@as(u32, byte & 0x0F) << 12) |
                (@as(u32, utf8[i + 1] & 0x3F) << 6) |
                @as(u32, utf8[i + 2] & 0x3F);
            seq_len = 3;
        } else if (byte & 0xF8 == 0xF0) {
            if (i + 3 >= utf8.len) return null;
            codepoint = (@as(u32, byte & 0x07) << 18) |
                (@as(u32, utf8[i + 1] & 0x3F) << 12) |
                (@as(u32, utf8[i + 2] & 0x3F) << 6) |
                @as(u32, utf8[i + 3] & 0x3F);
            seq_len = 4;
        } else {
            return null; // Invalid UTF-8 start byte
        }

        i += seq_len;

        // Encode as UTF-16
        if (codepoint <= 0xFFFF) {
            if (o >= out.len) return null;
            out[o] = @intCast(codepoint);
            o += 1;
        } else {
            // Surrogate pair
            if (o + 1 >= out.len) return null;
            const cp = codepoint - 0x10000;
            out[o] = @intCast(0xD800 + (cp >> 10));
            out[o + 1] = @intCast(0xDC00 + (cp & 0x3FF));
            o += 2;
        }
    }

    // Null-terminate
    if (o >= out.len) return null;
    out[o] = 0;
    return o;
}

test "Windows text conversion preserves URLs while path conversion normalizes separators" {
    const testing = @import("std").testing;
    const text = "https://github.com/SB0LTD/zpm -Dpath=one/two";
    var wide: [128]u16 = undefined;
    var roundtrip: [128]u8 = undefined;
    const len = utf8ToWideText(text, &wide) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 0), wide[len]);
    const bytes = wideToUtf8(wide[0..len], &roundtrip) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(text, roundtrip[0..bytes]);
    const path_len = utf8ToWide("C:/one/two", &wide) orelse return error.TestUnexpectedResult;
    const path_bytes = wideToUtf8(wide[0..path_len], &roundtrip) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("C:\\one\\two", roundtrip[0..path_bytes]);
}

test "Windows text conversion retains non-BMP characters and enforces terminator capacity" {
    const testing = @import("std").testing;
    var wide: [4]u16 = undefined;
    const len = utf8ToWideText("/\xf0\x9f\x8c\x8d", &wide) orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u16, &.{ '/', 0xd83c, 0xdf0d, 0 }, &wide);
    try testing.expectEqual(@as(usize, 3), len);
    try testing.expect(utf8ToWideText("/\xf0\x9f\x8c\x8d", wide[0..3]) == null);
    try testing.expect(utf8ToWideText("\xf0\x9f", &wide) == null);
}

/// Convert a UTF-16LE buffer to UTF-8. Returns the number of bytes written,
/// or null if the buffer is too small.
pub fn wideToUtf8(wide: []const u16, out: []u8) ?usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < wide.len) {
        const cu = wide[i];
        if (cu == 0) break; // null terminator
        var codepoint: u32 = undefined;

        if (cu >= 0xD800 and cu <= 0xDBFF) {
            // High surrogate — need low surrogate
            if (i + 1 >= wide.len) return null;
            const low = wide[i + 1];
            if (low < 0xDC00 or low > 0xDFFF) return null;
            codepoint = 0x10000 + (@as(u32, cu - 0xD800) << 10) + @as(u32, low - 0xDC00);
            i += 2;
        } else {
            codepoint = cu;
            i += 1;
        }

        // Convert '\' → '/' for platform-neutral paths (caller can decide)
        // Actually, keep as-is — callers should handle separators.

        // Encode as UTF-8
        if (codepoint < 0x80) {
            if (o >= out.len) return null;
            out[o] = @intCast(codepoint);
            o += 1;
        } else if (codepoint < 0x800) {
            if (o + 1 >= out.len) return null;
            out[o] = @intCast(0xC0 | (codepoint >> 6));
            out[o + 1] = @intCast(0x80 | (codepoint & 0x3F));
            o += 2;
        } else if (codepoint < 0x10000) {
            if (o + 2 >= out.len) return null;
            out[o] = @intCast(0xE0 | (codepoint >> 12));
            out[o + 1] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
            out[o + 2] = @intCast(0x80 | (codepoint & 0x3F));
            o += 3;
        } else {
            if (o + 3 >= out.len) return null;
            out[o] = @intCast(0xF0 | (codepoint >> 18));
            out[o + 1] = @intCast(0x80 | ((codepoint >> 12) & 0x3F));
            out[o + 2] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
            out[o + 3] = @intCast(0x80 | (codepoint & 0x3F));
            o += 4;
        }
    }
    return o;
}

// ══════════════════════════════════════════════════════════════════════════════
// SB0 native ABI (aarch64-sb0)
// ══════════════════════════════════════════════════════════════════════════════

/// The parts of the SB0 v0 trap ABI that this layer uses. `svc #0` with the
/// opcode in x8 and arguments in x0-x5; the trap returns a value in x0 and an
/// `SB0Error` status in x1 (0 is success) and clobbers x0-x8, x16 and x17.
pub const sb0 = struct {
    pub const Op = enum(u16) {
        process_exit = 0x0000,
        thread_create = 0x0400,
        thread_exit = 0x0401,
        thread_join = 0x0402,
        thread_yield = 0x0403,
        time_now = 0x0800,
        debug_print = 0x0f00,
    };

    /// The most bytes one `debug_print` trap accepts.
    pub const debug_print_max = 4096;

    pub const Result = struct { value: u64, status: u64 };

    /// `SB0 ThreadParams`, 40 bytes: entry, argument (x0 at entry), stack bytes
    /// (0 = the system default), TLS bytes (0 = the image's template + zero
    /// fill), priority, then reserved bytes that must be zero.
    pub const ThreadParams = extern struct {
        entry: u64,
        arg: u64,
        stack_size: u64 = 0,
        tls_size: u64 = 0,
        priority: u8 = 0,
        _reserved: [7]u8 = @splat(0),
    };

    pub fn trap(op: Op, a0: u64, a1: u64, a2: u64) Result {
        var x0: u64 = a0;
        var x1: u64 = a1;
        var x2: u64 = a2;
        asm volatile ("svc #0"
            : [x0] "={x0}" (x0),
              [x1] "={x1}" (x1),
              [x2] "={x2}" (x2),
            : [a0] "{x0}" (x0),
              [a1] "{x1}" (x1),
              [a2] "{x2}" (x2),
              [op] "{x8}" (@as(u64, @intFromEnum(op))),
            : .{ .x3 = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true, .x16 = true, .x17 = true, .memory = true });
        return .{ .value = x0, .status = x1 };
    }

    /// Write bytes to the process's debug console (what stdout and stderr are
    /// on SB0). Returns false when the system refuses a chunk.
    pub fn debugPrint(bytes: []const u8) bool {
        var done: usize = 0;
        while (done < bytes.len) {
            const chunk = @min(bytes.len - done, debug_print_max);
            if (trap(.debug_print, @intFromPtr(bytes.ptr + done), chunk, 0).status != 0) return false;
            done += chunk;
        }
        return true;
    }

    /// The generic timer: CNTVCT_EL0 ticks at CNTFRQ_EL0 Hz, monotonic and
    /// readable from EL0 without a trap.
    pub fn monotonicNs() i64 {
        const ticks = asm volatile ("isb" ++ NEWLINE ++ "mrs %[ticks], cntvct_el0"
            : [ticks] "=r" (-> u64),
        );
        const frequency = asm volatile ("mrs %[frequency], cntfrq_el0"
            : [frequency] "=r" (-> u64),
        );
        if (frequency == 0) return 0;
        const ns = @as(u128, ticks) * 1_000_000_000 / frequency;
        return @intCast(@min(ns, @as(u128, std_maxInt_i64)));
    }

    const NEWLINE = "\n";
    const std_maxInt_i64: u64 = 0x7fff_ffff_ffff_ffff;
};

// ══════════════════════════════════════════════════════════════════════════════
// High-level File Operations (platform-dispatching)
// ══════════════════════════════════════════════════════════════════════════════

/// `Unsupported`: the system has no such facility (SB0 processes have no file system).
pub const OpenError = error{ FileNotFound, AccessDenied, SystemError, Unsupported };

fn linuxOpen(path: []const u8, flags: linux.O, mode: linux.mode_t) OpenError!fd_t {
    var path_buf: [4096]u8 = undefined;
    if (path.len >= path_buf.len) return error.SystemError;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];
    while (true) {
        const result = linux.openat(linux.AT.FDCWD, path_z, flags, mode);
        switch (linux.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .NOENT, .NOTDIR => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            else => return error.SystemError,
        }
    }
}

/// Open a file for reading. Path must be UTF-8 (converted to UTF-16 on Windows).
pub fn openRead(path: []const u8) OpenError!fd_t {
    if (sb0_native) return error.Unsupported;
    if (direct_linux) return linuxOpen(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE + 1]u16 = undefined;
        const len = utf8ToWide(path, &wide_buf) orelse return error.SystemError;
        _ = len;
        const wide_path: LPCWSTR = @ptrCast(&wide_buf);
        const handle = kernel32.CreateFileW(
            wide_path,
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (@intFromPtr(handle) == @as(usize, @bitCast(@as(isize, -1)))) {
            const err = kernel32.GetLastError();
            if (err == ERROR_FILE_NOT_FOUND or err == ERROR_PATH_NOT_FOUND) return error.FileNotFound;
            return error.AccessDenied;
        }
        return handle;
    } else {
        // POSIX: use C library open()
        var path_buf: [4096]u8 = undefined;
        if (path.len >= path_buf.len) return error.SystemError;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];

        const fd = posix.open(path_z, posix.O_RDONLY | posix.O_CLOEXEC);
        if (fd < 0) {
            return error.FileNotFound;
        }
        return fd;
    }
}

/// Create or truncate a file for writing.
pub fn openWrite(path: []const u8) OpenError!fd_t {
    if (sb0_native) return error.Unsupported;
    if (direct_linux) return linuxOpen(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o777);
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE + 1]u16 = undefined;
        const len = utf8ToWide(path, &wide_buf) orelse return error.SystemError;
        _ = len;
        const wide_path: LPCWSTR = @ptrCast(&wide_buf);
        const handle = kernel32.CreateFileW(
            wide_path,
            GENERIC_WRITE,
            FILE_SHARE_READ,
            null,
            CREATE_ALWAYS,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (@intFromPtr(handle) == @as(usize, @bitCast(@as(isize, -1)))) {
            const err = kernel32.GetLastError();
            if (err == ERROR_PATH_NOT_FOUND) return error.FileNotFound;
            return error.AccessDenied;
        }
        return handle;
    } else {
        var path_buf: [4096]u8 = undefined;
        if (path.len >= path_buf.len) return error.SystemError;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];

        const flags = posix.O_WRONLY | posix.O_CREAT | posix.O_TRUNC | posix.O_CLOEXEC;
        const mode: posix.mode_t = posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO;
        const fd = posix.open(path_z, flags, mode);
        if (fd < 0) {
            return error.AccessDenied;
        }
        return fd;
    }
}

/// Read from a file descriptor. Returns number of bytes read, or 0 on EOF/error.
pub fn readFd(fd: fd_t, buf: [*]u8, count: usize) usize {
    if (sb0_native) return 0; // SB0: no readable descriptors (stdin unsupported).
    if (direct_linux) {
        while (true) {
            const result = linux.read(fd, buf, count);
            switch (linux.errno(result)) { .SUCCESS => return result, .INTR => continue, else => return 0 }
        }
    }
    if (native_os == .windows) {
        var bytes_read: DWORD = 0;
        const ok = kernel32.ReadFile(fd, buf, @intCast(@min(count, 0x7FFFFFFF)), &bytes_read, null);
        if (ok == FALSE) return 0;
        return bytes_read;
    } else {
        const ret = posix.read(fd, buf, count);
        if (ret < 0) return 0;
        return @intCast(ret);
    }
}

/// Move a file descriptor's read/write position to `offset` bytes from the
/// start of the file. Returns false when the descriptor cannot seek there.
pub fn seekFd(fd: fd_t, offset: u64) bool {
    if (offset > 0x7fff_ffff_ffff_ffff) return false;
    if (sb0_native) return false;
    const signed: i64 = @intCast(offset);
    if (direct_linux) return linux.errno(linux.lseek(fd, signed, linux.SEEK.SET)) == .SUCCESS;
    if (native_os == .windows) {
        return kernel32.SetFilePointerEx(fd, signed, null, FILE_BEGIN) != FALSE;
    } else {
        return posix.lseek(fd, signed, 0) == signed;
    }
}

/// Write to a file descriptor. Returns number of bytes written, or 0 on error.
pub fn writeFd(fd: fd_t, buf: [*]const u8, count: usize) usize {
    if (sb0_native) {
        // SB0: stdout (1) and stderr (2) are the debug console; nothing else is writable.
        if (fd != 1 and fd != 2) return 0;
        return if (sb0.debugPrint(buf[0..count])) count else 0;
    }
    if (direct_linux) {
        while (true) {
            const result = linux.write(fd, buf, count);
            switch (linux.errno(result)) { .SUCCESS => return result, .INTR => continue, else => return 0 }
        }
    }
    if (native_os == .windows) {
        var bytes_written: DWORD = 0;
        const ok = kernel32.WriteFile(fd, buf, @intCast(@min(count, 0x7FFFFFFF)), &bytes_written, null);
        if (ok == FALSE) return 0;
        return bytes_written;
    } else {
        const ret = posix.write(fd, buf, count);
        if (ret < 0) return 0;
        return @intCast(ret);
    }
}

/// Write all bytes to a file descriptor, looping on partial writes.
/// Returns true if all bytes were written, false on error.
pub fn writeAll(fd: fd_t, data: []const u8) bool {
    var written: usize = 0;
    while (written < data.len) {
        const n = writeFd(fd, data.ptr + written, data.len - written);
        if (n == 0) return false;
        written += n;
    }
    return true;
}

/// Close a file descriptor.
pub fn closeFd(fd: fd_t) void {
    if (sb0_native) return;
    if (direct_linux) { _ = linux.close(fd); return; }
    if (native_os == .windows) {
        _ = kernel32.CloseHandle(fd);
    } else {
        _ = posix.close(fd);
    }
}

/// Get file size. Returns the size in bytes, or 0 on error.
pub fn fileSize(fd: fd_t) u64 {
    if (sb0_native) return 0;
    if (direct_linux) {
        var stat: linux.Statx = undefined;
        const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.SIZE) return 0;
        return stat.size;
    }
    if (native_os == .windows) {
        var high: DWORD = 0;
        const low = kernel32.GetFileSize(fd, &high);
        if (low == INVALID_FILE_SIZE and kernel32.GetLastError() != 0) return 0;
        return (@as(u64, high) << 32) | @as(u64, low);
    } else if (native_os == .linux) {
        // Pinned against the C headers (glibc, musl 64-bit, Bionic r28):
        // offset of st_size and sizeof(struct stat / stat64).
        comptime {
            const expect: [2]usize = switch (native_arch) {
                .x86_64 => .{ 48, 144 },
                .aarch64, .aarch64_be, .riscv64, .loongarch64 => .{ 48, 128 },
                .arm, .armeb, .thumb, .thumbeb => .{ 48, 104 },
                .x86 => .{ 44, 96 },
                else => .{ @offsetOf(posix.Stat, "st_size"), @sizeOf(posix.Stat) },
            };
            if (@offsetOf(posix.Stat, "st_size") != expect[0] or @sizeOf(posix.Stat) != expect[1])
                @compileError("lib/sig/os.sig: posix.Stat layout changed for " ++ @tagName(native_arch));
        }
        var st: posix.Stat = undefined;
        const ret = if (@sizeOf(usize) == 4) posix.fstat64(fd, &st) else posix.fstat(fd, &st);
        if (ret != 0) return 0;
        return @intCast(@max(st.st_size, 0));
    } else {
        // Darwin and other libcs: std.c knows the layout and the symbol
        // (fstat$INODE64 on x86_64 macOS).
        const c = @import("std").c;
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) return 0;
        return @intCast(@max(st.size, 0));
    }
}

/// Get stdout file descriptor.
pub fn stdoutFd() fd_t {
    if (native_os == .windows) {
        return kernel32.GetStdHandle(STD_OUTPUT_HANDLE);
    } else {
        return 1;
    }
}

/// Get stderr file descriptor.
pub fn stderrFd() fd_t {
    if (native_os == .windows) {
        return kernel32.GetStdHandle(STD_ERROR_HANDLE);
    } else {
        return 2;
    }
}

/// Get stdin file descriptor.
pub fn stdinFd() fd_t {
    if (native_os == .windows) {
        return kernel32.GetStdHandle(STD_INPUT_HANDLE);
    } else {
        return 0;
    }
}

// ══════════════════════════════════════════════════════════════════════════════
// Directory Operations
// ══════════════════════════════════════════════════════════════════════════════

/// Allocation-free directory entry used by the Sig build system.
pub const DirEntry = struct {
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    kind: Kind = .other,

    pub const Kind = enum { file, directory, symlink, other };

    pub fn name(self: *const DirEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// List one directory into caller-owned storage. Returns null on an OS error,
/// an overlong entry name, or insufficient output capacity.
pub fn listDir(path: []const u8, entries: []DirEntry) ?usize {
    if (sb0_native) return null;
    if (native_os == .windows) {
        var pattern_utf8: [4096]u8 = undefined;
        if (path.len + 2 > pattern_utf8.len) return null;
        @memcpy(pattern_utf8[0..path.len], path);
        var pattern_len = path.len;
        if (pattern_len > 0 and pattern_utf8[pattern_len - 1] != '\\' and pattern_utf8[pattern_len - 1] != '/') {
            pattern_utf8[pattern_len] = '\\';
            pattern_len += 1;
        }
        pattern_utf8[pattern_len] = '*';
        pattern_len += 1;

        var pattern_wide: [MAX_PATH_WIDE + 1]u16 = undefined;
        _ = utf8ToWide(pattern_utf8[0..pattern_len], &pattern_wide) orelse return null;
        var data: WIN32_FIND_DATAW = undefined;
        const handle = kernel32.FindFirstFileW(@ptrCast(&pattern_wide), &data);
        if (@intFromPtr(handle) == @as(usize, @bitCast(@as(isize, -1)))) return null;
        defer _ = kernel32.FindClose(handle);

        var count: usize = 0;
        while (true) {
            var wide_len: usize = 0;
            while (wide_len < data.cFileName.len and data.cFileName[wide_len] != 0) : (wide_len += 1) {}
            const is_dot = wide_len == 1 and data.cFileName[0] == '.';
            const is_dot_dot = wide_len == 2 and data.cFileName[0] == '.' and data.cFileName[1] == '.';
            if (!is_dot and !is_dot_dot) {
                if (count >= entries.len) return null;
                const entry = &entries[count];
                const name_len = wideToUtf8(data.cFileName[0..wide_len], &entry.name_buf) orelse return null;
                entry.name_len = name_len;
                entry.kind = if (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0)
                    .symlink
                else if (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0)
                    .directory
                else
                    .file;
                count += 1;
            }

            if (kernel32.FindNextFileW(handle, &data) == FALSE) {
                if (kernel32.GetLastError() != ERROR_NO_MORE_FILES) return null;
                break;
            }
        }
        return count;
    }

    var path_buf: [4096]u8 = undefined;
    if (path.len >= path_buf.len) return null;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];
    const dir = posix.opendir(path_z) orelse return null;
    defer _ = posix.closedir(dir);

    var count: usize = 0;
    while (posix.readdir(dir)) |native_entry| {
        var name_len: usize = 0;
        while (name_len < native_entry.d_name.len and native_entry.d_name[name_len] != 0) : (name_len += 1) {}
        const is_dot = name_len == 1 and native_entry.d_name[0] == '.';
        const is_dot_dot = name_len == 2 and native_entry.d_name[0] == '.' and native_entry.d_name[1] == '.';
        if (is_dot or is_dot_dot) continue;
        if (count >= entries.len or name_len > entries[count].name_buf.len) return null;

        const entry = &entries[count];
        @memcpy(entry.name_buf[0..name_len], native_entry.d_name[0..name_len]);
        entry.name_len = name_len;
        entry.kind = switch (native_entry.d_type) {
            posix.DT_REG => .file,
            posix.DT_DIR => .directory,
            posix.DT_LNK => .symlink,
            else => .other,
        };
        count += 1;
    }
    return count;
}

/// Create a single directory. Returns true on success or if already exists.
pub fn mkdir(path: []const u8) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE + 1]u16 = undefined;
        const len = utf8ToWide(path, &wide_buf) orelse return false;
        _ = len;
        const wide_path: LPCWSTR = @ptrCast(&wide_buf);
        const ok = kernel32.CreateDirectoryW(wide_path, null);
        if (ok == FALSE) {
            return kernel32.GetLastError() == ERROR_ALREADY_EXISTS;
        }
        return true;
    } else {
        var path_buf: [4096]u8 = undefined;
        if (path.len >= path_buf.len) return false;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];

        const ret = posix.mkdir(path_z, posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO);
        if (ret != 0) {
            // EEXIST (17) is fine — directory already exists
            // We can't reliably distinguish errno without errno access,
            // but if the path exists, consider success.
            return pathExists(path);
        }
        return true;
    }
}

/// Create a directory path recursively (mkdir -p equivalent).
/// Walks the path and creates each component.
pub fn mkdirRecursive(path: []const u8) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (path.len == 0) return false;

    // Try the fast path first — maybe the directory already exists
    if (pathExists(path)) return true;

    // Walk the path creating each component
    var i: usize = 0;

    // Skip leading separator or drive letter on Windows
    if (native_os == .windows) {
        // Skip "C:\" or similar drive prefix
        if (path.len >= 3 and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) {
            i = 3;
        } else if (path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/')) {
            // UNC path: skip \\server\share
            i = 2;
            // Find end of server name
            while (i < path.len and path[i] != '\\' and path[i] != '/') : (i += 1) {}
            if (i < path.len) i += 1;
            // Find end of share name
            while (i < path.len and path[i] != '\\' and path[i] != '/') : (i += 1) {}
            if (i < path.len) i += 1;
        } else if (path[0] == '\\' or path[0] == '/') {
            i = 1;
        }
    } else {
        if (path[0] == '/') i = 1;
    }

    while (i <= path.len) {
        // Find next separator or end
        while (i < path.len and path[i] != '/' and path[i] != '\\') : (i += 1) {}

        if (i > 0) {
            const component = path[0..i];
            if (!pathExists(component)) {
                if (!mkdir(component)) return false;
            }
        }

        i += 1; // skip separator
    }

    return true;
}

/// Check if a path exists (file or directory).
pub fn pathExists(path: []const u8) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE + 1]u16 = undefined;
        const len = utf8ToWide(path, &wide_buf) orelse return false;
        _ = len;
        const wide_path: LPCWSTR = @ptrCast(&wide_buf);
        const attrs = kernel32.GetFileAttributesW(wide_path);
        return attrs != 0xFFFFFFFF; // INVALID_FILE_ATTRIBUTES
    } else {
        // Use open with O_RDONLY to check existence, then close
        var path_buf: [4096]u8 = undefined;
        if (path.len >= path_buf.len) return false;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];

        const fd = posix.open(path_z, posix.O_RDONLY | posix.O_CLOEXEC);
        if (fd < 0) return false;
        _ = posix.close(fd);
        return true;
    }
}

/// Get the current working directory into a caller-provided buffer.
/// Returns the slice of the buffer containing the path, or null on failure.
pub fn getCwd(buf: []u8) ?[]u8 {
    if (sb0_native) return null; // SB0: unsupported.
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE]u16 = undefined;
        const n = kernel32.GetCurrentDirectoryW(@intCast(wide_buf.len), @ptrCast(&wide_buf));
        if (n == 0) return null;
        const wide_slice = wide_buf[0..n];
        const utf8_len = wideToUtf8(wide_slice, buf) orelse return null;
        return buf[0..utf8_len];
    } else {
        const result = posix.getcwd(buf.ptr, buf.len);
        if (result == null) return null;
        // getcwd returns a pointer to buf on success, with null-terminated string
        var len: usize = 0;
        while (len < buf.len and buf[len] != 0) : (len += 1) {}
        if (len == 0) return null;
        return buf[0..len];
    }
}

// ══════════════════════════════════════════════════════════════════════════════
// Threading
// ══════════════════════════════════════════════════════════════════════════════

pub const ThreadHandle = if (native_os == .windows) HANDLE else u64;

/// Thread start function type for cross-platform thread creation.
/// The thread function receives an opaque context pointer.
pub const ThreadFn = *const fn (?*anyopaque) void;

/// Spawn a new OS thread that executes `func(arg)`.
/// Returns the thread handle on success, or null on failure.
pub fn threadSpawn(func: ThreadFn, arg: ?*anyopaque) ?ThreadHandle {
    if (sb0_native) {
        const Wrapper = struct {
            // Entered with x0 = the context and no return address: the thread
            // ends with `thread_exit`, never by returning.
            fn threadEntry(param: u64) callconv(.c) noreturn {
                const ctx: *ThreadCtx = @ptrFromInt(param);
                const func_ = ctx.func;
                const arg_ = ctx.arg;
                @atomicStore(bool, &ctx.in_use, false, .release);
                func_(arg_);
                while (true) _ = sb0.trap(.thread_exit, 0, 0, 0);
            }
        };
        const ctx = allocThreadCtx(func, arg) orelse return null;
        const params: sb0.ThreadParams = .{
            .entry = @intFromPtr(&Wrapper.threadEntry),
            .arg = @intFromPtr(ctx),
            .stack_size = 1024 * 1024,
        };
        const result = sb0.trap(.thread_create, @intFromPtr(&params), 0, 0);
        if (result.status != 0) {
            @atomicStore(bool, &ctx.in_use, false, .release);
            return null;
        }
        return result.value;
    }
    if (native_os == .windows) {
        const Wrapper = struct {
            fn threadProc(param: ?LPVOID) callconv(.winapi) DWORD {
                const ctx: *ThreadCtx = @ptrCast(@alignCast(param.?));
                ctx.func(ctx.arg);
                return 0;
            }
        };

        // We need a small trampoline struct on a stable address.
        // Use a static pool of thread contexts (bounded by MAX_THREADS).
        const ctx = allocThreadCtx(func, arg) orelse return null;
        const handle = kernel32.CreateThread(
            null,
            0, // default stack size
            &Wrapper.threadProc,
            @ptrCast(ctx),
            0, // run immediately
            null,
        );
        return handle;
    } else {
        const Wrapper = struct {
            fn threadStart(param: ?*anyopaque) callconv(.c) ?*anyopaque {
                const ctx: *ThreadCtx = @ptrCast(@alignCast(param.?));
                ctx.func(ctx.arg);
                return null;
            }
        };

        const ctx = allocThreadCtx(func, arg) orelse return null;
        var tid: u64 = 0;

        // The build runner keeps large fixed-capacity buffers (a ~1 MiB
        // Command_Buffer, plus PATH-sized scratch) on the worker-thread stack.
        // The default pthread stack is only 512 KiB on macOS, so a worker
        // overflows and aborts the moment it constructs a Command_Buffer. Give
        // each worker a generous stack. glibc's default is 8 MiB; we request
        // 16 MiB uniformly so both platforms have ample headroom.
        const WORKER_STACK_SIZE: usize = 16 * 1024 * 1024;
        var attr: posix.PthreadAttr = .{};
        if (posix.pthread_attr_init(&attr) == 0) {
            _ = posix.pthread_attr_setstacksize(&attr, WORKER_STACK_SIZE);
            const ret = posix.pthread_create(&tid, @ptrCast(&attr), &Wrapper.threadStart, @ptrCast(ctx));
            _ = posix.pthread_attr_destroy(&attr);
            if (ret != 0) return null;
            return tid;
        }

        // Fallback: attr init failed; spawn with the default stack.
        const ret = posix.pthread_create(&tid, null, &Wrapper.threadStart, @ptrCast(ctx));
        if (ret != 0) return null;
        return tid;
    }
}

/// Wait for a thread to finish.
pub fn threadJoin(handle: ThreadHandle) void {
    if (sb0_native) {
        // Timeout 0 waits without a deadline.
        _ = sb0.trap(.thread_join, handle, 0, 0);
        return;
    }
    if (native_os == .windows) {
        _ = kernel32.WaitForSingleObject(handle, INFINITE);
        _ = kernel32.CloseHandle(handle);
    } else {
        _ = posix.pthread_join(handle, null);
    }
}

// Thread context pool — fixed capacity for the build runner's thread pool.
const MAX_THREAD_CONTEXTS = 128;

const ThreadCtx = struct {
    func: ThreadFn,
    arg: ?*anyopaque,
    in_use: bool = false,
};

fn noopThreadFn(_: ?*anyopaque) void {}

var thread_ctx_pool: [MAX_THREAD_CONTEXTS]ThreadCtx = @as([MAX_THREAD_CONTEXTS]ThreadCtx, @splat(.{
    .func = &noopThreadFn,
    .arg = null,
    .in_use = false,
}));

fn allocThreadCtx(func: ThreadFn, arg: ?*anyopaque) ?*ThreadCtx {
    for (&thread_ctx_pool) |*ctx| {
        if (sb0_native) {
            // SB0 threads hand their context back as they start, so claim it atomically.
            if (@cmpxchgStrong(bool, &ctx.in_use, false, true, .acquire, .monotonic) != null) continue;
            ctx.func = func;
            ctx.arg = arg;
            return ctx;
        }
        if (!ctx.in_use) {
            ctx.func = func;
            ctx.arg = arg;
            ctx.in_use = true;
            return ctx;
        }
    }
    return null;
}

// ══════════════════════════════════════════════════════════════════════════════
// Synchronization — Mutex
// ══════════════════════════════════════════════════════════════════════════════

pub const MutexImpl = if (sb0_native) struct {
    // SB0: a test-and-set lock that yields the CPU while another thread holds it.
    state: u32 = 0,

    pub fn initInPlace(self: *MutexImpl) void {
        self.state = 0;
    }

    pub fn lock(self: *MutexImpl) void {
        while (@cmpxchgWeak(u32, &self.state, 0, 1, .acquire, .monotonic) != null)
            _ = sb0.trap(.thread_yield, 0, 0, 0);
    }

    pub fn unlock(self: *MutexImpl) void {
        @atomicStore(u32, &self.state, 0, .release);
    }
} else if (native_os == .windows) struct {
    srwlock: SRWLOCK = SRWLOCK_INIT,

    /// No-op on Windows: SRWLOCK_INIT is a valid zero-initialized lock.
    pub fn initInPlace(self: *MutexImpl) void {
        self.srwlock = SRWLOCK_INIT;
    }

    pub fn lock(self: *MutexImpl) void {
        kernel32.AcquireSRWLockExclusive(&self.srwlock);
    }

    pub fn unlock(self: *MutexImpl) void {
        kernel32.ReleaseSRWLockExclusive(&self.srwlock);
    }
} else struct {
    // Pthread-based mutex for POSIX hosts
    pmutex: posix.PthreadMutex = .{},

    /// Initialize the pthread mutex explicitly. Required on macOS, where a
    /// zeroed pthread_mutex_t is not a usable object. On Linux this is
    /// equivalent to the zero default but harmless.
    pub fn initInPlace(self: *MutexImpl) void {
        _ = posix.pthread_mutex_init(&self.pmutex, null);
    }

    pub fn lock(self: *MutexImpl) void {
        _ = posix.pthread_mutex_lock(&self.pmutex);
    }

    pub fn unlock(self: *MutexImpl) void {
        _ = posix.pthread_mutex_unlock(&self.pmutex);
    }
};

// ══════════════════════════════════════════════════════════════════════════════
// Synchronization — Condition Variable
// ══════════════════════════════════════════════════════════════════════════════

pub const ConditionImpl = if (sb0_native) struct {
    // SB0: a sequence number; waiters release the mutex, yield until it moves,
    // then take the mutex back. Spurious wake-ups are allowed, as with pthreads.
    sequence: u32 = 0,

    pub fn initInPlace(self: *ConditionImpl) void {
        self.sequence = 0;
    }

    pub fn wait(self: *ConditionImpl, mutex: *MutexImpl) void {
        const seen = @atomicLoad(u32, &self.sequence, .acquire);
        mutex.unlock();
        while (@atomicLoad(u32, &self.sequence, .acquire) == seen)
            _ = sb0.trap(.thread_yield, 0, 0, 0);
        mutex.lock();
    }

    /// Wait until signaled or until `timeout_ms` passed, whichever is first.
    pub fn timedWait(self: *ConditionImpl, mutex: *MutexImpl, timeout_ms: u32) void {
        const seen = @atomicLoad(u32, &self.sequence, .acquire);
        const deadline = sb0.monotonicNs() +| @as(i64, timeout_ms) * 1_000_000;
        mutex.unlock();
        while (@atomicLoad(u32, &self.sequence, .acquire) == seen and sb0.monotonicNs() < deadline)
            _ = sb0.trap(.thread_yield, 0, 0, 0);
        mutex.lock();
    }

    pub fn signal(self: *ConditionImpl) void {
        _ = @atomicRmw(u32, &self.sequence, .Add, 1, .release);
    }

    pub fn broadcast(self: *ConditionImpl) void {
        _ = @atomicRmw(u32, &self.sequence, .Add, 1, .release);
    }
} else if (native_os == .windows) struct {
    cond_var: CONDITION_VARIABLE = CONDITION_VARIABLE_INIT,

    /// No-op on Windows: CONDITION_VARIABLE_INIT is a valid zero-init value.
    pub fn initInPlace(self: *ConditionImpl) void {
        self.cond_var = CONDITION_VARIABLE_INIT;
    }

    pub fn wait(self: *ConditionImpl, mutex: *MutexImpl) void {
        _ = kernel32.SleepConditionVariableSRW(
            &self.cond_var,
            &mutex.srwlock,
            INFINITE,
            0,
        );
    }

    /// Wait until signaled or until `timeout_ms` passed, whichever is first.
    pub fn timedWait(self: *ConditionImpl, mutex: *MutexImpl, timeout_ms: u32) void {
        _ = kernel32.SleepConditionVariableSRW(&self.cond_var, &mutex.srwlock, timeout_ms, 0);
    }

    pub fn signal(self: *ConditionImpl) void {
        kernel32.WakeConditionVariable(&self.cond_var);
    }

    pub fn broadcast(self: *ConditionImpl) void {
        kernel32.WakeAllConditionVariable(&self.cond_var);
    }
} else struct {
    // Pthread-based condition variable for POSIX hosts
    pcond: posix.PthreadCond = .{},

    /// Initialize the pthread condition explicitly. Required on macOS, where a
    /// zeroed pthread_cond_t is not a usable object.
    pub fn initInPlace(self: *ConditionImpl) void {
        _ = posix.pthread_cond_init(&self.pcond, null);
    }

    pub fn wait(self: *ConditionImpl, mutex: *MutexImpl) void {
        _ = posix.pthread_cond_wait(&self.pcond, &mutex.pmutex);
    }

    /// Wait until signaled or until `timeout_ms` passed, whichever is first.
    pub fn timedWait(self: *ConditionImpl, mutex: *MutexImpl, timeout_ms: u32) void {
        var deadline: posix.timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        _ = posix.clock_gettime(posix.CLOCK_REALTIME, &deadline);
        deadline.tv_sec += timeout_ms / 1000;
        deadline.tv_nsec += @as(i64, timeout_ms % 1000) * 1_000_000;
        if (deadline.tv_nsec >= 1_000_000_000) {
            deadline.tv_sec += 1;
            deadline.tv_nsec -= 1_000_000_000;
        }
        _ = posix.pthread_cond_timedwait(&self.pcond, &mutex.pmutex, &deadline);
    }

    pub fn signal(self: *ConditionImpl) void {
        _ = posix.pthread_cond_signal(&self.pcond);
    }

    pub fn broadcast(self: *ConditionImpl) void {
        _ = posix.pthread_cond_broadcast(&self.pcond);
    }
};

// ══════════════════════════════════════════════════════════════════════════════
// Clock
// ══════════════════════════════════════════════════════════════════════════════

/// Returns the current monotonic time in nanoseconds.
pub fn clockMonotonicNs() i64 {
    if (sb0_native) return sb0.monotonicNs();
    if (direct_linux) {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
        return @as(i64, @intCast(ts.sec)) * 1000000000 + @as(i64, @intCast(ts.nsec));
    }
    if (native_os == .windows) {
        var counter: LARGE_INTEGER = 0;
        var frequency: LARGE_INTEGER = 0;
        _ = kernel32.QueryPerformanceCounter(&counter);
        _ = kernel32.QueryPerformanceFrequency(&frequency);
        if (frequency == 0) return 0;
        // Convert to nanoseconds: counter * 1_000_000_000 / frequency
        // Use 128-bit math to avoid overflow
        const ns_per_sec: i64 = 1_000_000_000;
        // Split to avoid overflow: (counter / freq) * 1e9 + (counter % freq) * 1e9 / freq
        const whole = @divTrunc(counter, frequency) * ns_per_sec;
        const remainder = @mod(counter, frequency) * ns_per_sec;
        return whole + @divTrunc(remainder, frequency);
    } else {
        var ts: posix.timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        _ = posix.clock_gettime(posix.CLOCK_MONOTONIC, &ts);
        return @as(i64, ts.tv_sec) * 1_000_000_000 + @as(i64, ts.tv_nsec);
    }
}

/// Sleep the calling thread for `ms` milliseconds.
pub fn sleepMs(ms: u32) void {
    if (sb0_native) {
        const until = sb0.monotonicNs() + @as(i64, ms) * 1_000_000;
        while (sb0.monotonicNs() < until) _ = sb0.trap(.thread_yield, 0, 0, 0);
        return;
    }
    if (native_os == .windows) {
        kernel32.Sleep(ms);
        return;
    }
    if (direct_linux) {
        var request: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * 1_000_000) };
        var remaining: linux.timespec = undefined;
        while (linux.errno(linux.nanosleep(&request, &remaining)) == .INTR) request = remaining;
        return;
    }
    var request: posix.timespec = .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast(@as(u64, ms % 1000) * 1_000_000) };
    var remaining: posix.timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
    while (posix.nanosleep(&request, &remaining) != 0) request = remaining;
}

// ══════════════════════════════════════════════════════════════════════════════
// Files shared between processes
// ══════════════════════════════════════════════════════════════════════════════

/// Open a file for reading and writing, creating it when it does not exist
/// (mode 0666 less the umask, so other users on the machine can share it when
/// the umask allows). Existing contents are kept.
pub fn openReadWriteCreate(path: []const u8) OpenError!fd_t {
    if (sb0_native) return error.Unsupported;
    if (direct_linux) return linuxOpen(path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o666);
    if (native_os == .windows) {
        var wide_buf: [MAX_PATH_WIDE + 1]u16 = undefined;
        _ = utf8ToWide(path, &wide_buf) orelse return error.SystemError;
        const wide_path: LPCWSTR = @ptrCast(&wide_buf);
        const handle = kernel32.CreateFileW(
            wide_path,
            GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null,
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (@intFromPtr(handle) == @as(usize, @bitCast(@as(isize, -1)))) {
            const err = kernel32.GetLastError();
            if (err == ERROR_PATH_NOT_FOUND) return error.FileNotFound;
            return error.AccessDenied;
        }
        return handle;
    } else {
        var path_buf: [4096]u8 = undefined;
        if (path.len >= path_buf.len) return error.SystemError;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];
        const mode: posix.mode_t = 0o666;
        const fd = posix.open(path_z, posix.O_RDWR | posix.O_CREAT | posix.O_CLOEXEC, mode);
        if (fd < 0) return error.AccessDenied;
        return fd;
    }
}

/// Wait until this process holds an exclusive lock on the whole file. Locks
/// are advisory (only processes that also lock are held back) and belong to
/// the open file: the system releases them when the descriptor is closed or
/// the process ends, so a crashed holder never leaves a file locked.
/// False when the system refused the lock.
pub fn lockFileExclusive(fd: fd_t) bool {
    if (sb0_native) return false;
    if (direct_linux) {
        while (true) {
            switch (linux.errno(linux.flock(fd, 2))) { // LOCK_EX
                .SUCCESS => return true,
                .INTR => continue,
                else => return false,
            }
        }
    }
    if (native_os == .windows) {
        var overlapped: OVERLAPPED = .{};
        return kernel32.LockFileEx(fd, LOCKFILE_EXCLUSIVE_LOCK, 0, 0xffff_ffff, 0xffff_ffff, &overlapped) != FALSE;
    }
    var attempts: u32 = 0;
    while (posix.flock(fd, posix.LOCK_EX) != 0) : (attempts += 1) {
        // EINTR is the only failure worth retrying, and libc does not say
        // which one it was without errno: retry a few times, then give up.
        if (attempts == 16) return false;
    }
    return true;
}

/// Release a lock taken with lockFileExclusive.
pub fn unlockFile(fd: fd_t) void {
    if (sb0_native) return;
    if (direct_linux) {
        _ = linux.flock(fd, 8); // LOCK_UN
        return;
    }
    if (native_os == .windows) {
        var overlapped: OVERLAPPED = .{};
        _ = kernel32.UnlockFileEx(fd, 0, 0xffff_ffff, 0xffff_ffff, &overlapped);
        return;
    }
    _ = posix.flock(fd, posix.LOCK_UN);
}

test "shared files: a locked file can be read, rewritten and unlocked" {
    const std = @import("std");
    if (native_os != .windows and native_os != .linux and native_os != .macos) return;
    // One fixed name in the temp directory, reused by every run (there is no
    // delete here).
    var path_buf: [600]u8 = undefined;
    const path = if (native_os == .windows) blk: {
        const name = [_:0]u16{ 'T', 'E', 'M', 'P' };
        var wide: [260]u16 = undefined;
        const n = kernel32.GetEnvironmentVariableW(&name, &wide, wide.len);
        if (n == 0 or n >= wide.len) return error.SkipZigTest;
        const len = wideToUtf8(wide[0..n], &path_buf) orelse return error.SkipZigTest;
        const suffix = "\\sig-os-lock-test.bin";
        @memcpy(path_buf[len..][0..suffix.len], suffix);
        break :blk path_buf[0 .. len + suffix.len];
    } else "/tmp/sig-os-lock-test.bin";
    const fd = try openReadWriteCreate(path);
    defer closeFd(fd);
    try std.testing.expect(lockFileExclusive(fd));
    try std.testing.expect(writeAll(fd, "ledger"));
    try std.testing.expect(seekFd(fd, 0));
    var buf: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), readFd(fd, &buf, buf.len));
    try std.testing.expectEqualStrings("ledger", &buf);
    unlockFile(fd);
    // A second descriptor of the same file takes the lock once it is free.
    const again = try openReadWriteCreate(path);
    defer closeFd(again);
    try std.testing.expect(lockFileExclusive(again));
    unlockFile(again);
    const before = clockMonotonicNs();
    sleepMs(20);
    try std.testing.expect(clockMonotonicNs() - before >= 15 * std.time.ns_per_ms);
}

// ══════════════════════════════════════════════════════════════════════════════
// Memory accounting
// ══════════════════════════════════════════════════════════════════════════════

/// The process handle these functions take: a HANDLE on Windows, a pid elsewhere.
pub const process_t = if (native_os == .windows) HANDLE else i32;

/// The value of a `Name:   <number> kB` line in a /proc text file, in bytes.
fn procKilobytes(text: []const u8, name: []const u8) ?u64 {
    var line_start: usize = 0;
    while (line_start < text.len) {
        var line_end = line_start;
        while (line_end < text.len and text[line_end] != '\n') line_end += 1;
        const line = text[line_start..line_end];
        line_start = line_end + 1;
        if (line.len <= name.len or line[name.len] != ':') continue;
        var same = true;
        for (name, line[0..name.len]) |a, b| {
            if (a != b) same = false;
        }
        if (!same) continue;
        var i = name.len + 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i == line.len or line[i] < '0' or line[i] > '9') return null;
        var value: u64 = 0;
        while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
            value = value *| 10 +| (line[i] - '0');
        }
        return value *| 1024;
    }
    return null;
}

/// The unsigned decimal number a text starts with, or null ("max", empty).
fn decimalAtStart(text: []const u8) ?u64 {
    if (text.len == 0 or text[0] < '0' or text[0] > '9') return null;
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') break;
        value = value *| 10 +| (c - '0');
    }
    return value;
}

/// Read the start of a small text file into `buf`; the bytes read.
fn readSmallFile(path: []const u8, buf: []u8) []const u8 {
    const fd = openRead(path) catch return buf[0..0];
    defer closeFd(fd);
    var filled: usize = 0;
    while (filled < buf.len) {
        const n = readFd(fd, buf.ptr + filled, buf.len - filled);
        if (n == 0) break;
        filled += n;
    }
    return buf[0..filled];
}

/// Physical memory that new processes can use without pushing the machine
/// into swap, in bytes; 0 when the system does not say.
///
/// Linux: `MemAvailable` of /proc/meminfo, and no more than the headroom of
/// the cgroup v2 memory limit at /sys/fs/cgroup when there is one (a
/// container). Windows: available physical memory. macOS: free plus inactive
/// pages.
pub fn availableMemoryBytes() u64 {
    if (sb0_native) return 0; // SB0: unsupported.
    if (native_os == .windows) {
        var status: MEMORYSTATUSEX = .{};
        if (kernel32.GlobalMemoryStatusEx(&status) == FALSE) return 0;
        return status.ullAvailPhys;
    }
    if (native_os == .linux) {
        var buf: [4096]u8 = undefined;
        var available = procKilobytes(readSmallFile("/proc/meminfo", &buf), "MemAvailable") orelse return 0;
        var limit_buf: [64]u8 = undefined;
        var usage_buf: [64]u8 = undefined;
        if (decimalAtStart(readSmallFile("/sys/fs/cgroup/memory.max", &limit_buf))) |limit| {
            const usage = decimalAtStart(readSmallFile("/sys/fs/cgroup/memory.current", &usage_buf)) orelse 0;
            available = @min(available, limit -| usage);
        }
        return available;
    }
    if (native_os == .macos) {
        const host = posix.mach_host_self();
        var page_size: usize = 0;
        if (posix.host_page_size(host, &page_size) != 0) return 0;
        var statistics: posix.VmStatistics64 = .{};
        var count: u32 = @sizeOf(posix.VmStatistics64) / @sizeOf(u32);
        if (posix.host_statistics64(host, posix.HOST_VM_INFO64, &statistics, &count) != 0) return 0;
        return (@as(u64, statistics.free_count) + statistics.inactive_count) * page_size;
    }
    return 0;
}

/// The resident memory of a running process, in bytes: its peak so far where
/// the system keeps one (Linux `VmHWM`, Windows peak working set), its current
/// resident size on macOS. 0 when the process has exited or the system does
/// not say. The caller must still own the process (not yet waited for), or the
/// pid may belong to another process.
pub fn processResidentBytes(process: process_t) u64 {
    if (sb0_native) return 0; // SB0: unsupported.
    if (native_os == .windows) {
        var counters: PROCESS_MEMORY_COUNTERS = .{};
        if (kernel32.K32GetProcessMemoryInfo(process, &counters, @sizeOf(PROCESS_MEMORY_COUNTERS)) == FALSE) return 0;
        return counters.PeakWorkingSetSize;
    }
    if (native_os == .linux) {
        if (process <= 0) return 0;
        var path_buf: [32]u8 = undefined;
        const prefix = "/proc/";
        const suffix = "/status";
        @memcpy(path_buf[0..prefix.len], prefix);
        var len: usize = prefix.len;
        var digits: [12]u8 = undefined;
        var digit_count: usize = 0;
        var pid: u32 = @intCast(process);
        while (pid > 0) : (pid /= 10) {
            digits[digit_count] = @intCast('0' + pid % 10);
            digit_count += 1;
        }
        while (digit_count > 0) {
            digit_count -= 1;
            path_buf[len] = digits[digit_count];
            len += 1;
        }
        @memcpy(path_buf[len..][0..suffix.len], suffix);
        len += suffix.len;
        var buf: [4096]u8 = undefined;
        return procKilobytes(readSmallFile(path_buf[0..len], &buf), "VmHWM") orelse 0;
    }
    if (native_os == .macos) {
        var info: posix.RusageInfoV0 = .{};
        if (posix.proc_pid_rusage(process, 0, &info) != 0) return 0;
        return info.ri_resident_size;
    }
    return 0;
}

test "proc text files: kilobyte lines and leading numbers" {
    const std = @import("std");
    const meminfo = "MemTotal:       16230620 kB\nMemFree:          812340 kB\nMemAvailable:   15322100 kB\nBuffers:           30200 kB\n";
    try std.testing.expectEqual(@as(?u64, 15322100 * 1024), procKilobytes(meminfo, "MemAvailable"));
    try std.testing.expectEqual(@as(?u64, 16230620 * 1024), procKilobytes(meminfo, "MemTotal"));
    // A name that is only the start of a line's name does not match it.
    try std.testing.expectEqual(@as(?u64, null), procKilobytes(meminfo, "Mem"));
    try std.testing.expectEqual(@as(?u64, null), procKilobytes(meminfo, "SwapFree"));
    const status = "Name:\tsig\nVmPeak:\t 9000000 kB\nVmHWM:\t  5300000 kB\nVmRSS:\t  120000 kB\n";
    try std.testing.expectEqual(@as(?u64, 5300000 * 1024), procKilobytes(status, "VmHWM"));
    // The status of a zombie has no Vm lines.
    try std.testing.expectEqual(@as(?u64, null), procKilobytes("Name:\tsig\nState:\tZ (zombie)\n", "VmHWM"));
    try std.testing.expectEqual(@as(?u64, 8589934592), decimalAtStart("8589934592\n"));
    try std.testing.expectEqual(@as(?u64, null), decimalAtStart("max\n"));
    try std.testing.expectEqual(@as(?u64, null), decimalAtStart(""));
}

test "memory accounting: this machine has available memory" {
    const std = @import("std");
    if (native_os != .windows and native_os != .linux and native_os != .macos) return;
    const available = availableMemoryBytes();
    try std.testing.expect(available > 16 * 1024 * 1024);
    try std.testing.expect(available < 1 << 60);
}

// ══════════════════════════════════════════════════════════════════════════════
// Process Control
// ══════════════════════════════════════════════════════════════════════════════

/// Terminate the current process with the given exit code. Does not return.
pub fn exitProcess(code: u8) noreturn {
    if (sb0_native) {
        _ = sb0.trap(.process_exit, code, 0, 0);
        while (true) _ = sb0.trap(.thread_yield, 0, 0, 0);
    }
    if (direct_linux) linux.exit_group(code);
    if (native_os == .windows) {
        kernel32.ExitProcess(code);
    } else {
        posix._exit(@intCast(code));
    }
}

// ══════════════════════════════════════════════════════════════════════════════
// Networking — Socket Primitives
// ══════════════════════════════════════════════════════════════════════════════
//
// BSD socket API for TCP networking. Used by lib/sig/http.sig for HTTP
// client and server functionality. Platform-dispatched: Winsock2 on Windows,
// libc sockets on POSIX.

/// Platform socket handle type.
pub const socket_t = if (native_os == .windows) usize else i32;

/// Invalid socket sentinel.
pub const INVALID_SOCKET: socket_t = if (native_os == .windows) ~@as(usize, 0) else -1;

/// sockaddr_in for IPv4 connections (16 bytes, matches platform layout).
pub const sockaddr_in = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0, // network byte order (big-endian)
    sin_addr: [4]u8 = .{ 0, 0, 0, 0 },
    sin_zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
};

/// Address family: IPv4
pub const AF_INET: u16 = 2;
/// Socket type: stream (TCP)
pub const SOCK_STREAM: i32 = 1;
/// Protocol: TCP
pub const IPPROTO_TCP: i32 = 6;
/// Socket level for setsockopt
pub const SOL_SOCKET: i32 = if (native_os == .windows) 0xFFFF else 1;
/// Reuse address option
pub const SO_REUSEADDR: i32 = if (native_os == .windows) 0x0004 else 2;
/// Shutdown both directions
pub const SHUT_RDWR: i32 = if (native_os == .windows) 2 else 2;

// ── Windows Winsock2 Externs ────────────────────────────────────────────────

pub const winsock = if (native_os == .windows) struct {
    pub extern "ws2_32" fn WSAStartup(
        wVersionRequired: u16,
        lpWSAData: *anyopaque,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;

    pub extern "ws2_32" fn socket(
        af: i32,
        sock_type: i32,
        protocol: i32,
    ) callconv(.winapi) usize;

    pub extern "ws2_32" fn bind(
        s: usize,
        addr: *const anyopaque,
        namelen: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn listen(
        s: usize,
        backlog: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn accept(
        s: usize,
        addr: ?*anyopaque,
        addrlen: ?*i32,
    ) callconv(.winapi) usize;

    pub extern "ws2_32" fn connect(
        s: usize,
        addr: *const anyopaque,
        namelen: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn send(
        s: usize,
        buf: [*]const u8,
        len: i32,
        flags: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn recv(
        s: usize,
        buf: [*]u8,
        len: i32,
        flags: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn closesocket(
        s: usize,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn setsockopt(
        s: usize,
        level: i32,
        optname: i32,
        optval: *const anyopaque,
        optlen: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn shutdown(
        s: usize,
        how: i32,
    ) callconv(.winapi) i32;

    pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

    pub const SOCKET_ERROR: i32 = -1;
    pub const WSADATA_SIZE = 408; // sizeof(WSADATA) on x64
} else struct {};

// ── POSIX Socket Externs ────────────────────────────────────────────────────
// (Added to posix namespace would require reopening the struct, so we use a
//  separate namespace for socket-specific calls.)

pub const posix_sock = if (native_os != .windows) struct {
    pub extern "c" fn socket(domain: i32, sock_type: i32, protocol: i32) callconv(.c) i32;
    pub extern "c" fn bind(sockfd: i32, addr: *const anyopaque, addrlen: u32) callconv(.c) i32;
    pub extern "c" fn listen(sockfd: i32, backlog: i32) callconv(.c) i32;
    pub extern "c" fn accept(sockfd: i32, addr: ?*anyopaque, addrlen: ?*u32) callconv(.c) i32;
    pub extern "c" fn connect(sockfd: i32, addr: *const anyopaque, addrlen: u32) callconv(.c) i32;
    pub extern "c" fn send(sockfd: i32, buf: [*]const u8, len: usize, flags: i32) callconv(.c) isize;
    pub extern "c" fn recv(sockfd: i32, buf: [*]u8, len: usize, flags: i32) callconv(.c) isize;
    pub extern "c" fn setsockopt(sockfd: i32, level: i32, optname: i32, optval: *const anyopaque, optlen: u32) callconv(.c) i32;
    pub extern "c" fn shutdown(sockfd: i32, how: i32) callconv(.c) i32;
    // close() is already in posix namespace — reuse os.posix.close for socket fds
} else struct {};

// ── High-Level Socket Operations ────────────────────────────────────────────

/// Initialize the networking subsystem. On Windows, calls WSAStartup.
/// On POSIX, this is a no-op. Must be called before any socket operations.
/// Returns true on success.
var wsa_initialized: bool = false;

pub fn netInit() bool {
    if (sb0_native) return false; // SB0: no BSD sockets; networking goes through the system's own channels.
    if (native_os == .windows) {
        if (wsa_initialized) return true;
        var wsa_data: [winsock.WSADATA_SIZE]u8 = @as([winsock.WSADATA_SIZE]u8, @splat(0));
        const ret = winsock.WSAStartup(0x0202, @ptrCast(&wsa_data)); // Version 2.2
        if (ret != 0) return false;
        wsa_initialized = true;
        return true;
    } else {
        return true; // No-op on POSIX
    }
}

/// Create a TCP socket. Returns INVALID_SOCKET on failure.
pub fn socketCreate() socket_t {
    if (sb0_native) return INVALID_SOCKET; // SB0: unsupported.
    if (!netInit()) return INVALID_SOCKET;
    if (native_os == .windows) {
        const s = winsock.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (s == ~@as(usize, 0)) return INVALID_SOCKET;
        return s;
    } else {
        const fd = posix_sock.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (fd < 0) return INVALID_SOCKET;
        return fd;
    }
}

/// Bind a socket to an address. Returns true on success.
pub fn socketBind(sock: socket_t, addr: *const sockaddr_in) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (native_os == .windows) {
        return winsock.bind(sock, @ptrCast(addr), @sizeOf(sockaddr_in)) == 0;
    } else {
        return posix_sock.bind(sock, @ptrCast(addr), @sizeOf(sockaddr_in)) == 0;
    }
}

/// Listen on a bound socket. Returns true on success.
pub fn socketListen(sock: socket_t, backlog: i32) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (native_os == .windows) {
        return winsock.listen(sock, backlog) == 0;
    } else {
        return posix_sock.listen(sock, backlog) == 0;
    }
}

/// Accept a connection on a listening socket. Returns INVALID_SOCKET on failure.
pub fn socketAccept(sock: socket_t) socket_t {
    if (sb0_native) return INVALID_SOCKET; // SB0: unsupported.
    if (native_os == .windows) {
        const client = winsock.accept(sock, null, null);
        if (client == ~@as(usize, 0)) return INVALID_SOCKET;
        return client;
    } else {
        const client = posix_sock.accept(sock, null, null);
        if (client < 0) return INVALID_SOCKET;
        return client;
    }
}

/// Connect a socket to an address. Returns true on success.
pub fn socketConnect(sock: socket_t, addr: *const sockaddr_in) bool {
    if (sb0_native) return false; // SB0: unsupported.
    if (native_os == .windows) {
        return winsock.connect(sock, @ptrCast(addr), @sizeOf(sockaddr_in)) == 0;
    } else {
        return posix_sock.connect(sock, @ptrCast(addr), @sizeOf(sockaddr_in)) == 0;
    }
}

/// Send data on a connected socket. Returns bytes sent, or 0 on error.
pub fn socketSend(sock: socket_t, data: []const u8) usize {
    if (sb0_native) return 0; // SB0: unsupported.
    if (native_os == .windows) {
        const len: i32 = @intCast(@min(data.len, 0x7FFFFFFF));
        const ret = winsock.send(sock, data.ptr, len, 0);
        if (ret <= 0) return 0;
        return @intCast(ret);
    } else {
        const ret = posix_sock.send(sock, data.ptr, data.len, 0);
        if (ret <= 0) return 0;
        return @intCast(ret);
    }
}

/// Send all data on a connected socket. Returns true if all bytes were sent.
pub fn socketSendAll(sock: socket_t, data: []const u8) bool {
    var sent: usize = 0;
    while (sent < data.len) {
        const n = socketSend(sock, data[sent..]);
        if (n == 0) return false;
        sent += n;
    }
    return true;
}

/// Receive data from a connected socket. Returns bytes received, or 0 on error/EOF.
pub fn socketRecv(sock: socket_t, buf: []u8) usize {
    if (sb0_native) return 0; // SB0: unsupported.
    if (native_os == .windows) {
        const len: i32 = @intCast(@min(buf.len, 0x7FFFFFFF));
        const ret = winsock.recv(sock, buf.ptr, len, 0);
        if (ret <= 0) return 0;
        return @intCast(ret);
    } else {
        const ret = posix_sock.recv(sock, buf.ptr, buf.len, 0);
        if (ret <= 0) return 0;
        return @intCast(ret);
    }
}

/// Set SO_REUSEADDR on a socket. Returns true on success.
pub fn socketSetReuseAddr(sock: socket_t, enabled: bool) bool {
    if (sb0_native) return false; // SB0: unsupported.
    const val: i32 = if (enabled) 1 else 0;
    if (native_os == .windows) {
        return winsock.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, @ptrCast(&val), @sizeOf(i32)) == 0;
    } else {
        return posix_sock.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, @ptrCast(&val), @sizeOf(i32)) == 0;
    }
}

/// Close a socket.
pub fn socketClose(sock: socket_t) void {
    if (sb0_native) return; // SB0: unsupported.
    if (native_os == .windows) {
        _ = winsock.shutdown(sock, SHUT_RDWR);
        _ = winsock.closesocket(sock);
    } else {
        _ = posix_sock.shutdown(sock, SHUT_RDWR);
        _ = posix.close(sock);
    }
}

/// Convert a port from host byte order to network byte order (big-endian).
pub fn htons(port: u16) u16 {
    // x86_64, aarch64 are all little-endian — always swap
    return (@as(u16, port >> 8)) | (@as(u16, port & 0xFF) << 8);
}
