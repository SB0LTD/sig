const std = @import("std");
const builtin = @import("builtin");
const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&insque, "insque");
        symbol(&remque, "remque");

        symbol(&lsearch, "lsearch");
        symbol(&lfind, "lfind");

        symbol(&hcreate, "hcreate");
        symbol(&hdestroy, "hdestroy");
        symbol(&hsearch, "hsearch");
        symbol(&hcreate_r, "hcreate_r");
        symbol(&hdestroy_r, "hdestroy_r");
        symbol(&hsearch_r, "hsearch_r");
    }
    if (builtin.target.isMuslLibC() or builtin.target.isMinGW()) {
        symbol(&tsearch, "tsearch");
        symbol(&tfind, "tfind");
        symbol(&tdelete, "tdelete");
        symbol(&tdestroy, "tdestroy");
        symbol(&twalk, "twalk");
    }
}

/// Not defined in `std.c` because C headers don't either.
const Node = extern struct {
    next: ?*Node,
    prev: ?*Node,
};

fn insque(element: *anyopaque, pred: ?*anyopaque) callconv(.c) void {
    const e: *Node = @ptrCast(@alignCast(element));

    if (pred) |p_ptr| {
        const p: *Node = @ptrCast(@alignCast(p_ptr));
        e.next = p.next;
        e.prev = p;
        p.next = e;

        if (e.next) |next| {
            next.prev = e;
        }
    } else {
        e.next = null;
        e.prev = null;
    }
}

fn remque(element: *anyopaque) callconv(.c) void {
    const e: *Node = @ptrCast(@alignCast(element));

    if (e.next) |next| next.prev = e.prev;
    if (e.prev) |prev| prev.next = e.next;
}

const Compare = *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int;

fn lsearch(key: *const anyopaque, base: *anyopaque, count: *usize, width: usize, compare: Compare) callconv(.c) ?*anyopaque {
    if (lfind(key, base, count, width, compare)) |found| return found;
    const end = @as([*]u8, @ptrCast(base)) + count.* * width;
    @memcpy(end[0..width], @as([*]const u8, @ptrCast(key)));
    count.* += 1;
    return end;
}

fn lfind(key: *const anyopaque, base: *const anyopaque, count: *usize, width: usize, compare: Compare) callconv(.c) ?*anyopaque {
    const bytes: [*]const u8 = @ptrCast(base);
    for (0..count.*) |i| {
        const elem = bytes + i * width;
        if (compare(key, elem) == 0) return @constCast(elem);
    }
    return null;
}

/// A node of the AVL tree behind tsearch(). C programs read `key` through the node pointers
/// they get, so it has to be the first field.
const TreeNode = extern struct {
    key: ?*const anyopaque,
    children: [2]?*TreeNode,
    height: c_int,

    fn heightOf(node: ?*const TreeNode) c_int {
        return if (node) |n| n.height else 0;
    }
};

/// An AVL tree of n nodes is less than 1.44*log2(n+2)-0.3 high; this is a safe upper bound.
const max_tree_height = @bitSizeOf(usize) * 3 / 2;

/// Restores the balance of the subtree at `link` after one of its children changed height by one.
/// Returns whether the height of the subtree changed.
fn rebalance(link: *?*TreeNode) bool {
    const x = link.*.?;
    const left = TreeNode.heightOf(x.children[0]);
    const right = TreeNode.heightOf(x.children[1]);
    const old = x.height;
    if (@abs(left - right) < 2) {
        x.height = @max(left, right) + 1;
        return x.height != old;
    }

    const deep: usize = @intFromBool(left < right);
    const y = x.children[deep].?;
    const inner = y.children[1 - deep];
    const inner_height = TreeNode.heightOf(inner);
    if (inner_height > TreeNode.heightOf(y.children[deep])) {
        //   x
        //  / \ deep         z
        // A   y            / \
        //    / \   -->    x   y
        //   z   D        /|   |\
        //  / \          A B   C D
        // B   C
        const z = inner.?;
        x.children[deep] = z.children[1 - deep];
        y.children[1 - deep] = z.children[deep];
        z.children[1 - deep] = x;
        z.children[deep] = y;
        x.height = inner_height;
        y.height = inner_height;
        z.height = inner_height + 1;
        link.* = z;
    } else {
        //   x               y
        //  / \             / \
        // A   y    -->    x   D
        //    / \         / \
        //   z   D       A   z
        x.children[deep] = inner;
        y.children[1 - deep] = x;
        x.height = inner_height + 1;
        y.height = inner_height + 2;
        link.* = y;
    }
    return link.*.?.height != old;
}

fn treeRoot(root: *?*anyopaque) *?*TreeNode {
    return @ptrCast(@alignCast(root));
}

fn tsearch(key: ?*const anyopaque, maybe_root: ?*?*anyopaque, compare: TreeCompare) callconv(.c) ?*anyopaque {
    const root = treeRoot(maybe_root orelse return null);
    // The links on the way from the root to the new node.
    var path: [max_tree_height]*?*TreeNode = undefined;
    path[0] = root;
    var depth: usize = 0;
    while (path[depth].*) |node| {
        const order = compare(key, node.key);
        if (order == 0) return node;
        depth += 1;
        path[depth] = &node.children[@intFromBool(order > 0)];
    }
    const new: *TreeNode = @ptrCast(@alignCast(std.c.malloc(@sizeOf(TreeNode)) orelse return null));
    new.* = .{ .key = key, .children = .{ null, null }, .height = 1 };
    path[depth].* = new;
    while (depth > 0) {
        depth -= 1;
        if (!rebalance(path[depth])) break;
    }
    return new;
}

const TreeCompare = *const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) c_int;

fn tfind(key: ?*const anyopaque, maybe_root: ?*const ?*anyopaque, compare: TreeCompare) callconv(.c) ?*anyopaque {
    var next: ?*TreeNode = @ptrCast(@alignCast((maybe_root orelse return null).*));
    while (next) |node| {
        const order = compare(key, node.key);
        if (order == 0) return node;
        next = node.children[@intFromBool(order > 0)];
    }
    return null;
}

/// Returns the parent of the deleted node, or an arbitrary pointer that is not null if that was the root.
fn tdelete(noalias key: ?*const anyopaque, noalias maybe_root: ?*?*anyopaque, compare: TreeCompare) callconv(.c) ?*anyopaque {
    const root = treeRoot(maybe_root orelse return null);
    var path: [max_tree_height + 1]*?*TreeNode = undefined;
    path[0] = root;
    var depth: usize = 0;
    var node = while (path[depth].*) |n| {
        const order = compare(key, n.key);
        if (order == 0) break n;
        depth += 1;
        path[depth] = &n.children[@intFromBool(order > 0)];
    } else return null;
    const parent: *anyopaque = if (depth == 0) @ptrCast(root) else path[depth - 1].*.?;

    var child = node.children[1];
    if (node.children[0]) |left| {
        // Free the preceding node instead, after its key has moved here.
        const deleted = node;
        depth += 1;
        path[depth] = &node.children[0];
        node = left;
        while (node.children[1]) |right| {
            depth += 1;
            path[depth] = &node.children[1];
            node = right;
        }
        deleted.key = node.key;
        child = node.children[0];
    }

    // The freed node has at most one child: move it up and rebalance.
    std.c.free(node);
    path[depth].* = child;
    while (depth > 0) {
        depth -= 1;
        if (!rebalance(path[depth])) break;
    }
    return parent;
}

fn tdestroy(root: ?*anyopaque, maybe_free_key: ?*const fn (?*anyopaque) callconv(.c) void) callconv(.c) void {
    const node: *TreeNode = @ptrCast(@alignCast(root orelse return));
    tdestroy(node.children[0], maybe_free_key);
    tdestroy(node.children[1], maybe_free_key);
    if (maybe_free_key) |freeKey| freeKey(@constCast(node.key));
    std.c.free(node);
}

/// The C enum VISIT.
const Visit = enum(c_int) { preorder, postorder, endorder, leaf };
const Visitor = *const fn (*const anyopaque, Visit, c_int) callconv(.c) void;

fn twalk(root: ?*const anyopaque, visit: Visitor) callconv(.c) void {
    walkTree(@ptrCast(@alignCast(root)), visit, 0);
}

fn walkTree(maybe_node: ?*const TreeNode, visit: Visitor, depth: c_int) void {
    const node = maybe_node orelse return;
    if (node.height == 1) return visit(node, .leaf, depth);
    visit(node, .preorder, depth);
    walkTree(node.children[0], visit, depth + 1);
    visit(node, .postorder, depth);
    walkTree(node.children[1], visit, depth + 1);
    visit(node, .endorder, depth);
}

/// The C struct ENTRY.
const Entry = extern struct {
    key: ?[*:0]u8,
    data: ?*anyopaque,
};

/// The C enum ACTION.
const Action = enum(c_int) { find, enter, _ };

/// The C struct hsearch_data.
const HashTable = extern struct {
    table: ?*Table,
    unused1: c_uint,
    unused2: c_uint,
};

/// An open addressing hash table of 2^n entries, with quadratic probing. When it cannot grow for
/// want of memory it is still usable.
const Table = extern struct {
    entries: ?[*]Entry,
    mask: usize,
    used: usize,

    /// The entry that holds `key`, or the free one where it belongs.
    fn lookup(table: *const Table, key: [*:0]const u8, hash: usize) *Entry {
        var i = hash;
        var step: usize = 1;
        while (true) : (step += 1) {
            const entry = &table.entries.?[i & table.mask];
            const present = entry.key orelse return entry;
            if (std.mem.orderZ(u8, present, key) == .eq) return entry;
            i +%= step;
        }
    }

    fn resize(table: *Table, wanted: usize) bool {
        const max_size = std.math.maxInt(usize) / 2 + 1;
        var new_size: usize = 8;
        while (new_size < @min(wanted, max_size)) new_size *= 2;
        const new: [*]Entry = @ptrCast(@alignCast(std.c.calloc(new_size, @sizeOf(Entry)) orelse return false));

        const old = table.entries;
        const old_size = table.mask + 1;
        table.entries = new;
        table.mask = new_size - 1;
        if (old) |entries| {
            for (entries[0..old_size]) |entry| {
                const key = entry.key orelse continue;
                table.lookup(key, hashKey(key)).* = entry;
            }
            std.c.free(entries);
        }
        return true;
    }
};

fn hashKey(key: [*:0]const u8) usize {
    var hash: usize = 0;
    for (std.mem.span(key)) |byte| hash = 31 *% hash +% byte;
    return hash;
}

var global_table: HashTable = .{ .table = null, .unused1 = 0, .unused2 = 0 };

fn hcreate(size: usize) callconv(.c) c_int {
    return hcreate_r(size, &global_table);
}

fn hdestroy() callconv(.c) void {
    hdestroy_r(&global_table);
}

fn hsearch(item: Entry, action: Action) callconv(.c) ?*Entry {
    var result: ?*Entry = undefined;
    _ = hsearch_r(item, action, &result, &global_table);
    return result;
}

fn hcreate_r(size: usize, data: *HashTable) callconv(.c) c_int {
    data.table = @ptrCast(@alignCast(std.c.calloc(1, @sizeOf(Table))));
    const table = data.table orelse return 0;
    if (!table.resize(size)) {
        std.c.free(table);
        data.table = null;
        return 0;
    }
    return 1;
}

fn hdestroy_r(data: *HashTable) callconv(.c) void {
    if (data.table) |table| std.c.free(@ptrCast(table.entries));
    std.c.free(data.table);
    data.table = null;
}

fn hsearch_r(item: Entry, action: Action, result: *?*Entry, data: *HashTable) callconv(.c) c_int {
    const table = data.table.?;
    const key = item.key.?;
    const hash = hashKey(key);
    var entry = table.lookup(key, hash);
    if (entry.key == null) {
        if (action == .find) {
            result.* = null;
            return 0;
        }
        entry.* = item;
        table.used += 1;
        if (table.used > table.mask - table.mask / 4) {
            if (!table.resize(2 * table.used)) {
                table.used -= 1;
                entry.key = null;
                result.* = null;
                return 0;
            }
            entry = table.lookup(key, hash);
        }
    }
    result.* = entry;
    return 1;
}

test "AVL tree keeps order and balance" {
    if (!builtin.link_libc) return error.SkipZigTest;
    const order = struct {
        fn compare(a: ?*const anyopaque, b: ?*const anyopaque) callconv(.c) c_int {
            const x: *const u32 = @ptrCast(@alignCast(a.?));
            const y: *const u32 = @ptrCast(@alignCast(b.?));
            return @intFromBool(x.* > y.*) - @as(c_int, @intFromBool(x.* < y.*));
        }
        fn check(node: ?*const TreeNode) !c_int {
            const n = node orelse return 0;
            const left = try check(n.children[0]);
            const right = try check(n.children[1]);
            try std.testing.expect(@abs(left - right) < 2);
            try std.testing.expectEqual(@max(left, right) + 1, n.height);
            return n.height;
        }
    };
    var keys: [200]u32 = undefined;
    for (&keys, 0..) |*key, i| key.* = @intCast(i);

    var root: ?*anyopaque = null;
    for (&keys) |*key| try std.testing.expect(tsearch(key, &root, order.compare) != null);
    _ = try order.check(@ptrCast(@alignCast(root)));
    for (&keys) |*key| {
        const node: *TreeNode = @ptrCast(@alignCast(tfind(key, &root, order.compare).?));
        try std.testing.expectEqual(@as(?*const anyopaque, key), node.key);
    }
    for (0..150) |i| {
        try std.testing.expect(tdelete(&keys[(i * 7) % 200], &root, order.compare) != null);
        _ = try order.check(@ptrCast(@alignCast(root)));
    }
    try std.testing.expect(tfind(&keys[7], &root, order.compare) == null);
    tdestroy(root, null);
}

test "hash table grows" {
    if (!builtin.link_libc) return error.SkipZigTest;
    var data: HashTable = undefined;
    try std.testing.expectEqual(1, hcreate_r(1, &data));
    defer hdestroy_r(&data);
    var names: [100][4:0]u8 = undefined;
    var found: ?*Entry = null;
    for (&names, 0..) |*name, i| {
        name.* = .{ 'k', '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)), 0 };
        try std.testing.expectEqual(1, hsearch_r(.{ .key = name, .data = name }, .enter, &found, &data));
    }
    for (&names) |*name| {
        try std.testing.expectEqual(1, hsearch_r(.{ .key = name, .data = null }, .find, &found, &data));
        try std.testing.expectEqual(@as(?*anyopaque, name), found.?.data);
    }
    var missing = "nope".*;
    try std.testing.expectEqual(0, hsearch_r(.{ .key = &missing, .data = null }, .find, &found, &data));
}
