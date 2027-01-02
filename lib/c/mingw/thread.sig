//! The threads of POSIX for Windows: what winpthreads does in mingw-w64, for programs compiled with
//! its headers pthread.h, pthread_time.h, sched.h and semaphore.h.
//!
//! Spin locks are in `../pthread.sig`.

const builtin = @import("builtin");

comptime {
    if (builtin.target.isMinGW()) {
        _ = @import("thread/core.sig");
        _ = @import("thread/time.sig");
        _ = @import("thread/attr.sig");
        _ = @import("thread/mutex.sig");
        _ = @import("thread/cond.sig");
        _ = @import("thread/rwlock.sig");
        _ = @import("thread/sem.sig");
    }
}

test {
    _ = @import("thread/core.sig");
    _ = @import("thread/time.sig");
    _ = @import("thread/attr.sig");
}
