//! Values of each thread, by key; also those of C11.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const rwlock = @import("rwlock.sig");
const pthread_key_t = internal.pthread_key_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__pthread_tsd_size, "__pthread_tsd_size");
        symbol(&__pthread_tsd_main, "__pthread_tsd_main");
        symbol(&__pthread_tsd_run_dtors, "__pthread_tsd_run_dtors");
        symbol(&__pthread_key_atfork, "__pthread_key_atfork");
        symbol(&__pthread_key_create, "__pthread_key_create");
        symbol(&__pthread_key_create, "pthread_key_create");
        symbol(&__pthread_key_delete, "__pthread_key_delete");
        symbol(&__pthread_key_delete, "pthread_key_delete");
        symbol(&pthread_getspecific, "pthread_getspecific");
        symbol(&pthread_getspecific, "tss_get");
        symbol(&pthread_setspecific, "pthread_setspecific");
        symbol(&pthread_setspecific, "tss_set");
        symbol(&tss_create, "tss_create");
        symbol(&tss_delete, "tss_delete");
    }
}

const PTHREAD_KEYS_MAX = 128;
const PTHREAD_DESTRUCTOR_ITERATIONS = 4;
const Dtor = *const fn (?*anyopaque) callconv(.c) void;

pub var __pthread_tsd_size: usize = @sizeOf(?*anyopaque) * PTHREAD_KEYS_MAX;
/// The values of the first thread.
pub var __pthread_tsd_main: [PTHREAD_KEYS_MAX]?*anyopaque = @splat(null);

/// What to call at the end of a thread. null: the key is free.
var keys: [PTHREAD_KEYS_MAX]?Dtor = @splat(null);
var key_lock = std.mem.zeroes(internal.pthread_rwlock_t);
var next_key: pthread_key_t = 0;

fn nodtor(_: ?*anyopaque) callconv(.c) void {}

pub fn __pthread_key_atfork(who: c_int) callconv(.c) void {
    if (who < 0) {
        _ = rwlock.__pthread_rwlock_rdlock(&key_lock);
    } else if (who == 0) {
        _ = rwlock.__pthread_rwlock_unlock(&key_lock);
    } else {
        key_lock = std.mem.zeroes(internal.pthread_rwlock_t);
    }
}

pub fn __pthread_key_create(k: *pthread_key_t, dtor: ?Dtor) callconv(.c) c_int {
    // The first thread, before any other.
    const self = internal.__pthread_self();
    const tsd: *?*anyopaque = @ptrCast(&self.tsd);
    if (tsd.* == null) self.tsd = &__pthread_tsd_main;

    _ = rwlock.__pthread_rwlock_wrlock(&key_lock);
    defer _ = rwlock.__pthread_rwlock_unlock(&key_lock);
    var j = next_key;
    while (true) {
        if (keys[j] == null) {
            keys[j] = dtor orelse &nodtor;
            next_key = j;
            k.* = j;
            return 0;
        }
        j = (j + 1) % PTHREAD_KEYS_MAX;
        if (j == next_key) return internal.no(.AGAIN);
    }
}

pub fn __pthread_key_delete(k: pthread_key_t) callconv(.c) c_int {
    const self = internal.__pthread_self();
    var set: internal.sigset_t = undefined;
    internal.__block_app_sigs(&set);
    _ = rwlock.__pthread_rwlock_wrlock(&key_lock);

    internal.__tl_lock();
    var td = self;
    while (true) {
        td.tsd[k] = null;
        td = td.next;
        if (td == self) break;
    }
    internal.__tl_unlock();

    keys[k] = null;
    _ = rwlock.__pthread_rwlock_unlock(&key_lock);
    internal.__restore_sigs(&set);
    return 0;
}

pub fn __pthread_tsd_run_dtors() callconv(.c) void {
    const self = internal.__pthread_self();
    var round: u32 = 0;
    while (self.flags.tsd_used and round < PTHREAD_DESTRUCTOR_ITERATIONS) : (round += 1) {
        _ = rwlock.__pthread_rwlock_rdlock(&key_lock);
        self.flags.tsd_used = false;
        for (0..PTHREAD_KEYS_MAX) |i| {
            const val = self.tsd[i];
            const dtor = keys[i];
            self.tsd[i] = null;
            if (val != null and dtor != null and dtor != @as(Dtor, &nodtor)) {
                _ = rwlock.__pthread_rwlock_unlock(&key_lock);
                dtor.?(val);
                _ = rwlock.__pthread_rwlock_rdlock(&key_lock);
            }
        }
        _ = rwlock.__pthread_rwlock_unlock(&key_lock);
    }
}

fn pthread_getspecific(k: pthread_key_t) callconv(.c) ?*anyopaque {
    return internal.__pthread_self().tsd[k];
}
fn pthread_setspecific(k: pthread_key_t, x: ?*const anyopaque) callconv(.c) c_int {
    const self = internal.__pthread_self();
    // A page that only has zeros may stay shared.
    if (self.tsd[k] != @constCast(x)) {
        self.tsd[k] = @constCast(x);
        self.flags.tsd_used = true;
    }
    return 0;
}
fn tss_create(k: *pthread_key_t, dtor: ?Dtor) callconv(.c) c_int {
    const thrd_error = 2;
    return if (__pthread_key_create(k, dtor) != 0) thrd_error else 0;
}
fn tss_delete(k: pthread_key_t) callconv(.c) void {
    _ = __pthread_key_delete(k);
}
