//! A C program as the translator wants it: types that know the typedefs they were written with,
//! expressions with every implicit cast as a node of its own, the macros. reader.sig makes it from
//! the trees of zpm's C front end. Everything is in lists of the caller's arena; names are slices
//! of the front end's memory, which has to live as long as this.

const std = @import("std");
const Writer = std.Io.Writer;
const cxx = @import("sig_cxx");

/// A place in the source for messages, and the text that stood there. 0: nothing.
pub const TokenIndex = u32;

pub const Token = struct {
    /// Position of the preprocessor.
    loc: u32,
    text: []const u8,
    /// The macro without parameters that is only this literal, by its place in `macros`.
    macro: ?u32 = null,
};

/// One token of what a macro is replaced with.
pub const CToken = struct {
    kind: cxx.lex.Kind,
    text: []const u8 = "",
    /// Of `macro_param`: which one.
    param: u32 = 0,
    /// It stands next to `##`.
    raw: bool = false,

    /// What messages call it.
    pub fn symbol(t: CToken) []const u8 {
        return switch (t.kind) {
            .ident, .number, .char_lit, .string_lit, .eof, .macro_param => nameOf(t.kind),
            else => if (t.text.len != 0) t.text else nameOf(t.kind),
        };
    }
    pub fn nameOf(kind: cxx.lex.Kind) []const u8 {
        return switch (kind) {
            .ident => "an identifier",
            .number => "a number",
            .char_lit => "a character literal",
            .string_lit => "a string literal",
            .eof, .macro_param => "",
            else => kind.punct(),
        };
    }
};

pub const Macro = struct {
    name: []const u8,
    loc: u32,
    is_func: bool,
    params: []const []const u8,
    tokens: []const CToken,
};

/// A type with its own const, volatile and restrict: all that it has, also those of its typedef.
pub const QualType = packed struct(u32) {
    @"const": bool = false,
    @"volatile": bool = false,
    restrict: bool = false,
    index: u29,

    pub fn unqualified(qt: QualType) QualType {
        return .{ .index = qt.index };
    }
    fn with(qt: QualType, more: QualType) QualType {
        var r = qt;
        r.@"const" = qt.@"const" or more.@"const";
        r.@"volatile" = qt.@"volatile" or more.@"volatile";
        r.restrict = qt.restrict or more.restrict;
        return r;
    }

    fn stored(qt: QualType, tree: *const Tree) *const Stored {
        return &tree.types.items[qt.index];
    }
    /// As it is written.
    pub fn @"type"(qt: QualType, tree: *const Tree) Type {
        return qt.stored(tree).ty;
    }
    pub const Base = struct { type: Type, qt: QualType };
    /// Behind typedefs and typeof.
    pub fn base(qt: QualType, tree: *const Tree) Base {
        var x = qt;
        while (true) switch (x.type(tree)) {
            .typedef => |d| x = d.base.with(x),
            .typeof => |d| x = d.base.with(x),
            else => |ty| return .{ .type = ty, .qt = x },
        };
    }
    pub fn is(qt: QualType, tree: *const Tree, tag: std.meta.Tag(Type)) bool {
        return std.meta.activeTag(qt.base(tree).type) == tag;
    }
    pub fn get(qt: QualType, tree: *const Tree, comptime tag: std.meta.Tag(Type)) ?@FieldType(Type, @tagName(tag)) {
        return switch (qt.base(tree).type) {
            tag => |payload| payload,
            else => null,
        };
    }
    pub fn getRecord(qt: QualType, tree: *const Tree) ?Type.Record {
        return switch (qt.base(tree).type) {
            .@"struct", .@"union" => |r| r,
            else => null,
        };
    }
    /// What a pointer points to, what an array or vector consists of.
    pub fn childType(qt: QualType, tree: *const Tree) QualType {
        return switch (qt.base(tree).type) {
            .pointer => |p| p.child,
            .array => |a| a.elem,
            .vector => |v| v.elem,
            .complex => |c| c,
            .atomic => |c| c,
            else => unreachable,
        };
    }
    pub fn childOfPointer(qt: QualType, tree: *const Tree) ?QualType {
        return if (qt.get(tree, .pointer)) |p| p.child else null;
    }
    pub fn arrayLen(qt: QualType, tree: *const Tree) ?u64 {
        return switch (qt.base(tree).type) {
            .array => |a| switch (a.len) {
                .fixed, .static => |n| n,
                else => null,
            },
            .vector => |v| v.len,
            else => null,
        };
    }

    pub fn sizeof(qt: QualType, tree: *const Tree) u64 {
        return qt.stored(tree).size;
    }
    pub fn bitSizeof(qt: QualType, tree: *const Tree) u64 {
        return switch (qt.base(tree).type) {
            .bool => 1,
            .bit_int => |b| b.bits,
            else => qt.sizeof(tree) * 8,
        };
    }
    pub fn alignof(qt: QualType, tree: *const Tree) u32 {
        return qt.stored(tree).alignment;
    }
    pub fn hasIncompleteSize(qt: QualType, tree: *const Tree) bool {
        return switch (qt.base(tree).type) {
            .void => true,
            .array => |a| a.len == .incomplete,
            .@"enum" => |e| e.tag == null,
            .@"struct", .@"union" => |r| r.layout == null,
            else => false,
        };
    }

    pub const ScalarKind = enum {
        none,
        bool,
        int,
        @"enum",
        float,
        complex_int,
        complex_float,
        nullptr_t,
        pointer,
        void_pointer,

        pub fn isInt(k: ScalarKind) bool {
            return switch (k) {
                .bool, .int, .@"enum", .complex_int => true,
                else => false,
            };
        }
        pub fn isFloat(k: ScalarKind) bool {
            return k == .float or k == .complex_float;
        }
        pub fn isReal(k: ScalarKind) bool {
            return k != .complex_int and k != .complex_float;
        }
        pub fn isPointer(k: ScalarKind) bool {
            return k == .pointer or k == .void_pointer;
        }
    };
    pub fn scalarKind(qt: QualType, tree: *const Tree) ScalarKind {
        return switch (qt.base(tree).type) {
            .bool => .bool,
            .int, .bit_int => .int,
            .@"enum" => .@"enum",
            .float => .float,
            .complex => |c| if (c.is(tree, .float)) .complex_float else .complex_int,
            .nullptr_t => .nullptr_t,
            .pointer => |p| if (p.child.is(tree, .void)) .void_pointer else .pointer,
            .atomic => |inner| inner.scalarKind(tree),
            else => .none,
        };
    }
    pub fn isInt(qt: QualType, tree: *const Tree) bool {
        return qt.scalarKind(tree).isInt();
    }
    pub fn isPointer(qt: QualType, tree: *const Tree) bool {
        return qt.scalarKind(tree).isPointer();
    }

    /// Of a number of the source, as C sees it; an enumeration counts as signed.
    pub fn isSigned(qt: QualType, tree: *const Tree) bool {
        return switch (qt.base(tree).type) {
            .bool => false,
            .int => |k| switch (k) {
                .char => tree.char_signed,
                .schar, .short, .int, .long, .long_long, .int128 => true,
                .uchar, .ushort, .uint, .ulong, .ulong_long, .uint128 => false,
            },
            .bit_int => |b| b.signedness == .signed,
            .complex, .atomic => |inner| inner.isSigned(tree),
            else => true,
        };
    }
    fn intRank(qt: QualType, tree: *const Tree) u64 {
        const bits = qt.bitSizeof(tree) * 16;
        return switch (qt.base(tree).type) {
            .bit_int => bits,
            .bool => bits + 1,
            .int => |k| bits + @as(u64, switch (k) {
                .char, .schar, .uchar => 2,
                .short, .ushort => 3,
                .int, .uint => 4,
                .long, .ulong => 6,
                .long_long, .ulong_long => 7,
                .int128, .uint128 => 8,
            }),
            .@"enum" => |e| if (e.tag) |tag| tag.intRank(tree) else 0,
            .complex, .atomic => |inner| inner.intRank(tree),
            else => 0,
        };
    }
    /// `.lt`: `b` is the larger one. Of the same size the unsigned one is.
    pub fn intRankOrder(a: QualType, b: QualType, tree: *const Tree) std.math.Order {
        const x = a.intRank(tree);
        const y = b.intRank(tree);
        const unsigned = !a.isSigned(tree);
        if (unsigned == !b.isSigned(tree)) return std.math.order(x, y);
        if (unsigned) return if (x >= y) .gt else .lt;
        return if (y >= x) .lt else .gt;
    }

    /// The same type for C, whatever const and volatile say.
    pub fn eql(a: QualType, b: QualType, tree: *const Tree) bool {
        if (a.index == b.index) return true;
        return a.stored(tree).same == b.stored(tree).same;
    }

    pub fn print(qt: QualType, tree: *const Tree, w: *Writer) Writer.Error!void {
        try qt.printBefore(tree, w);
        try qt.printAfter(tree, w);
    }
    fn printQualifiers(qt: QualType, w: *Writer) Writer.Error!void {
        if (qt.@"const") try w.writeAll("const ");
        if (qt.@"volatile") try w.writeAll("volatile ");
    }
    /// `int (*` of `int (*)[3]`.
    fn printBefore(qt: QualType, tree: *const Tree, w: *Writer) Writer.Error!void {
        switch (qt.type(tree)) {
            .pointer => |p| {
                try p.child.printBefore(tree, w);
                switch (p.child.type(tree)) {
                    .array, .func => try w.writeAll(" ("),
                    .pointer => {},
                    else => try w.writeByte(' '),
                }
                try w.writeByte('*');
                if (qt.@"const") try w.writeAll("const");
                if (qt.@"volatile") try w.writeAll(if (qt.@"const") " volatile" else "volatile");
                if (qt.restrict) try w.writeAll(if (qt.@"const" or qt.@"volatile") " restrict" else "restrict");
            },
            .array => |a| try a.elem.printBefore(tree, w),
            .func => |f| try f.return_type.printBefore(tree, w),
            else => |ty| {
                try qt.printQualifiers(w);
                switch (ty) {
                    .pointer, .array, .func => unreachable,
                    .void => try w.writeAll("void"),
                    .bool => try w.writeAll("_Bool"),
                    .nullptr_t => try w.writeAll("nullptr_t"),
                    .int => |k| try w.writeAll(k.spelling()),
                    .float => |k| try w.writeAll(k.spelling()),
                    .bit_int => |b| try w.print("{s}_BitInt({d})", .{ if (b.signedness == .unsigned) "unsigned " else "", b.bits }),
                    .complex => |inner| {
                        try w.writeAll("_Complex ");
                        try inner.print(tree, w);
                    },
                    .atomic => |inner| {
                        try w.writeAll("_Atomic(");
                        try inner.print(tree, w);
                        try w.writeByte(')');
                    },
                    .vector => |v| {
                        try w.print("{d} x ", .{v.len});
                        try v.elem.print(tree, w);
                    },
                    .@"struct" => |r| try printTag(w, "struct ", r.name),
                    .@"union" => |r| try printTag(w, "union ", r.name),
                    .@"enum" => |e| try printTag(w, "enum ", e.name),
                    .typedef => |d| try w.writeAll(d.name),
                    .typeof => |d| {
                        try w.writeAll("typeof(");
                        try d.base.print(tree, w);
                        try w.writeByte(')');
                    },
                }
            },
        }
    }
    fn printTag(w: *Writer, word: []const u8, name: []const u8) Writer.Error!void {
        // `(unnamed struct ...)` says it.
        if (name[0] != '(') try w.writeAll(word);
        try w.writeAll(name);
    }
    fn printAfter(qt: QualType, tree: *const Tree, w: *Writer) Writer.Error!void {
        switch (qt.type(tree)) {
            .pointer => |p| {
                switch (p.child.type(tree)) {
                    .array, .func => try w.writeByte(')'),
                    else => {},
                }
                try p.child.printAfter(tree, w);
            },
            .array => |a| {
                switch (a.len) {
                    .fixed => |n| try w.print("[{d}]", .{n}),
                    .static => |n| try w.print("[static {d}]", .{n}),
                    .incomplete => try w.writeAll("[]"),
                    .unspecified_variable => try w.writeAll("[*]"),
                    .variable => try w.writeAll("[<expr>]"),
                }
                try a.elem.printAfter(tree, w);
            },
            .func => |f| {
                try w.writeByte('(');
                for (f.params, 0..) |p, i| {
                    if (i != 0) try w.writeAll(", ");
                    try p.qt.print(tree, w);
                }
                if (f.kind == .variadic) try w.writeAll(if (f.params.len == 0) "..." else ", ...");
                if (f.kind == .normal and f.params.len == 0) try w.writeAll("void");
                try w.writeByte(')');
                try f.return_type.printAfter(tree, w);
            },
            else => {},
        }
    }
};

pub const Stored = struct {
    ty: Type,
    /// Bytes; 0 and 1 of a type that has none.
    size: u64 = 0,
    alignment: u32 = 1,
    /// Equal for types that are the same in C: the front end's number of it.
    same: u32,
};

pub const Type = union(enum) {
    void,
    bool,
    nullptr_t,
    int: Int,
    float: Float,
    bit_int: struct { bits: u32, signedness: std.builtin.Signedness },
    complex: QualType,
    atomic: QualType,
    pointer: Pointer,
    array: Array,
    func: Func,
    vector: Vector,
    @"struct": Record,
    @"union": Record,
    @"enum": Enum,
    typedef: Typedef,
    typeof: Typeof,

    pub const Int = enum {
        char,
        schar,
        uchar,
        short,
        ushort,
        int,
        uint,
        long,
        ulong,
        long_long,
        ulong_long,
        int128,
        uint128,

        fn spelling(k: Int) []const u8 {
            return switch (k) {
                .char => "char",
                .schar => "signed char",
                .uchar => "unsigned char",
                .short => "short",
                .ushort => "unsigned short",
                .int => "int",
                .uint => "unsigned int",
                .long => "long",
                .ulong => "unsigned long",
                .long_long => "long long",
                .ulong_long => "unsigned long long",
                .int128 => "__int128",
                .uint128 => "unsigned __int128",
            };
        }
    };
    pub const Float = enum {
        bf16,
        fp16,
        float16,
        float,
        double,
        long_double,
        float128,

        fn spelling(k: Float) []const u8 {
            return switch (k) {
                .bf16 => "__bf16",
                .fp16 => "__fp16",
                .float16 => "_Float16",
                .float => "float",
                .double => "double",
                .long_double => "long double",
                .float128 => "__float128",
            };
        }
    };
    pub const Pointer = struct { child: QualType };
    pub const Array = struct {
        elem: QualType,
        len: Len,

        pub const Len = union(enum) {
            incomplete,
            fixed: u64,
            static: u64,
            /// The expression is not kept.
            variable,
            unspecified_variable,
        };
    };
    pub const Vector = struct { elem: QualType, len: u32 };
    pub const Func = struct {
        return_type: QualType,
        params: []const Param,
        kind: Kind,
        cc: CallingConvention,

        pub const Param = struct { qt: QualType, name: []const u8, name_tok: TokenIndex };
        /// `old_style`: nobody said what the parameters are.
        pub const Kind = enum { normal, variadic, old_style };
        pub const CallingConvention = enum { default, stdcall, fastcall, thiscall, vectorcall, ms_abi, sysv_abi, regparm1, regparm2, regparm3, arm_aapcs };
    };
    pub const Record = struct {
        name: []const u8,
        fields: []const Field = &.{},
        /// Null: it is not complete.
        layout: ?Layout = null,

        pub const Field = struct {
            qt: QualType,
            name: []const u8,
            /// 0 of one without a name.
            name_tok: TokenIndex,
            bit_width: ?u32 = null,
            layout: struct { offset_bits: u64, size_bits: u64 },
        };
        pub const Layout = struct { size_bits: u64, field_alignment_bits: u32, pointer_alignment_bits: u32 };

        pub fn isAnonymous(r: Record) bool {
            return r.name[0] == '(';
        }
    };
    pub const Enum = struct {
        name: []const u8,
        /// Null: it is not complete.
        tag: ?QualType = null,
        fields: []const Field = &.{},
        name_tok: TokenIndex,

        pub const Field = struct { qt: QualType, name: []const u8, name_tok: TokenIndex, value: Value };

        pub fn isAnonymous(e: Enum) bool {
            return e.name[0] == '(';
        }
    };
    pub const Typedef = struct { name: []const u8, decl_node: Node.Index, base: QualType };
    pub const Typeof = struct { expr: ?Node.Index, base: QualType };
};

/// What is known of an expression before the program runs.
pub const Value = union(enum) {
    int: Int,
    float: f128,
    /// Of a string, without the zero at its end; wide ones little endian.
    bytes: []const u8,

    pub const Int = struct {
        negative: bool = false,
        magnitude: u128,

        pub fn order(a: Int, b: Int) std.math.Order {
            if (a.negative != b.negative) return if (a.negative) .lt else .gt;
            const o = std.math.order(a.magnitude, b.magnitude);
            return if (a.negative) o.invert() else o;
        }
        /// The low `bits` of `word`.
        pub fn of(word: u128, bits: u32, signed: bool) Int {
            if (bits == 0) return .{ .magnitude = 0 };
            const x = if (bits >= 128) word else word & ((@as(u128, 1) << @intCast(bits)) - 1);
            const top = @as(u128, 1) << @intCast(@min(bits, 128) - 1);
            if (!signed or x & top == 0) return .{ .magnitude = x };
            return .{ .negative = true, .magnitude = (top - (x & (top - 1))) };
        }
        /// As two's complement.
        pub fn raw(x: Int) u128 {
            return if (x.negative) 0 -% x.magnitude else x.magnitude;
        }
    };

    pub fn isZero(v: Value) bool {
        return switch (v) {
            .int => |x| x.magnitude == 0,
            .float => |x| x == 0,
            .bytes => false,
        };
    }
    /// Whether an integer of the type `qt` can be this.
    pub fn fits(v: Value, qt: QualType, tree: *const Tree) bool {
        if (v != .int) return false;
        const bits: u32 = @intCast(@min(qt.bitSizeof(tree), 128));
        if (bits == 0) return false;
        const signed = switch (qt.base(tree).type) {
            .@"enum" => |e| (e.tag orelse return false).isSigned(tree),
            else => qt.isSigned(tree),
        };
        const top = @as(u128, 1) << @intCast(bits - 1);
        if (v.int.negative) return signed and v.int.magnitude <= top;
        return v.int.magnitude <= if (signed) top - 1 else (top - 1) + top;
    }

    /// Of a number with a point: as short as its type allows.
    pub fn printFloat(v: Value, qt: QualType, tree: *const Tree, w: *Writer) Writer.Error!void {
        const x: f64 = @floatCast(v.float);
        try switch (qt.base(tree).type.float) {
            .fp16, .float16 => w.print("{d}", .{@round(x * 1000) / 1000}),
            .float => w.print("{d}", .{@round(x * 1000000) / 1000000}),
            else => w.print("{d}", .{x}),
        };
    }

    /// Unit `i` of a string whose elements have `size` bytes.
    pub fn unit(v: Value, size: u64, i: usize) u32 {
        return switch (size) {
            1 => v.bytes[i],
            2 => std.mem.readInt(u16, v.bytes[i * 2 ..][0..2], .little),
            4 => std.mem.readInt(u32, v.bytes[i * 4 ..][0..4], .little),
            else => unreachable,
        };
    }
    /// The text of a string for Sig, without quotes.
    pub fn printString(v: Value, qt: QualType, tree: *const Tree, w: *Writer) Writer.Error!void {
        const size = qt.childType(tree).sizeof(tree);
        if (size == 1) return std.sig.stringEscape(v.bytes, w);
        const n = v.bytes.len / @as(usize, @intCast(size));
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var c = v.unit(size, i);
            if (size == 2 and c >= 0xd800 and c < 0xdc00 and i + 1 < n) {
                const low = v.unit(size, i + 1);
                if (low >= 0xdc00 and low < 0xe000) {
                    c = 0x10000 + (((c - 0xd800) << 10) | (low - 0xdc00));
                    i += 1;
                }
            }
            if (c > 0x10ffff or (c >= 0xd800 and c < 0xe000)) {
                try w.print("\\x{x}", .{c});
            } else if (c < 0x80) {
                try std.sig.stringEscape(&.{@as(u8, @intCast(c))}, w);
            } else try w.print("{u}", .{@as(u21, @intCast(c))});
        }
    }
};

/// What attributes and pragmas say about a function or variable.
pub const Attributes = struct {
    weak: bool = false,
    always_inline: bool = false,
    noreturn: bool = false,
    section: ?[]const u8 = null,
    /// The function that is called with the address of the variable when its block ends.
    cleanup: ?[]const u8 = null,
    alignment: ?u32 = null,

    pub fn linkage(a: Attributes) std.builtin.GlobalLinkage {
        return if (a.weak) .weak else .strong;
    }
};

pub const Node = union(enum) {
    // ---- declarations ----
    typedef: struct { name_tok: TokenIndex, qt: QualType },
    struct_decl: RecordDecl,
    union_decl: RecordDecl,
    /// `definition`: where its members are, when that comes later.
    struct_forward_decl: ForwardDecl,
    union_forward_decl: ForwardDecl,
    enum_decl: RecordDecl,
    enum_forward_decl: ForwardDecl,
    function: Function,
    variable: Variable,
    static_assert: StaticAssert,
    global_asm: GlobalAsm,

    // ---- statements ----
    compound_stmt: CompoundStmt,
    decl_stmt: struct { decls: []const Index },
    return_stmt: ReturnStmt,
    null_stmt,
    if_stmt: IfStmt,
    while_stmt: WhileStmt,
    do_while_stmt: WhileStmt,
    for_stmt: ForStmt,
    continue_stmt,
    break_stmt,
    switch_stmt: SwitchStmt,
    case_stmt: struct { start: Index, end: ?Index, body: Index },
    default_stmt: struct { body: Index },
    labeled_stmt: struct { body: Index },
    goto_stmt,
    asm_stmt,

    // ---- expressions ----
    paren_expr: Unary,
    cast: Cast,
    decl_ref_expr: DeclRef,
    enumeration_ref: DeclRef,
    addr_of_expr: Unary,
    deref_expr: Unary,
    bool_not_expr: Unary,
    bit_not_expr: Unary,
    plus_expr: Unary,
    negate_expr: Unary,
    pre_inc_expr: Unary,
    pre_dec_expr: Unary,
    post_inc_expr: Unary,
    post_dec_expr: Unary,
    mul_expr: Binary,
    div_expr: Binary,
    mod_expr: Binary,
    add_expr: Binary,
    sub_expr: Binary,
    shl_expr: Binary,
    shr_expr: Binary,
    bit_and_expr: Binary,
    bit_xor_expr: Binary,
    bit_or_expr: Binary,
    less_than_expr: Binary,
    greater_than_expr: Binary,
    less_than_equal_expr: Binary,
    greater_than_equal_expr: Binary,
    equal_expr: Binary,
    not_equal_expr: Binary,
    bool_and_expr: Binary,
    bool_or_expr: Binary,
    comma_expr: Binary,
    assign_expr: Binary,
    /// `a += b`: the right side is the whole operation, `a + b`, in which a
    /// `compound_assign_dummy_expr` stands for `a`.
    mul_assign_expr: Binary,
    div_assign_expr: Binary,
    mod_assign_expr: Binary,
    add_assign_expr: Binary,
    sub_assign_expr: Binary,
    shl_assign_expr: Binary,
    shr_assign_expr: Binary,
    bit_and_assign_expr: Binary,
    bit_xor_assign_expr: Binary,
    bit_or_assign_expr: Binary,
    compound_assign_dummy_expr,
    member_access_expr: MemberAccess,
    member_access_ptr_expr: MemberAccess,
    /// The base is always the pointer or array.
    array_access_expr: ArrayAccess,
    call_expr: Call,
    builtin_call_expr: BuiltinCall,
    cond_expr: Conditional,
    /// `a ?: b`; `then_expr` is not used.
    binary_cond_expr: Conditional,
    int_literal,
    char_literal: CharLiteral,
    float_literal: struct { qt: QualType, literal_tok: TokenIndex },
    string_literal_expr: CharLiteral,
    bool_literal,
    nullptr_literal,
    compound_literal_expr: CompoundLiteral,
    /// Zero, for what the source does not say.
    default_init_expr: DefaultInit,
    array_init_expr: ContainerInit,
    struct_init_expr: ContainerInit,
    union_init_expr: UnionInit,
    /// `count` elements that are zero.
    array_filler_expr: struct { count: u64 },
    sizeof_expr: TypeInfo,
    alignof_expr: TypeInfo,
    stmt_expr: Unary,
    builtin_convertvector: Convertvector,
    builtin_shufflevector: Shufflevector,
    /// An expression that the translator has no way for; `what` goes into the message.
    unsupported_expr: struct { tok: TokenIndex, what: []const u8 },

    pub const Index = enum(u32) {
        _,

        pub fn get(i: Index, tree: *const Tree) Node {
            return tree.nodes.items[@backingInt(i)].node;
        }
        /// Of expressions and declarations.
        pub fn qt(i: Index, tree: *const Tree) QualType {
            return tree.nodes.items[@backingInt(i)].qt.?;
        }
        pub fn tok(i: Index, tree: *const Tree) TokenIndex {
            return tree.nodes.items[@backingInt(i)].tok;
        }
    };

    pub const RecordDecl = struct { container_qt: QualType };
    pub const ForwardDecl = struct { container_qt: QualType, definition: ?Index };
    pub const Function = struct {
        name_tok: TokenIndex,
        qt: QualType,
        static: bool,
        @"inline": bool,
        body: ?Index,
        /// The declaration with the body, when this is not it.
        definition: ?Index,
        attributes: Attributes,
    };
    pub const Variable = struct {
        name_tok: TokenIndex,
        qt: QualType,
        storage_class: StorageClass,
        thread_local: bool,
        initializer: ?Index,
        definition: ?Index,
        attributes: Attributes,
    };
    pub const StorageClass = enum { auto, static, @"extern" };
    pub const StaticAssert = struct { cond: Index, message: ?Index };
    pub const GlobalAsm = struct { asm_str: Index };

    pub const CompoundStmt = struct { body: []const Index };
    pub const ReturnStmt = struct {
        operand: union(enum) {
            none,
            expr: Index,
            /// The end of a function that has a result; true: of `main`, which gives zero.
            implicit: bool,
        },
    };
    pub const IfStmt = struct { cond: Index, then_body: Index, else_body: ?Index };
    pub const WhileStmt = struct { cond: Index, body: Index };
    pub const ForStmt = struct { init: ?Index, cond: ?Index, incr: ?Index, body: Index };
    pub const SwitchStmt = struct { switch_tok: TokenIndex, cond: Index, body: Index };

    pub const Unary = struct { qt: QualType, op_tok: TokenIndex, operand: Index };
    pub const Binary = struct { qt: QualType, op_tok: TokenIndex, lhs: Index, rhs: Index };
    pub const Cast = struct {
        qt: QualType,
        l_paren: TokenIndex,
        kind: Kind,
        operand: Index,
        implicit: bool,

        pub const Kind = enum {
            to_void,
            /// The same value and type, but for const and volatile.
            no_op,
            /// Between pointers, or of the same bits.
            bitcast,
            array_to_pointer,
            function_to_pointer,
            lval_to_rval,
            null_to_pointer,
            int_cast,
            int_to_bool,
            int_to_float,
            int_to_pointer,
            bool_to_int,
            bool_to_float,
            bool_to_pointer,
            float_to_int,
            float_to_bool,
            float_cast,
            pointer_to_int,
            pointer_to_bool,
            /// To a union that has a member of this type.
            union_cast,
            atomic_to_non_atomic,
            non_atomic_to_atomic,
            /// Something with a complex number.
            complex,
        };
    };
    pub const DeclRef = struct { qt: QualType, name_tok: TokenIndex, decl: Index };
    pub const MemberAccess = struct { qt: QualType, base: Index, access_tok: TokenIndex, member_index: u32 };
    pub const ArrayAccess = struct { qt: QualType, base: Index, index: Index };
    pub const Call = struct { qt: QualType, callee: Index, args: []const Index };
    pub const BuiltinCall = struct { qt: QualType, builtin_tok: TokenIndex, args: []const Index };
    pub const Conditional = struct { qt: QualType, cond: Index, then_expr: Index, else_expr: Index };
    pub const CharLiteral = struct {
        qt: QualType,
        literal_tok: TokenIndex,
        kind: Kind,

        pub const Kind = enum { ascii, wide, utf8, utf16, utf32 };
    };
    pub const CompoundLiteral = struct { qt: QualType, l_paren_tok: TokenIndex, storage_class: StorageClass, thread_local: bool, initializer: Index };
    pub const DefaultInit = struct { qt: QualType, last_tok: TokenIndex };
    /// One item for each member of a struct; of an array its elements, with fillers.
    pub const ContainerInit = struct { container_qt: QualType, l_brace_tok: TokenIndex, items: []const Index };
    pub const UnionInit = struct { union_qt: QualType, l_brace_tok: TokenIndex, field_index: u32, initializer: ?Index };
    pub const TypeInfo = struct { qt: QualType, op_tok: TokenIndex, expr: ?Index, operand_qt: QualType };
    pub const Convertvector = struct { dest_qt: QualType, builtin_tok: TokenIndex, operand: Index };
    pub const Shufflevector = struct { qt: QualType, builtin_tok: TokenIndex, lhs: Index, rhs: Index, indexes: []const Index };
};

pub const Entry = struct {
    node: Node,
    tok: TokenIndex,
    qt: ?QualType = null,
    value: ?Value = null,
};

pub const Tree = struct {
    target: *const std.Target,
    char_signed: bool,
    pp: *const cxx.pp.Preprocessor,
    types: std.ArrayList(Stored) = .empty,
    nodes: std.ArrayList(Entry) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    /// In the order in which their names were first defined; not those of the compiler.
    macros: std.ArrayList(Macro) = .empty,
    root_decls: std.ArrayList(Node.Index) = .empty,
    /// Typedefs that no source has, `__builtin_va_list`: those that were named.
    implicit_typedefs: std.ArrayList(Node.Index) = .empty,

    pub fn tokSlice(tree: *const Tree, tok: TokenIndex) []const u8 {
        return tree.tokens.items[tok].text;
    }
    pub fn valueOf(tree: *const Tree, node: Node.Index) ?Value {
        return tree.nodes.items[@backingInt(node)].value;
    }
};

test "integers of a type" {
    const expect = std.testing.expect;
    const I = Value.Int;
    try expect(std.meta.eql(I.of(0xff, 8, true), .{ .negative = true, .magnitude = 1 }));
    try expect(std.meta.eql(I.of(0x80, 8, true), .{ .negative = true, .magnitude = 128 }));
    try expect(std.meta.eql(I.of(0xff, 8, false), .{ .magnitude = 255 }));
    try expect(std.meta.eql(I.of(0x17f, 8, true), .{ .magnitude = 127 }));
    try expect(I.of(std.math.maxInt(u128), 128, true).raw() == std.math.maxInt(u128));
    try expect(I.of(0xff, 8, true).order(.{ .magnitude = 0 }) == .lt);
    try expect(I.of(0xfe, 8, true).order(I.of(0xff, 8, true)) == .lt);
}
