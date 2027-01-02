//! What the compiler and the matcher of regular expressions have in common.
//!
//! These files follow TRE as musl has it: Copyright (c) 2001-2009 Ville Laurikari <vl@iki.fi>, all
//! rights reserved. Two-clause BSD licence: redistribution and use in source and binary forms, with or
//! without modification, are permitted provided that this notice and disclaimer are kept. THIS SOFTWARE
//! IS PROVIDED "AS IS", WITHOUT ANY EXPRESS OR IMPLIED WARRANTIES; THE COPYRIGHT HOLDER IS NOT LIABLE
//! FOR ANY DAMAGES ARISING FROM ITS USE.
//!
//! An expression becomes a syntax tree and then a TNFA, a nondeterministic automaton whose transitions
//! set tags to the current position. The offsets of the submatches come from the tags of the best path.

const std = @import("std");
const wint_t = std.c.wint_t;

pub extern "c" fn mbtowc(?*std.c.wchar_t, [*]const u8, usize) c_int;
pub extern "c" fn towupper(wint_t) wint_t;
pub extern "c" fn towlower(wint_t) wint_t;
pub extern "c" fn wctype([*:0]const u8) Class;
pub extern "c" fn iswctype(wint_t, Class) c_int;

/// A character class of the locale, the C type wctype_t. 0 is none.
pub const Class = c_ulong;

pub const max_char = 0x10ffff;

// Flags for regcomp().
pub const EXTENDED = 1;
pub const ICASE = 2;
pub const NEWLINE = 4;
pub const NOSUB = 8;

// Flags for regexec().
pub const NOTBOL = 1;
pub const NOTEOL = 2;

/// The results of the functions, as in regex.h.
pub const Result = enum(c_int) {
    ok,
    no_match,
    bad_pattern,
    collating_element,
    character_class,
    escape,
    back_reference,
    bracket,
    parenthesis,
    brace,
    bad_brace,
    range,
    no_space,
    bad_repetition,
};

/// The C type regex_t.
pub const Regex = extern struct {
    /// The number of subexpressions.
    nsub: usize,
    tnfa: ?*Tnfa,
    padding: [4]?*anyopaque,
    nsub2: usize,
    padding2: c_char,
};

/// Conditions of a transition besides the character.
pub const Assertions = struct {
    pub const line_start = 1;
    pub const line_end = 2;
    /// The character is in `Transition.class`.
    pub const class = 4;
    /// The character is in none of `Transition.neg_classes`.
    pub const neg_classes = 8;
    pub const word_start = 16;
    pub const word_end = 32;
    pub const word_boundary = 64;
    pub const no_word_boundary = 128;
    /// Instead of a character this takes what the submatch `Transition.backref` matched.
    pub const backref = 256;
};

/// A state of the automaton is an array of transitions. The last one has no `state`.
pub const Transition = struct {
    min: u32,
    max: u32,
    state: ?[*]const Transition,
    state_id: u32,
    /// The tags to set.
    tags: []const u32,
    assertions: u32,
    class: Class,
    backref: u32,
    neg_classes: []const Class,
};

/// Whether the best path has the lowest or the highest value of a tag.
pub const Direction = enum(u8) { minimize, maximize };

/// How to get the offsets of a submatch from the tags.
pub const Submatch = struct {
    start_tag: u32,
    end_tag: u32,
    /// The submatches around this one.
    parents: []const u32,
};

pub const Tnfa = struct {
    /// Holds everything that the other fields point to.
    arena: Arena,
    initial: [*]const Transition,
    final: [*]const Transition,
    /// Empty if nobody asked for submatches.
    submatches: []Submatch,
    /// Earlier tags are more important.
    directions: []Direction,
    /// Stands for the end of the match in `Submatch`. It is equal to the number of tags.
    end_tag: u32,
    num_states: u32,
    cflags: c_int,
    has_backrefs: bool,
};

/// Memory from malloc() in small pieces that are freed together.
pub const Arena = struct {
    blocks: ?*Block = null,
    /// The free part of the newest block of the usual size.
    free: []align(alignment) u8 = &.{},

    const alignment = 8;
    const block_len = 1024;
    const Block = struct {
        next: ?*Block,
        /// Keeps what follows aligned on 32-bit processors.
        padding: u32 align(alignment) = 0,
    };

    pub fn deinit(arena: *Arena) void {
        var next = arena.blocks;
        while (next) |block| {
            next = block.next;
            std.c.free(block);
        }
        arena.* = .{};
    }

    /// The memory is not initialized.
    pub fn alloc(arena: *Arena, comptime T: type, n: usize) error{OutOfMemory}![]T {
        comptime std.safety.assert(@alignOf(T) <= alignment);
        const wanted = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
        if (wanted > std.math.maxInt(usize) / 2) return error.OutOfMemory;
        const size = std.mem.alignForward(usize, wanted, alignment);
        if (size > arena.free.len) {
            // Large pieces get a block of their own.
            const len = @max(size, block_len);
            const memory = std.c.malloc(@sizeOf(Block) + len) orelse return error.OutOfMemory;
            const block: *Block = @ptrCast(@alignCast(memory));
            block.* = .{ .next = arena.blocks };
            arena.blocks = block;
            const bytes: [*]align(alignment) u8 = @alignCast(@as([*]u8, @ptrCast(memory)) + @sizeOf(Block));
            if (size >= block_len / 2) return @as([*]T, @ptrCast(bytes))[0..n];
            arena.free = bytes[0..len];
        }
        const result: [*]T = @ptrCast(arena.free.ptr);
        arena.free = @alignCast(arena.free[size..]);
        return result[0..n];
    }

    pub fn create(arena: *Arena, value: anytype) error{OutOfMemory}!*@TypeOf(value) {
        const result = try arena.alloc(@TypeOf(value), 1);
        result[0] = value;
        return &result[0];
    }

    pub fn dupe(arena: *Arena, comptime T: type, items: []const T) error{OutOfMemory}![]T {
        const result = try arena.alloc(T, items.len);
        @memcpy(result, items);
        return result;
    }
};

/// A growing array in memory from realloc().
pub fn List(comptime T: type, comptime max_len: usize) type {
    return struct {
        ptr: ?[*]T = null,
        len: usize = 0,
        capacity: usize = 0,

        const Self = @This();

        pub fn deinit(list: *Self) void {
            std.c.free(@ptrCast(list.ptr));
            list.* = .{};
        }

        pub fn items(list: *const Self) []T {
            return if (list.ptr) |ptr| ptr[0..list.len] else &.{};
        }

        pub fn append(list: *Self, item: T) error{OutOfMemory}!void {
            if (list.len == list.capacity) {
                if (list.len >= max_len) return error.OutOfMemory;
                const capacity = @min(@max(32, list.capacity * 2), max_len);
                const size = std.math.mul(usize, capacity, @sizeOf(T)) catch return error.OutOfMemory;
                const memory = std.c.realloc(@ptrCast(list.ptr), size) orelse return error.OutOfMemory;
                list.ptr = @ptrCast(@alignCast(memory));
                list.capacity = capacity;
            }
            list.ptr.?[list.len] = item;
            list.len += 1;
        }

        pub fn pop(list: *Self) ?T {
            if (list.len == 0) return null;
            list.len -= 1;
            return list.ptr.?[list.len];
        }
    };
}
