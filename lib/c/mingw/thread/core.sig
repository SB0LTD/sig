//! The threads that winpthreads knows: their numbers, how they are created, wait, are cancelled
//! and end, and what the other files need of that.
//!
//! A `Thread` comes from `calloc` and is never freed, only used again, and so are its events. Who
//! wakes a thread can therefore do so at any time: at worst another one looks whether it was meant.
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");
const std = @import("std");
const windows = std.os.windows;
const arch = builtin.cpu.arch;

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const time = @import("time.sig");
const attr = @import("attr.sig");
const HANDLE = win.HANDLE;
const Deadline = time.Deadline;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&pthread_tls_init, "pthread_tls_init");
        symbol(&pthread_self, "pthread_self");
        symbol(&pthread_equal, "pthread_equal");
        symbol(&pthread_create, "pthread_create");
        symbol(&pthread_create_wrapper, "pthread_create_wrapper");
        symbol(&pthread_exit, "pthread_exit");
        symbol(&pthread_join, "pthread_join");
        symbol(&_pthread_tryjoin, "_pthread_tryjoin");
        symbol(&pthread_detach, "pthread_detach");

        symbol(&pthread_cancel, "pthread_cancel");
        symbol(&pthread_kill, "pthread_kill");
        symbol(&pthread_testcancel, "pthread_testcancel");
        symbol(&pthread_setcancelstate, "pthread_setcancelstate");
        symbol(&pthread_setcanceltype, "pthread_setcanceltype");
        symbol(&_pthread_invoke_cancel, "_pthread_invoke_cancel");
        symbol(&pthread_getclean, "pthread_getclean");
        symbol(&pthread_getevent, "pthread_getevent");
        symbol(&pthread_gethandle, "pthread_gethandle");

        symbol(&_pthread_key_dest, "_pthread_key_dest");
        symbol(&pthread_key_create, "pthread_key_create");
        symbol(&pthread_key_delete, "pthread_key_delete");
        symbol(&pthread_getspecific, "pthread_getspecific");
        symbol(&pthread_setspecific, "pthread_setspecific");
        symbol(&_pthread_cleanup_dest, "_pthread_cleanup_dest");

        symbol(&pthread_setname_np, "pthread_setname_np");
        symbol(&pthread_getname_np, "pthread_getname_np");

        symbol(&__xl_f, "__xl_f");
    }
}

pub const pthread_t = usize;
pub const Start = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

/// What `pthread_cleanup_push` keeps on the stack.
pub const Cleanup = extern struct {
    func: *const fn (?*anyopaque) callconv(.c) void,
    arg: ?*anyopaque,
    next: ?*Cleanup,
};

/// PTHREAD_CANCELED
const canceled: usize = 0xDEADBEEF;

pub const Outcome = enum { signaled, timeout, cancelled };

pub const Thread = struct {
    /// What programs know it by. 0: not in use.
    id: pthread_t = 0,
    /// In `registry.pool`.
    next: ?*Thread = null,

    /// Null once it is detached.
    handle: ?HANDLE = null,
    tid: u32 = 0,
    start: ?Start = null,
    argument: ?*anyopaque = null,
    result: ?*anyopaque = null,

    /// Did not come from `pthread_create`.
    foreign: bool = false,
    /// Another thread waits in `pthread_join`, and will release this one.
    joining: bool = false,
    /// Runs no more code of the program, except for what others do when a thread ends.
    ended: bool = false,
    /// Nor that: it does not come back to this file.
    gone: bool = false,
    exiting: bool = false,

    /// PTHREAD_CANCEL_ENABLE, PTHREAD_CANCEL_ASYNCHRONOUS, PTHREAD_CREATE_DETACHED, ...
    state: u32 = attr.DEFAULT,
    policy: c_int = attr.SCHED_OTHER,
    priority: c_int = 0,

    /// Protects `state`, `cancelled` and `in_cancel`. Not one of Windows' locks: who waits for
    /// those is in a list of theirs, and `hijack` can take a thread away from here.
    guard: u32 = 0,
    cancelled: bool = false,
    in_cancel: bool = false,
    /// Not 0: `hijack` has to leave it alone, because it is in a list or has a lock.
    busy: u32 = 0,
    hijacked: bool = false,
    clean: ?*Cleanup = null,

    /// Set as long as it has to look at `cancelled`. Programs can wait for it: `pthread_getevent`.
    cancel_event: ?HANDLE = null,
    /// For `Waiter`. Resets itself.
    wake_event: ?HANDLE = null,

    key_lock: win.Lock = .{},
    keys: ?[*]Value = null,
    key_count: u32 = 0,

    name: ?[*:0]u8 = null,

    /// `jmp_buf`
    jump: [256]u8 align(2 * @sizeOf(usize)) = undefined,

    const Value = struct { value: ?*anyopaque = null, set: bool = false };

    fn lockGuard(t: *Thread) void {
        var tries: u32 = 0;
        while (@atomicRmw(u32, &t.guard, .Xchg, 1, .acquire) != 0) : (tries +|= 1) win.Sleep(@intFromBool(tries > 100));
    }
    fn unlockGuard(t: *Thread) void {
        @atomicStore(u32, &t.guard, 0, .release);
    }

    /// Only for the current thread: between these two it is not cancelled from outside.
    pub fn enter(self: *Thread) void {
        @atomicStore(u32, &self.busy, self.busy + 1, .seq_cst);
    }
    pub fn leave(self: *Thread) void {
        @atomicStore(u32, &self.busy, self.busy - 1, .seq_cst);
        if (self.busy == 0) self.testAsynchronousCancel();
    }

    /// Whether it has to end now. Only for the current thread, which alone changes `state`.
    fn cancelRequested(self: *Thread) bool {
        return @atomicLoad(bool, &self.cancelled, .seq_cst) and self.canBeCancelled();
    }
    fn canBeCancelled(self: *const Thread) bool {
        return self.state & attr.CANCEL_ENABLE != 0 and !self.in_cancel;
    }

    /// Does not return if the current thread was cancelled.
    pub fn testCancel(self: *Thread) void {
        if (self.cancelRequested()) self.endByCancel();
    }
    fn testAsynchronousCancel(self: *Thread) void {
        if (self.state & attr.CANCEL_ASYNCHRONOUS != 0) self.testCancel();
    }

    fn stopCancel(self: *Thread) void {
        self.lockGuard();
        self.state &= ~@as(@TypeOf(self.state), attr.CANCEL_ENABLE);
        self.unlockGuard();
    }

    fn endByCancel(self: *Thread) noreturn {
        self.lockGuard();
        self.state &= ~@as(@TypeOf(self.state), attr.CANCEL_ENABLE);
        self.in_cancel = true;
        self.unlockGuard();
        // So that the handlers can wait for it.
        if (self.cancel_event) |event| _ = win.ResetEvent(event);
        while (self.clean) |handler| {
            self.clean = handler.next;
            handler.func(handler.arg);
        }
        self.exit(@ptrFromInt(canceled));
    }

    fn exit(self: *Thread, result: ?*anyopaque) noreturn {
        self.result = result;
        self.exiting = true;
        self.stopCancel();
        // Before the stack goes: values can be on it.
        self.destroyValues();
        if (!self.foreign) leap(self);
        // The rest when Windows says that the thread ends.
        win._endthreadex(code(result));
    }

    /// Waits for `object`, if there is one. Only for the current thread. Returns `cancelled` if
    /// `cancellable` and it has to end; that is then the caller's to do.
    pub fn wait(self: *Thread, object: ?HANDLE, deadline: Deadline, cancellable: bool) Outcome {
        const stop: ?HANDLE = if (cancellable and self.canBeCancelled()) self.cancel_event else null;
        var handles: [2]HANDLE = undefined;
        var n: u32 = 0;
        if (object) |h| {
            handles[n] = h;
            n += 1;
        }
        if (stop) |h| {
            if (self.cancelRequested()) return .cancelled;
            handles[n] = h;
            n += 1;
        }
        while (true) {
            const ms = time.millisecondsLeft(deadline);
            var r = win.WAIT_TIMEOUT;
            if (n == 0) win.Sleep(ms) else r = win.WaitForMultipleObjects(n, &handles, 0, ms);
            if (object != null and r == 0) return .signaled;
            if (stop != null and r == n - 1) {
                if (self.cancelRequested()) return .cancelled;
                // From earlier. If somebody cancels just now, nothing may get lost.
                _ = win.ResetEvent(stop.?);
                if (self.cancelRequested()) {
                    _ = win.SetEvent(stop.?);
                    return .cancelled;
                }
            } else {
                // Windows can come back too early. Other results do not happen with these handles.
                if (ms == 0) return .timeout;
                if (r != win.WAIT_TIMEOUT) win.Sleep(1);
            }
        }
    }

    fn wakeEvent(self: *Thread) ?HANDLE {
        if (self.wake_event == null) self.wake_event = win.CreateEventW(null, 0, 0, null);
        return self.wake_event;
    }

    /// Several rounds, because destructors can set values again. They are also called for a value
    /// that was set to null.
    fn destroyValues(t: *Thread) void {
        for (0..attr.DESTRUCTOR_ITERATIONS) |_| {
            var any = false;
            t.key_lock.acquire();
            var i = t.key_count;
            while (i > 0) {
                i -= 1;
                const slot = &t.keys.?[i];
                if (!slot.set) continue;
                const old = slot.value;
                slot.* = .{};
                t.key_lock.release();
                if (destructorOf(i)) |destructor| {
                    destructor(old);
                    any = true;
                }
                t.key_lock.acquire();
            }
            t.key_lock.release();
            if (!any) return;
        }
    }
};

/// What a thread's end is for Windows.
fn code(result: ?*anyopaque) c_uint {
    return @truncate(@intFromPtr(result));
}

// --------------------------------------------------------------------------- All the threads

/// Everything in it, and the handles, names and numbers of other threads, need `lock`. It comes
/// before `guard` and `key_lock` of a thread.
pub const registry = struct {
    pub var lock: win.Lock = .{};
    /// Sorted by their numbers.
    var entries: ?[*]Entry = null;
    var count: usize = 0;
    var capacity: usize = 0;
    var last_id: pthread_t = 0;
    var pool: ?*Thread = null;

    const Entry = struct { id: pthread_t, thread: *Thread };

    fn all() []Entry {
        return if (entries) |e| e[0..count] else &.{};
    }

    /// Where `id` is or would be.
    fn place(id: pthread_t) usize {
        var low: usize = 0;
        var high = count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (entries.?[middle].id < id) low = middle + 1 else high = middle;
        }
        return low;
    }

    pub fn find(id: pthread_t) ?*Thread {
        const i = place(id);
        return if (i < count and entries.?[i].id == id) entries.?[i].thread else null;
    }

    /// Only if it is neither detached nor about to end.
    fn findLiving(id: pthread_t) ?*Thread {
        const t = find(id) orelse return null;
        return if (t.in_cancel or t.ended or t.handle == null) null else t;
    }

    /// Gives `t` a number.
    fn add(t: *Thread) bool {
        if (count == capacity) {
            const more = capacity + 16;
            entries = @ptrCast(@alignCast(win.realloc(@ptrCast(entries), more * @sizeOf(Entry)) orelse return false));
            capacity = more;
        }
        while (true) {
            last_id += 1;
            if (last_id >> (@bitSizeOf(pthread_t) - 2) != 0) last_id = 1;
            const i = place(last_id);
            if (i < count and entries.?[i].id == last_id) continue;
            count += 1;
            const items = all();
            @memmove(items[i + 1 ..], items[i .. count - 1]);
            items[i] = .{ .id = last_id, .thread = t };
            t.id = last_id;
            return true;
        }
    }

    fn acquire() ?*Thread {
        lock.acquire();
        defer lock.release();
        const t = pool orelse win.create(Thread) orelse return null;
        if (pool == t) pool = t.next;
        t.next = null;
        if (t.cancel_event == null) t.cancel_event = win.CreateEventW(null, 1, 0, null);
        if (t.cancel_event != null and add(t)) return t;
        t.next = pool;
        pool = t;
        return null;
    }

    fn release(t: *Thread) void {
        const i = place(t.id);
        const items = all();
        @memmove(items[i .. count - 1], items[i + 1 ..]);
        count -= 1;
        if (t.handle) |h| _ = win.CloseHandle(h);
        if (t.cancel_event) |event| _ = win.ResetEvent(event);
        win.free(@ptrCast(t.keys));
        win.free(@ptrCast(t.name));
        t.* = .{ .next = pool, .cancel_event = t.cancel_event, .wake_event = t.wake_event };
        pool = t;
    }
};

/// Where Windows keeps the `Thread` of each thread.
var tls_slot: u32 = win.TLS_OUT_OF_INDEXES;

fn tlsSlot() u32 {
    const known = @atomicLoad(u32, &tls_slot, .acquire);
    if (known != win.TLS_OUT_OF_INDEXES) return known;
    const slot = win.TlsAlloc();
    if (slot == win.TLS_OUT_OF_INDEXES) win.abort();
    const other = @cmpxchgStrong(u32, &tls_slot, win.TLS_OUT_OF_INDEXES, slot, .acq_rel, .acquire) orelse return slot;
    _ = win.TlsFree(slot);
    return other;
}

fn pthread_tls_init() callconv(.c) void {
    _ = tlsSlot();
}

/// Null only if there is no memory for a thread that was not known yet.
pub fn current() ?*Thread {
    const slot = tlsSlot();
    if (win.TlsGetValue(slot)) |t| return @ptrCast(@alignCast(t));
    return adopt(slot);
}

/// For the first thread, and those that the program did not get from `pthread_create`.
fn adopt(slot: u32) ?*Thread {
    keepCallback();
    const t = registry.acquire() orelse return null;
    t.foreign = true;
    t.tid = win.GetCurrentThreadId();
    const process = win.GetCurrentProcess();
    var handle: ?HANDLE = null;
    const same_access = 2;
    if (win.DuplicateHandle(process, win.GetCurrentThread(), process, &handle, 0, 0, same_access) == 0) win.abort();
    t.priority = win.GetThreadPriority(handle.?);
    registry.lock.acquire();
    t.handle = handle;
    registry.lock.release();
    if (win.TlsSetValue(slot, t) == 0) win.abort();
    return t;
}

// ------------------------------------------------------------------------- Windows' callback

/// Windows calls what is between `.CRT$XLA` and `.CRT$XLZ` when threads begin and end.
const __xl_f: windows.PIMAGE_TLS_CALLBACK linksection(".CRT$XLF") = &onThreadEvent;
extern const _tls_used: u8;
const directory: *const u8 = &_tls_used;

/// The linker leaves the callback out if nothing refers to it, and the directory that leads to it.
fn keepCallback() void {
    _ = @as(*const volatile windows.PIMAGE_TLS_CALLBACK, &__xl_f).*;
    _ = @as(*const volatile *const u8, &directory).*;
}

fn onThreadEvent(module: windows.PVOID, reason: windows.DWORD, reserved: windows.PVOID) callconv(.winapi) void {
    _ = module;
    _ = reserved;
    const DLL_THREAD_DETACH = 3;
    if (reason != DLL_THREAD_DETACH) return;
    const slot = @atomicLoad(u32, &tls_slot, .acquire);
    if (slot == win.TLS_OUT_OF_INDEXES) return;
    const t: *Thread = @ptrCast(@alignCast(win.TlsGetValue(slot) orelse return));
    if (!t.ended) {
        t.stopCancel();
        t.destroyValues();
    }
    finish(t, true);
}

/// The current thread ends. `last`: this file does not hear of it again.
fn finish(self: *Thread, last: bool) void {
    registry.lock.acquire();
    defer registry.lock.release();
    if (self.state & attr.CREATE_DETACHED != 0 or (self.foreign and !self.joining)) {
        registry.release(self);
        // Should it still need one, for the destructors of C++, it is a foreign thread from now on.
        _ = win.TlsSetValue(tls_slot, null);
    } else {
        self.ended = true;
        self.gone = last;
    }
}

// ------------------------------------------------------------------------- Begin and end

fn pthread_self() callconv(.c) pthread_t {
    return if (current()) |t| t.id else 0;
}

fn pthread_equal(a: pthread_t, b: pthread_t) callconv(.c) c_int {
    return @intFromBool(a == b);
}

fn pthread_create(
    thread: ?*pthread_t,
    attributes: ?*const attr.Attributes,
    start: ?Start,
    argument: ?*anyopaque,
) callconv(.c) c_int {
    if (attributes) |a| if (a.stack_size > std.math.maxInt(c_uint)) return no(.INVAL);
    const t = registry.acquire() orelse return no(.AGAIN);
    if (thread) |p| p.* = t.id;
    t.start = start;
    t.argument = argument;
    // Until `run`.
    t.busy = 1;
    var stack_size: c_uint = 0;
    if (attributes) |a| {
        t.state = a.state;
        stack_size = @intCast(a.stack_size);
        t.priority = if (a.state & attr.INHERIT_SCHED == 0)
            a.priority
        else if (current()) |self| self.priority else 0;
    }
    const detached = t.state & attr.CREATE_DETACHED != 0;

    const suspended = 4;
    var tid: c_uint = 0;
    // The stacks of threads that are just ending can be what is missing, above all with 32 bits.
    const handle: HANDLE = for ([_]?u32{ 0, 1, 5, 20, null }) |pause| {
        switch (win._beginthreadex(null, stack_size, &pthread_create_wrapper, t, suspended, &tid)) {
            0, std.math.maxInt(usize) => if (pause) |ms| win.Sleep(ms),
            else => |h| break @ptrFromInt(h),
        }
    } else {
        registry.lock.acquire();
        registry.release(t);
        registry.lock.release();
        if (thread) |p| p.* = 0;
        return no(.AGAIN);
    };
    _ = win.SetThreadPriority(handle, attr.windowsPriority(t.priority));
    t.tid = tid;
    if (!detached) {
        registry.lock.acquire();
        t.handle = handle;
        registry.lock.release();
    }
    // From here on `t` can be another thread already.
    _ = win.ResumeThread(handle);
    if (detached) _ = win.CloseHandle(handle);
    return 0;
}

fn pthread_create_wrapper(argument: ?*anyopaque) callconv(.winapi) c_uint {
    const self: *Thread = @ptrCast(@alignCast(argument.?));
    win._fpreset();
    keepCallback();
    _ = win.TlsSetValue(tlsSlot(), self);
    call(&self.jump, &run, self, &self.result);
    if (!self.exiting) {
        self.stopCancel();
        self.destroyValues();
    }
    const exit_code = code(self.result);
    finish(self, false);
    win._endthreadex(exit_code);
}

/// What `call` calls. Only in here can another thread cancel this one at any time: outside, there
/// is nothing that `leap` could go back to.
fn run(argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const self: *Thread = @ptrCast(@alignCast(argument.?));
    self.leave();
    const start = self.start orelse return @ptrFromInt(128);
    const result = start(self.argument);
    self.enter();
    return result;
}

fn pthread_exit(result: ?*anyopaque) callconv(.c) noreturn {
    const self = current() orelse win._endthreadex(code(result));
    self.exit(result);
}

fn pthread_join(thread: pthread_t, result: ?*?*anyopaque) callconv(.c) c_int {
    registry.lock.acquire();
    const t = registry.find(thread);
    const handle = if (t) |found| found.handle else null;
    if (handle == null) {
        registry.lock.release();
        return no(.SRCH);
    }
    if (t.?.tid == win.GetCurrentThreadId()) {
        registry.lock.release();
        return no(.DEADLK);
    }
    t.?.joining = true;
    registry.lock.release();
    _ = win.WaitForSingleObject(handle.?, win.INFINITE);

    registry.lock.acquire();
    defer registry.lock.release();
    // Not if somebody else was faster.
    if (registry.find(thread) != t) return no(.SRCH);
    take(t.?, result);
    return 0;
}

/// Of a thread that Windows has ended.
fn take(t: *Thread, result: ?*?*anyopaque) void {
    if (result) |p| p.* = t.result;
    registry.release(t);
}

fn pthread_tryjoinLocked(thread: pthread_t, result: ?*?*anyopaque) c_int {
    const t = registry.find(thread) orelse return no(.SRCH);
    const handle = t.handle orelse return no(.SRCH);
    if (t.tid == win.GetCurrentThreadId()) return no(.DEADLK);
    if (win.WaitForSingleObject(handle, 0) != 0) return no(.BUSY);
    take(t, result);
    return 0;
}

fn _pthread_tryjoin(thread: pthread_t, result: ?*?*anyopaque) callconv(.c) c_int {
    registry.lock.acquire();
    defer registry.lock.release();
    return pthread_tryjoinLocked(thread, result);
}

fn pthread_detach(thread: pthread_t) callconv(.c) c_int {
    registry.lock.acquire();
    defer registry.lock.release();
    const t = registry.find(thread) orelse return no(.SRCH);
    const handle = t.handle orelse return no(.SRCH);
    const over = win.WaitForSingleObject(handle, 0) == 0;
    t.handle = null;
    _ = win.CloseHandle(handle);
    t.lockGuard();
    t.state |= attr.CREATE_DETACHED;
    t.unlockGuard();
    // Or else it does that itself when it ends.
    if (over or t.gone) registry.release(t);
    return 0;
}

// ------------------------------------------------------------------- Leaving a thread's code

/// Calls `start(argument)` with the stack that C expects, and stores the result, unless `leap`
/// ends the call. On x86-64 `longjmp` then runs the destructors of C++ on its way, as the C library
/// was told by the second argument of `_setjmp`: the frame where that stops. So this function has to
/// begin like all others, for the unwind information that the linker makes.
const call: *const fn (jump: *anyopaque, start: Start, argument: ?*anyopaque, result: *?*anyopaque) callconv(.c) void = @ptrCast(&callCode);

fn callCode() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ pushl %%ebp
            \\ movl %%esp, %%ebp
            \\ andl $-16, %%esp
            \\ subl $8, %%esp
            \\ pushl $0
            \\ pushl 8(%%ebp)
            \\ calll %[setjmp:P]
            \\ testl %%eax, %%eax
            \\ jne 1f
            \\ movl 16(%%ebp), %%eax
            \\ movl %%eax, (%%esp)
            \\ movl 12(%%ebp), %%eax
            \\ calll *%%eax
            \\ movl 20(%%ebp), %%ecx
            \\ movl %%eax, (%%ecx)
            \\1:
            \\ movl %%ebp, %%esp
            \\ popl %%ebp
            \\ retl
            :
            : [setjmp] "X" (&_setjmp3),
        ),
        .x86_64 => asm volatile (
            \\ pushq %%rbp
            \\ movq %%rsp, %%rbp
            \\ subq $64, %%rsp
            \\ movq %%rdx, -8(%%rbp)
            \\ movq %%r8, -16(%%rbp)
            \\ movq %%r9, -24(%%rbp)
            \\ movq %%rbp, %%rdx
            \\ callq %[setjmp:P]
            \\ testl %%eax, %%eax
            \\ jne 1f
            \\ movq -16(%%rbp), %%rcx
            \\ movq -8(%%rbp), %%rax
            \\ callq *%%rax
            \\ movq -24(%%rbp), %%rcx
            \\ movq %%rax, (%%rcx)
            \\1:
            \\ addq $64, %%rsp
            \\ popq %%rbp
            \\ retq
            :
            : [setjmp] "X" (&_setjmp),
        ),
        .aarch64 => asm volatile (
            \\ stp x29, x30, [sp, #-48]!
            \\ mov x29, sp
            \\ stp x1, x2, [sp, #16]
            \\ str x3, [sp, #32]
            \\ bl %[setjmp]
            \\ cbnz w0, 1f
            \\ ldp x9, x0, [sp, #16]
            \\ blr x9
            \\ ldr x9, [sp, #32]
            \\ str x0, [x9]
            \\1:
            \\ ldp x29, x30, [sp], #48
            \\ ret
            :
            : [setjmp] "X" (&__mingw_setjmp),
        ),
        .arm, .thumb => asm volatile (
            \\ push {r4, r5, r6, r7, r11, lr}
            \\ mov r4, r1
            \\ mov r5, r2
            \\ mov r6, r3
            \\ bl %[setjmp]
            \\ cmp r0, #0
            \\ bne 1f
            \\ mov r0, r5
            \\ blx r4
            \\ str r0, [r6]
            \\1:
            \\ pop {r4, r5, r6, r7, r11, pc}
            :
            : [setjmp] "X" (&__mingw_setjmp),
        ),
        else => @compileError("mingw-w64 does not support this processor"),
    }
}

extern "c" fn _setjmp3(*anyopaque, c_int, ...) callconv(.c) c_int;
extern "c" fn _setjmp(*anyopaque, ?*anyopaque) callconv(.c) c_int;
extern "c" fn longjmp(*anyopaque, c_int) callconv(.c) noreturn;
/// Those for ARM do not look at the frames that they leave.
extern "c" fn __mingw_setjmp(*anyopaque) callconv(.c) c_int;
extern "c" fn __mingw_longjmp(*anyopaque, c_int) callconv(.c) noreturn;

/// Back into `callCode`, out of whatever the thread is doing.
fn leap(self: *Thread) noreturn {
    switch (arch) {
        .arm, .thumb, .aarch64 => __mingw_longjmp(&self.jump, 1),
        else => {
            // After `hijack` nobody can tell what called what. Without a frame, its first field,
            // `longjmp` only sets the registers.
            if (arch == .x86_64 and self.hijacked) @as(*usize, @ptrCast(&self.jump)).* = 0;
            longjmp(&self.jump, 1);
        },
    }
}

// -------------------------------------------------------------------------------- Cancelling

fn pthread_cancel(thread: pthread_t) callconv(.c) c_int {
    const self = current() orelse return no(.SRCH);
    self.enter();
    registry.lock.acquireShared();
    const r = cancelLocked(self, thread);
    registry.lock.releaseShared();
    // If that is the thread itself, and it can be cancelled at any time, it does not come back.
    self.leave();
    return r;
}

fn cancelLocked(self: *Thread, thread: pthread_t) c_int {
    const t = registry.find(thread) orelse return no(.SRCH);
    if (t.handle == null) return no(.SRCH);
    t.lockGuard();
    defer t.unlockGuard();
    if (t.cancelled) return if (t.in_cancel) no(.SRCH) else 0;
    const now = t.state & attr.CANCEL_ASYNCHRONOUS != 0 and t.canBeCancelled() and t != self and !t.ended;
    if (now and hijack(t)) return 0;
    @atomicStore(bool, &t.cancelled, true, .seq_cst);
    _ = win.SetEvent(t.cancel_event.?);
    return 0;
}

/// Lets the thread go on in `hijackedThread`, wherever it is.
fn hijack(t: *Thread) bool {
    const handle = t.handle.?;
    if (win.SuspendThread(handle) == std.math.maxInt(u32)) return false;
    defer _ = win.ResumeThread(handle);
    if (win.WaitForSingleObject(handle, 0) != win.WAIT_TIMEOUT) return false;
    var context: windows.CONTEXT = undefined;
    context.ContextFlags = switch (arch) {
        .x86 => 0x1_0001,
        .x86_64 => 0x10_0001,
        .aarch64 => 0x40_0001,
        else => 0x20_0001,
    };
    // Only when this returns does the thread stand still.
    if (win.GetThreadContext(handle, &context) == 0) return false;
    if (@atomicLoad(u32, &t.busy, .seq_cst) != 0) return false;
    redirect(&context, @intFromPtr(&hijackedThread));
    if (win.SetThreadContext(handle, &context) == 0) return false;
    @atomicStore(bool, &t.cancelled, true, .seq_cst);
    t.state &= ~@as(@TypeOf(t.state), attr.CANCEL_ENABLE);
    t.in_cancel = true;
    t.hijacked = true;
    // If it waits in Windows, the new registers count only after that.
    _ = win.SetEvent(t.cancel_event.?);
    return true;
}

/// As if `target` was called. What is on the stack stays as it is: handlers have their arguments there.
fn redirect(context: *windows.CONTEXT, target: usize) void {
    switch (arch) {
        .x86 => {
            context.Eip = target;
            context.Esp = ((context.Esp - 128) & ~@as(u32, 15)) - 4;
        },
        .x86_64 => {
            context.Rip = target;
            context.Rsp = ((context.Rsp - 128) & ~@as(u64, 15)) - 8;
        },
        .aarch64 => {
            context.Pc = target;
            context.Sp = (context.Sp - 128) & ~@as(u64, 15);
        },
        else => {
            context.Pc = target & ~@as(u32, 1);
            context.Sp = (context.Sp - 128) & ~@as(u32, 7);
            // Thumb, and not in the middle of an `it` block.
            context.Cpsr = (context.Cpsr & ~@as(u32, 0x0600_fc00)) | 0x20;
        },
    }
}

fn hijackedThread() callconv(.c) noreturn {
    current().?.endByCancel();
}

fn _pthread_invoke_cancel() callconv(.c) noreturn {
    const self = current() orelse win._endthreadex(@truncate(canceled));
    self.endByCancel();
}

fn pthread_testcancel() callconv(.c) void {
    if (current()) |self| self.testCancel();
}

/// Windows has no signals for threads: each one cancels.
fn pthread_kill(thread: pthread_t, sig: c_int) callconv(.c) c_int {
    registry.lock.acquireShared();
    const living = registry.findLiving(thread) != null;
    registry.lock.releaseShared();
    if (!living) return no(.SRCH);
    if (sig == 0) return 0;
    const SIGINT = 2;
    const NSIG = 23;
    if (sig < SIGINT or sig > NSIG) return no(.INVAL);
    return pthread_cancel(thread);
}

fn pthread_setcancelstate(state: c_int, old: ?*c_int) callconv(.c) c_int {
    return setState(attr.CANCEL_ENABLE, state, old);
}

fn pthread_setcanceltype(kind: c_int, old: ?*c_int) callconv(.c) c_int {
    return setState(attr.CANCEL_ASYNCHRONOUS, kind, old);
}

fn setState(flag: u32, value: c_int, old: ?*c_int) c_int {
    const self = current() orelse return no(.INVAL);
    const new: u32 = @bitCast(value);
    if (new & ~flag != 0) return no(.INVAL);
    self.lockGuard();
    if (old) |p| p.* = @intCast(self.state & flag);
    self.state = (self.state & ~flag) | new;
    self.unlockGuard();
    self.testAsynchronousCancel();
    return 0;
}

/// For the macros `pthread_cleanup_push` and `pthread_cleanup_pop`.
fn pthread_getclean() callconv(.c) ?*?*Cleanup {
    return if (current()) |self| &self.clean else null;
}

fn pthread_getevent() callconv(.c) ?HANDLE {
    return if (current()) |self| self.cancel_event else null;
}

fn pthread_gethandle(thread: pthread_t) callconv(.c) ?HANDLE {
    registry.lock.acquireShared();
    defer registry.lock.releaseShared();
    return if (registry.find(thread)) |t| t.handle else null;
}

// --------------------------------------------------------------------------- Waiting in lists

/// On the stack of a thread that waits, in a list that a lock protects. Who takes it off that list
/// calls `wake` after giving the lock back, and then does not touch the list's owner again: the
/// thread that wakes up may free it.
pub const Waiter = struct {
    thread: *Thread,
    event: HANDLE,
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
    queued: bool = false,
    woken: bool = false,
    /// For the list's owner.
    tag: usize = 0,

    /// Null: no memory.
    pub fn init(self: *Thread) ?Waiter {
        return .{ .thread = self, .event = self.wakeEvent() orelse return null };
    }

    pub fn sleep(w: *Waiter, deadline: Deadline, cancellable: bool) Outcome {
        while (!@atomicLoad(bool, &w.woken, .acquire)) {
            const outcome = w.thread.wait(w.event, deadline, cancellable);
            if (outcome != .signaled) return outcome;
        }
        return .signaled;
    }

    /// Somebody took it off the list, so `wake` follows at once.
    pub fn expectWake(w: *Waiter) void {
        _ = w.sleep(null, false);
    }

    /// It is gone afterwards.
    pub fn wake(w: *Waiter) void {
        const event = w.event;
        @atomicStore(bool, &w.woken, true, .release);
        _ = win.SetEvent(event);
    }

    /// And all behind it, taken from a `Queue`.
    pub fn wakeAll(first: ?*Waiter) void {
        var rest = first;
        while (rest) |w| {
            rest = w.next;
            w.wake();
        }
    }
};

pub const Queue = struct {
    head: ?*Waiter = null,
    tail: ?*Waiter = null,

    pub fn pushBack(q: *Queue, w: *Waiter) void {
        w.queued = true;
        w.next = null;
        w.prev = q.tail;
        if (q.tail) |last| last.next = w else q.head = w;
        q.tail = w;
    }

    pub fn pushFront(q: *Queue, w: *Waiter) void {
        w.queued = true;
        w.prev = null;
        w.next = q.head;
        if (q.head) |first| first.prev = w else q.tail = w;
        q.head = w;
    }

    pub fn remove(q: *Queue, w: *Waiter) void {
        if (w.prev) |before| before.next = w.next else q.head = w.next;
        if (w.next) |behind| behind.prev = w.prev else q.tail = w.prev;
        w.next = null;
        w.prev = null;
        w.queued = false;
    }

    pub fn pop(q: *Queue) ?*Waiter {
        const w = q.head orelse return null;
        q.remove(w);
        return w;
    }

    /// For `wakeAll`.
    pub fn popAll(q: *Queue) ?*Waiter {
        const first = q.head;
        var rest = first;
        while (rest) |w| : (rest = w.next) w.queued = false;
        q.* = .{};
        return first;
    }
};

/// The part of an object behind a pointer that its functions share. Whoever uses it is counted,
/// and giving that up is the last thing it does with the object: the one that destroys it waits
/// for that, so an object may be destroyed right after the last thread was woken.
pub const Object = struct {
    lock: win.Lock = .{},
    users: u32 = 0,
    queue: Queue = .{},

    pub fn enter(o: *Object) void {
        _ = @atomicRmw(u32, &o.users, .Add, 1, .acquire);
        o.lock.acquire();
    }

    pub fn leave(o: *Object) void {
        o.lock.release();
        o.forget();
    }

    pub fn forget(o: *Object) void {
        _ = @atomicRmw(u32, &o.users, .Sub, 1, .release);
    }

    pub fn awaitUsers(o: *Object) void {
        var tries: u32 = 0;
        while (@atomicLoad(u32, &o.users, .acquire) != 0) : (tries +|= 1) win.Sleep(@intFromBool(tries > 100));
    }

    /// After `sleep` gave up, without the lock. False: it was woken after all.
    pub fn giveUp(o: *Object, w: *Waiter) bool {
        o.lock.acquire();
        const queued = w.queued;
        if (queued) o.queue.remove(w);
        o.lock.release();
        if (!queued) w.expectWake();
        return queued;
    }
};

/// The object behind a `pthread_cond_t` or `pthread_rwlock_t`. Created here if the variable still
/// has the value of its static initializer, -1. It is 0 after `destroy`.
pub fn objectOf(comptime T: type, variable: ?*isize) union(enum) { object: *T, err: c_int } {
    const p = variable orelse return .{ .err = no(.INVAL) };
    const value = @atomicLoad(isize, p, .acquire);
    if (value == 0) return .{ .err = no(.INVAL) };
    if (value != -1) return .{ .object = @ptrFromInt(@as(usize, @bitCast(value))) };
    const new = win.create(T) orelse return .{ .err = no(.NOMEM) };
    const other = @cmpxchgStrong(isize, p, -1, @bitCast(@intFromPtr(new)), .acq_rel, .acquire) orelse return .{ .object = new };
    win.free(new);
    return if (other == 0) .{ .err = no(.INVAL) } else .{ .object = @ptrFromInt(@as(usize, @bitCast(other))) };
}

// ------------------------------------------------------------------------------ Values by key

const Destructor = *const fn (?*anyopaque) callconv(.c) void;

/// Protects the next three. Before `registry.lock`.
var key_lock: win.Lock = .{};
/// For each key its destructor; 0: not in use, 1: in use without one. Declared in pthread.h as
/// `void (**)(void *)`.
var _pthread_key_dest: ?[*]usize = null;
var key_max: u32 = 0;
/// Where to look for a free one first.
var key_next: u32 = 0;

fn destructorOf(key: u32) ?Destructor {
    key_lock.acquireShared();
    defer key_lock.releaseShared();
    // Programs can set a value without creating the key.
    const value = if (key < key_max) _pthread_key_dest.?[key] else 0;
    return if (value > 1) @ptrFromInt(value) else null;
}

fn pthread_key_create(key: ?*c_uint, destructor: ?Destructor) callconv(.c) c_int {
    const result = key orelse return no(.INVAL);
    key_lock.acquire();
    defer key_lock.release();
    const free_key = for (0..key_max) |i| {
        const candidate = (key_next + i) % key_max;
        if (_pthread_key_dest.?[candidate] == 0) break candidate;
    } else more: {
        if (key_max == attr.KEYS_MAX) return no(.NOMEM);
        const first = key_max;
        const max: usize = @min(@max(key_max * 2, 1), attr.KEYS_MAX);
        const table: [*]usize = @ptrCast(@alignCast(win.realloc(@ptrCast(_pthread_key_dest), max * @sizeOf(usize)) orelse return no(.NOMEM)));
        @memset(table[first..max], 0);
        _pthread_key_dest = table;
        key_max = @intCast(max);
        break :more first;
    };
    _pthread_key_dest.?[free_key] = if (destructor) |d| @intFromPtr(d) else 1;
    key_next = @intCast(free_key + 1);
    result.* = @intCast(free_key);
    return 0;
}

/// The values that threads have for it are forgotten.
fn pthread_key_delete(key: c_uint) callconv(.c) c_int {
    key_lock.acquire();
    defer key_lock.release();
    if (key >= key_max) return no(.INVAL);
    _pthread_key_dest.?[key] = 0;
    key_next = @min(key_next, key);
    registry.lock.acquireShared();
    defer registry.lock.releaseShared();
    for (registry.all()) |entry| {
        const t = entry.thread;
        t.key_lock.acquire();
        if (key < t.key_count) t.keys.?[key] = .{};
        t.key_lock.release();
    }
    return 0;
}

/// Leaves `GetLastError` alone, which `TlsGetValue` does not.
fn pthread_getspecific(key: c_uint) callconv(.c) ?*anyopaque {
    const last_error = win.GetLastError();
    defer win.SetLastError(last_error);
    const self = current() orelse return null;
    self.key_lock.acquire();
    defer self.key_lock.release();
    return if (key < self.key_count) self.keys.?[key].value else null;
}

fn pthread_setspecific(key: c_uint, value: ?*const anyopaque) callconv(.c) c_int {
    const last_error = win.GetLastError();
    defer win.SetLastError(last_error);
    if (key >= attr.KEYS_MAX) return no(.INVAL);
    const self = current() orelse return no(.NOMEM);
    self.key_lock.acquire();
    defer self.key_lock.release();
    if (key >= self.key_count) {
        const values: [*]Thread.Value = @ptrCast(@alignCast(win.realloc(@ptrCast(self.keys), (key + 1) * @sizeOf(Thread.Value)) orelse return no(.NOMEM)));
        @memset(values[self.key_count .. key + 1], .{});
        self.keys = values;
        self.key_count = key + 1;
    }
    self.keys.?[key] = .{ .value = @constCast(value), .set = true };
    return 0;
}

fn _pthread_cleanup_dest(thread: pthread_t) callconv(.c) void {
    registry.lock.acquireShared();
    const t = registry.find(thread);
    registry.lock.releaseShared();
    if (t) |found| found.destroyValues();
}

// ------------------------------------------------------------------------------------- Names

/// A function that not every version of Windows has.
pub fn optional(name: [*:0]const u8) ?*const anyopaque {
    // Windows 10 1607 has SetThreadDescription only in the second.
    for ([_][*:0]const u8{ "kernel32.dll", "kernelbase.dll" }) |file| {
        const module = win.GetModuleHandleA(file) orelse continue;
        if (win.GetProcAddress(module, name)) |f| return f;
    }
    return null;
}

fn pthread_setname_np(thread: pthread_t, name: ?[*:0]const u8) callconv(.c) c_int {
    const new = name orelse return no(.INVAL);
    registry.lock.acquire();
    const t = registry.findLiving(thread) orelse {
        registry.lock.release();
        return no(.SRCH);
    };
    const size = std.mem.len(new) + 1;
    const copy: [*:0]u8 = @ptrCast(win.malloc(size) orelse {
        registry.lock.release();
        return no(.NOMEM);
    });
    @memcpy(copy[0..size], new[0..size]);
    win.free(@ptrCast(t.name));
    t.name = copy;
    const tid = t.tid;
    if (optional("SetThreadDescription")) |f| describe(@ptrCast(@alignCast(f)), t.handle.?, new);
    registry.lock.release();
    // Not with the lock: the debugger stops the program here.
    tellDebugger(tid, new);
    return 0;
}

const SetThreadDescription = *const fn (HANDLE, [*:0]const u16) callconv(.winapi) c_long;

fn describe(set: SetThreadDescription, handle: HANDLE, name: [*:0]const u8) void {
    // mbstate_t, with room for the large one.
    var state: [4]u64 = @splat(0);
    var source: ?[*:0]const u8 = name;
    const len = win.mbsrtowcs(null, &source, 0, &state);
    if (len == std.math.maxInt(usize)) return;
    const wide: [*]u16 = @ptrCast(@alignCast(win.malloc((len + 1) * 2) orelse return));
    defer win.free(@ptrCast(wide));
    state = @splat(0);
    _ = win.mbsrtowcs(wide, &source, len + 1, &state);
    wide[len] = 0;
    _ = set(handle, wide[0..len :0].ptr);
}

const set_thread_name = 0x406D1388;

/// The older way, which debuggers understand too: an exception with the name.
fn tellDebugger(tid: u32, name: [*:0]const u8) void {
    if (win.IsDebuggerPresent() == 0) return;
    const Info = extern struct { kind: u32, name: [*:0]const u8, tid: u32, flags: u32 };
    const info: Info = .{ .kind = 0x1000, .name = name, .tid = tid, .flags = 0 };
    // A debugger that does not know it gives it back to the program.
    const handler = win.AddVectoredExceptionHandler(1, &ignoreName) orelse return;
    win.RaiseException(set_thread_name, 0, @sizeOf(Info) / @sizeOf(usize), @ptrCast(&info));
    _ = win.RemoveVectoredExceptionHandler(handler);
}

fn ignoreName(exception: *const win.ExceptionPointers) callconv(.winapi) c_long {
    const continue_execution = -1;
    const continue_search = 0;
    return if (exception.record.code == set_thread_name) continue_execution else continue_search;
}

fn pthread_getname_np(thread: pthread_t, name: ?[*]u8, size: usize) callconv(.c) c_int {
    const out = name orelse return no(.INVAL);
    registry.lock.acquireShared();
    defer registry.lock.releaseShared();
    const t = registry.findLiving(thread) orelse return no(.SRCH);
    const known: []const u8 = if (t.name) |n| std.mem.span(n) else "";
    if (known.len >= size) return no(.RANGE);
    @memcpy(out[0..known.len], known);
    out[known.len] = 0;
    return 0;
}

test "queue" {
    const expect = std.testing.expect;
    var thread: Thread = .{};
    var waiters: [3]Waiter = @splat(.{ .thread = &thread, .event = @ptrFromInt(8) });
    var queue: Queue = .{};
    queue.pushBack(&waiters[0]);
    queue.pushBack(&waiters[1]);
    queue.pushFront(&waiters[2]);
    queue.remove(&waiters[0]);
    try expect(!waiters[0].queued and waiters[1].queued);
    try expect(queue.pop() == &waiters[2]);
    queue.pushBack(&waiters[0]);
    const first = queue.popAll();
    try expect(first == &waiters[1] and first.?.next == &waiters[0] and waiters[0].next == null);
    try expect(queue.pop() == null and queue.tail == null and !waiters[1].queued);
}
