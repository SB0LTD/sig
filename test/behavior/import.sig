const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const a_namespace = @import("import/a_namespace.sig");

test "call fn via namespace lookup" {

    try expect(@as(i32, 1234) == a_namespace.foo());
}

test "importing the same thing gives the same import" {

    try expect(@import("std") == @import("std"));
}

test "import empty file" {

    _ = @import("import/empty.sig");
}
