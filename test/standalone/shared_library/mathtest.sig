export var exported_var: i32 = 9999;

export fn add(a: i32, b: i32) i32 {
    return a + b;
}

threadlocal var calls: i32 = 5;

/// A thread-local variable of a library is not at a fixed place.
export fn count() i32 {
    calls += 1;
    return calls;
}
