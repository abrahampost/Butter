//! Bytecode container for the Butter VM: the fixed-width instruction
//! encoding, the constant pool, and a disassembler. See ISA.bnf for the
//! full instruction-set reference.

const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;

/// One job per opcode; see ISA.bnf section 3 for exact semantics.
pub const OpCode = enum(u8) {
    push_const,
    push_true,
    push_false,
    pop,

    load_local,
    store_local,
    // Fuses the for-loop increment's LOAD_LOCAL + PUSH_CONST #1 + ADD +
    // STORE_LOCAL + POP (compiler.zig's `compileFor`) into one dispatch:
    // stack[bp+operand] += 1 in place, no push/pop at all. Only ever
    // emitted for the loop's own hidden variable, which `compileFor`
    // declares INT and every in-body reassignment (compileStmt's `.assign`
    // arm) is type-checked against before it can reach STORE_LOCAL — so,
    // like FIELD_GET/FIELD_SET (ISA.bnf section 19), there is no reachable
    // program state where this slot holds anything but INT, and no
    // TypeMismatch check is needed. Overflow IS still possible — the body
    // can reassign the loop variable arbitrarily close to i64 max before
    // this runs — so it's checked exactly as ADD's own INT/INT path would.
    inc_local,
    load_index,
    store_index,

    // Generic (unsized) array support — a single-slot runtime reference
    // value rather than raw consecutive slots (ISA.bnf section 6's
    // generic-array addendum). `make_array_ref`'s operand packs
    // (slot, length) exactly like LOAD_INDEX/STORE_INDEX, since both are
    // compile-time constants at the point a reference is synthesized from
    // a concrete local array. The other three address a slot holding an
    // already-synthesized `Value.array_ref` — no length to pack, since the
    // whole point is that it's read from the reference at runtime instead.
    make_array_ref,
    load_index_ref,
    store_index_ref,
    load_ref_len,

    add,
    sub,
    mul,
    div,
    mod,
    pow,

    neg,
    not,

    eq,
    neq,
    lt,
    lte,
    gt,
    gte,

    jump,
    jump_if_false,
    // Fuses JUMP_IF_FALSE with the POP the compiler always emits right after
    // it in `if`/`while`/`for` (compiler.zig's `compileIf`/`compileWhile`/
    // `compileFor`) — one dispatch instead of two on every branch taken and
    // every loop iteration. Unlike JUMP_IF_FALSE, this ALWAYS pops the
    // condition, on both the taken and fall-through paths, so it's only a
    // correct substitute where the condition's value is discarded either
    // way — NOT for `and`/`or` (compileLogicAnd/compileLogicOr), which need
    // the condition's own value to survive on the stack as the short-circuit
    // result when the jump IS taken.
    jump_if_false_pop,

    // Error handling (ISA.bnf section 14). PUSH_HANDLER's operand is the
    // offset of the catch block's first instruction in the CURRENT chunk;
    // everything else needed to resume there (the value-stack depth, base
    // pointer, frame count and return width) is recorded from the live
    // machine state instead, since none of it is known at compile time —
    // the same instruction can be reached with any number of frames under
    // it. POP_HANDLER takes no operand: discarding the innermost handler is
    // all "the guarded block finished without failing" has to mean. THROW
    // (see below, alongside EXIT) is the other way into this machinery — an
    // internal RuntimeError isn't the only thing that can trigger a handler
    // unwind now.
    push_handler,
    pop_handler,

    call,
    // Calls through a `Value.function` popped off the stack rather than a
    // compile-time function-table index (GRAMMAR.bnf design note 3ad) — a
    // named-function-value callback, never a closure. The operand is the
    // number of arguments pushed, checked against the callee's arity, since
    // the callee is only known at runtime. Otherwise identical
    // to CALL (same frame setup, same arity/return_width sourced from
    // `Program.functions[index]`, ISA.bnf section 6).
    call_value,
    ret,

    print,

    // The bare `args` keyword (ISA.bnf section 9's addendum). No operand:
    // the program's own argv lives on the Host passed to `Vm.run`, not the
    // chunk, since it varies per run rather than being fixed at compile
    // time the way a `stdin`/`stdout`/`stderr` PUSH_CONST is.
    push_args,

    // Byte-stream I/O (ISA.bnf section 9). All three take zero operands:
    // the stream they act on is an ordinary `Value` on the stack, pushed by
    // whatever expression named it, so the same instruction serves a
    // standard stream and an opened file alike (GRAMMAR.bnf design note
    // 3l). READ and WRITE_BYTES likewise find their buffer as an ARRAY_REF
    // already on the stack — the compiler reuses MAKE_ARRAY_REF (fixed
    // array) or LOAD_LOCAL (generic array) to put it there, exactly as a
    // generic call argument is passed.
    read,
    write,
    write_bytes,

    // Files (ISA.bnf section 10). OPEN's operand is the `ast.OpenMode` it
    // was written with — the one part of a file that IS fixed at compile
    // time, since the mode is a bare keyword. CLOSE needs no operand: like
    // the three above, it acts on whatever stream is on the stack.
    open,
    close,

    // Maps, lists, and the heap (ISA.bnf section 11). MAKE_LIST/MAKE_MAP's
    // operand is an element/pair count — the compiler already knows exactly
    // how many values it just pushed for the literal/no-initializer case.
    // INDEX_GET/INDEX_SET/INDEX_SLICE take no operand: unlike LOAD_INDEX/
    // STORE_INDEX, the container they act on is an ordinary popped `Value`
    // (so that indexing can chain — `doc["a"]["b"]` — off any expression,
    // not just a bare local), not a compile-time-known slot. LIST_PUSH/
    // MAP_HAS/DELETE_VALUE/MAP_KEYS/LEN_VALUE likewise take their operand(s)
    // as ordinary popped expression results.
    make_list,
    make_map,
    index_get,
    index_set,
    // `s[a..b]` (ISA.bnf section 11's Strings addendum) — read-only, string
    // only; there is no INDEX_SLICE_SET.
    index_slice,
    list_push,
    map_has,
    // What `delete(container, key_or_index)` compiles to; dispatches on the
    // container's runtime type same as LEN_VALUE does — map or list, else
    // TypeMismatch.
    delete_value,
    map_keys,
    len_value,

    // JSON (ISA.bnf section 12).
    json_parse,
    json_stringify,

    // Numeric parsing (ISA.bnf section 13, GRAMMAR.bnf design note 3r). No
    // operand: like JSON_STRINGIFY, the string to parse is an ordinary
    // popped `Value`, not a compile-time constant.
    parse_int,
    parse_float,

    // Character conversion (ISA.bnf section 21, GRAMMAR.bnf design note
    // 3ab). No operand: like PARSE_INT/PARSE_FLOAT, the value to convert
    // is an ordinary popped `Value`, not a compile-time constant. CHR is
    // ORD's inverse (int 0..255 -> length-1 string).
    ord,
    chr,

    // String join (ISA.bnf section 22, GRAMMAR.bnf design note 3ac). No
    // operand: both the list and the separator are ordinary popped
    // `Value`s, not compile-time constants — same shape as MAP_HAS/
    // DELETE_VALUE's two-operand pop.
    join,

    // String interpolation (ISA.bnf section 23, GRAMMAR.bnf design note
    // 3ae). TO_STRING has no operand: the value to render is an ordinary
    // popped `Value`, not a compile-time constant. INTERP_CONCAT's operand
    // is a piece count — like MAKE_LIST/MAKE_MAP, the compiler already
    // knows exactly how many values it just pushed (one per literal-text/
    // `${...}` part of the original string literal).
    to_string,
    interp_concat,

    // Environment variables (ISA.bnf section 15, GRAMMAR.bnf design note
    // 3v). No operand, for the same reason PUSH_ARGS has none: the
    // environment lives on the Host passed to `Vm.run`, not in the chunk.
    // The NAME to look up is an ordinary popped `Value`, so it can be
    // computed rather than written out as a literal.
    get_env,
    has_env,

    // Directory and filesystem metadata (ISA.bnf section 16, GRAMMAR.bnf
    // design note 3w). No operand for any of the five: like OPEN, the path
    // (and, for RENAME, the destination) is an ordinary popped `Value`, not
    // a compile-time constant — the one difference from OPEN is that none
    // of these five has a compile-time-fixed "mode" to encode either.
    path_exists,
    list_dir,
    path_remove,
    path_rename,
    path_mkdir,

    // Subprocess execution (ISA.bnf section 17, GRAMMAR.bnf design note
    // 3x). No operand: like PATH_RENAME, both the command and its argument
    // list are ordinary popped `Value`s, not compile-time constants.
    exec,

    // TCP sockets (ISA.bnf section 24, GRAMMAR.bnf design note 3ah). No
    // operand: every argument is a popped `Value`, with the compiler pushing
    // a default for each one the source omits.
    listen,
    accept,
    connect,

    // Time and randomness (ISA.bnf section 18, GRAMMAR.bnf design note 3y).
    // No operand for any of the three: like GET_ENV, the wall clock and the
    // RNG both live on the Host passed to `Vm.run`, not the chunk. RANDOM_RANGE
    // finds its `start`/`end` as ordinary popped `Value`s, exactly like
    // PATH_RENAME's two operands.
    now,
    random_float,
    random_range,

    // `exit <expr>` (ISA.bnf's addendum to section 3). No operand: the
    // requested code is an ordinary popped `Value`, exactly like every
    // other opcode that acts on an expression result rather than a
    // compile-time constant.
    exit,

    // `throw <expr>` (GRAMMAR.bnf design note 3u, ISA.bnf section 14). No
    // operand: pops an already-fully-formed `Error` struct `Value` off the
    // stack (compiled the same way any other expression is — a struct
    // literal compiles through MAKE_STRUCT like any other) and either
    // unwinds to the innermost handler with it, or, with no handler live,
    // hands it to `Vm.run`'s caller the same way an uncaught internal error
    // is. Unlike an internal error, no `Vm.errorValue` call is needed — the
    // value is already exactly what a handler expects to bind.
    throw,

    // Records (ISA.bnf section 19, GRAMMAR.bnf design note 3z). MAKE_STRUCT's
    // operand is an index into `Program.struct_types` — the field COUNT
    // isn't a separate operand since it's already
    // `struct_types[idx].field_names.len` (mirrors CALL's single
    // func-index operand, which likewise doesn't separately encode arity).
    // FIELD_GET/FIELD_SET's operand is a field's compile-time-resolved
    // ordinal within whatever struct type the popped value turns out to
    // be — the compiler has already verified that field exists there, so
    // unlike INDEX_GET/INDEX_SET there is no runtime name lookup and no way
    // for either to fail.
    make_struct,
    field_get,
    field_set,

    halt,
};

/// Every instruction is this same fixed shape regardless of opcode (ISA.bnf
/// section 1a) — opcodes that don't need an operand simply leave it zero.
pub const Instruction = struct {
    op: OpCode,
    operand: u32 = 0,
};

/// LOAD_INDEX/STORE_INDEX need two compile-time constants — an array's
/// base slot and its declared length (for the runtime bounds check) — but
/// Instruction has room for exactly one u32 operand (ISA.bnf section 1a).
/// Packing both into that one operand (16 bits each) keeps the "one
/// operand per instruction" shape intact rather than special-casing these
/// two opcodes; 16 bits is far more headroom than `stack_max` (vm.zig)
/// ever allows a real slot or array length to reach.
pub fn packIndexOperand(slot: u32, length: u32) u32 {
    std.debug.assert(slot <= 0xFFFF and length <= 0xFFFF);
    return (length << 16) | slot;
}

/// FIELD_GET/FIELD_SET's operand: the struct type expected, and which field.
pub fn packFieldOperand(type_index: u32, field_index: u32) u32 {
    std.debug.assert(type_index <= 0xFFFF and field_index <= 0xFFFF);
    return (type_index << 16) | field_index;
}

pub const FieldOperand = struct { type_index: u32, field_index: u32 };

pub fn unpackFieldOperand(operand: u32) FieldOperand {
    return .{ .type_index = operand >> 16, .field_index = operand & 0xFFFF };
}

pub const IndexOperand = struct { slot: u32, length: u32 };

pub fn unpackIndexOperand(operand: u32) IndexOperand {
    return .{ .slot = operand & 0xFFFF, .length = operand >> 16 };
}

/// A compiled program: its instructions plus the pool of constants they
/// reference by index (PUSH_CONST's operand). Any heap-object constant
/// (a string literal, a map-literal key — see `Value.newString`) is owned
/// by its pool entry: that's one permanent reference, incref'd by PUSH_CONST
/// on every push and released only by `deinit`, below.
pub const Chunk = struct {
    code: std.ArrayList(Instruction) = .empty,
    constants: std.ArrayList(Value) = .empty,
    /// One entry per `code` instruction, in lockstep — the source line it was
    /// compiled from. Used to prefix an uncaught runtime error with `at line
    /// N`, the same way a compile error already is (main.zig). Populated by
    /// `emit`/`emitWithOperand` from `current_line`, below; a `Chunk` built
    /// by hand (as most of this file's and vm.zig's own tests do, never
    /// touching `current_line`) simply leaves every entry at 0, which
    /// `Vm.run` treats as "no line info available" rather than a real line.
    lines: std.ArrayList(u32) = .empty,
    /// The line to stamp onto the NEXT instruction `emit`/`emitWithOperand`
    /// appends. The compiler sets this to the current statement's line
    /// (`Compiler.compileStmt`) before compiling it, mirroring
    /// `Compiler.current_line` itself; nothing here advances it on its own.
    current_line: u32 = 0,

    pub fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        for (self.constants.items) |v| v.decref(allocator);
        self.code.deinit(allocator);
        self.constants.deinit(allocator);
        self.lines.deinit(allocator);
    }

    pub fn emit(self: *Chunk, allocator: std.mem.Allocator, op: OpCode) !usize {
        return self.emitWithOperand(allocator, op, 0);
    }

    /// Returns the index of the emitted instruction, so callers can later
    /// `patchOperand` it (used for backpatching forward jumps).
    pub fn emitWithOperand(self: *Chunk, allocator: std.mem.Allocator, op: OpCode, operand: u32) !usize {
        const index = self.code.items.len;
        try self.code.append(allocator, .{ .op = op, .operand = operand });
        try self.lines.append(allocator, self.current_line);
        return index;
    }

    /// The source line the instruction at `ip` was compiled from, or `null`
    /// if none is recorded (an out-of-range `ip`, or a hand-built `Chunk`
    /// that never set `current_line`). `Vm.run` calls this with the index of
    /// the instruction that just failed to turn an uncaught runtime error
    /// into a "line N" diagnostic.
    pub fn lineAt(self: *const Chunk, ip: usize) ?u32 {
        if (ip >= self.lines.items.len) return null;
        const line = self.lines.items[ip];
        return if (line == 0) null else line;
    }

    /// Returns `value`'s pool index, for use as a PUSH_CONST operand — an
    /// existing entry if `value` is already pooled (`constantEql`), or a
    /// freshly appended one otherwise. Every `addConstant` call site builds
    /// `value` fresh right before calling (never passes a value borrowed
    /// from anywhere else), so interning is safe: a repeated string literal
    /// (the same map key spelled out in every loop iteration's source, the
    /// same `""` `Compiler.defaultValue` default for every uninitialized
    /// `string` local) shares one pool slot and one heap allocation instead
    /// of growing the pool — and, for a heap-object `value`, one PUSH_CONST
    /// still incref's it on every push and `deinit` still releases it
    /// exactly once, same as any other pool entry (this file's doc comment).
    ///
    /// Takes ownership of `value` either way: kept as the new pool entry on
    /// a miss, or `decref`'d immediately on a hit (a no-op unless it's a
    /// heap object — the caller's now-redundant fresh allocation).
    pub fn addConstant(self: *Chunk, allocator: std.mem.Allocator, value: Value) !u32 {
        for (self.constants.items, 0..) |existing, i| {
            if (constantEql(existing, value)) {
                value.decref(allocator);
                return @intCast(i);
            }
        }
        const index = self.constants.items.len;
        try self.constants.append(allocator, value);
        return @intCast(index);
    }

    pub fn patchOperand(self: *Chunk, index: usize, operand: u32) void {
        self.code.items[index].operand = operand;
    }

    /// Whether `a` and `b` are the same constant-pool ENTRY — stricter than
    /// `value.zig`'s own `Value.eql`, which is Butter's `==` operator and
    /// deliberately crosses `int`/`float` (`1 == 1.0`). Pool entries must
    /// never do that: a PUSH_CONST compiled for a declared-`int` expression
    /// could otherwise get interned onto a pooled `float`, and every opcode
    /// downstream that switches on a `Value`'s own tag (ADD's int-vs-float
    /// path, FIELD_GET's record check, ...) would see the wrong one. Every
    /// other field compares exactly as `Value.eql` already does. Only
    /// `.object{.string}` is considered among object payloads — a list/map/
    /// struct is never itself built via `addConstant` (those come from
    /// MAKE_LIST/MAKE_MAP/MAKE_STRUCT at runtime; only a map-literal KEY,
    /// itself a string, reaches the constant pool) — so `.list`/`.map`/
    /// `.record` simply never match, which is also the correct answer for
    /// them (list/map/record equality is pointer identity, and two
    /// separately-built ones are never the same object to begin with).
    fn constantEql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .int => |v| v == b.int,
            .float => |v| v == b.float,
            .boolean => |v| v == b.boolean,
            .array_ref => |v| v.base == b.array_ref.base and v.len == b.array_ref.len,
            .stream => |v| std.meta.eql(v, b.stream),
            .null_value => true,
            .enum_value => |v| v.type_index == b.enum_value.type_index and v.variant == b.enum_value.variant,
            .function => |v| v.index == b.function.index,
            .object => |v| switch (v.payload) {
                .string => |s| b.object.payload == .string and std.mem.eql(u8, s, b.object.payload.string),
                .list, .map, .record => false,
            },
        };
    }

    /// Human-readable listing, one instruction per line, primarily for
    /// debugging and for making test assertions readable at a glance.
    pub fn disassemble(self: *const Chunk, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.code.items, 0..) |instr, i| {
            try writer.print("{d:0>4} {s}", .{ i, @tagName(instr.op) });
            switch (instr.op) {
                .push_const => {
                    try writer.print(" #{d} (", .{instr.operand});
                    try self.constants.items[instr.operand].print(writer);
                    try writer.writeAll(")\n");
                },
                .load_local, .store_local, .inc_local, .load_index_ref, .store_index_ref, .load_ref_len => try writer.print(" slot={d}\n", .{instr.operand}),
                .load_index, .store_index, .make_array_ref => {
                    const idx = unpackIndexOperand(instr.operand);
                    try writer.print(" slot={d} len={d}\n", .{ idx.slot, idx.length });
                },
                .jump, .jump_if_false, .jump_if_false_pop, .push_handler => try writer.print(" -> {d}\n", .{instr.operand}),
                .call, .call_value, .make_list, .make_map, .make_struct => try writer.print(" #{d}\n", .{instr.operand}),
                .field_get, .field_set => {
                    const field = unpackFieldOperand(instr.operand);
                    try writer.print(" type=#{d} field=#{d}\n", .{ field.type_index, field.field_index });
                },
                .open => {
                    const mode: value_mod.OpenMode = @enumFromInt(instr.operand);
                    try writer.print(" {s}\n", .{mode.name()});
                },
                else => try writer.writeAll("\n"),
            }
        }
    }
};

/// One compiled function: its own self-contained `Chunk` (own instructions,
/// own constant pool — no access to any other function's or the top
/// level's, since Butter functions are not closures) plus the metadata the
/// VM needs to call it (see ISA.bnf section 6). `arity` is how many stack
/// slots CALL expects its arguments to occupy in total — not the parameter
/// count, since an array-typed parameter occupies `array_len` slots rather
/// than one — which also determines the callee's frame base pointer
/// (`sp - arity`) at call time. `return_width` is likewise how many slots
/// RET copies back to the caller (1 for a scalar return, `array_len` for an
/// array return).
pub const Function = struct {
    name: []const u8,
    arity: u32,
    return_width: u32 = 1,
    chunk: Chunk,

    pub fn deinit(self: *Function, allocator: std.mem.Allocator) void {
        self.chunk.deinit(allocator);
    }
};

/// One declared struct type's shape (ISA.bnf section 19) — `type_name`/
/// `field_names` are what every `.record` instance of this type shares (see
/// `value.Object.Payload.record`'s doc comment); `field_names.len` is also
/// MAKE_STRUCT's implicit field count for this type, the same way a
/// `Function`'s own `arity` is never re-encoded in CALL's operand.
pub const StructType = struct {
    type_name: []const u8,
    field_names: []const []const u8,
};

/// A fully compiled program: the top-level "main" chunk (executed as an
/// implicit frame 0), every function declared in it (indexed by the operand
/// CALL instructions use to name their target), and every struct type
/// declared in it (indexed by the operand MAKE_STRUCT instructions use).
pub const Program = struct {
    main: Chunk = .{},
    functions: []Function = &.{},
    struct_types: []const StructType = &.{},

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        self.main.deinit(allocator);
        for (self.functions) |*f| f.deinit(allocator);
        allocator.free(self.functions);
        // `type_name`/each entry of `field_names` are borrowed straight from
        // source text (ast.zig's usual convention), never owned here — only
        // the `field_names` slice itself (this table's own allocation) and
        // the `struct_types` slice are freed.
        for (self.struct_types) |st| allocator.free(st.field_names);
        allocator.free(self.struct_types);
    }

    /// Disassembles the main chunk followed by every function's chunk,
    /// each under a header naming it.
    pub fn disassemble(self: *const Program, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("== main ==\n");
        try self.main.disassemble(writer);
        for (self.functions) |*f| {
            try writer.print("== {s} ==\n", .{f.name});
            try f.chunk.disassemble(writer);
        }
    }
};

test "emit records instructions in order and returns their index" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const first = try chunk.emit(allocator, .push_true);
    const second = try chunk.emit(allocator, .pop);

    try std.testing.expectEqual(@as(usize, 0), first);
    try std.testing.expectEqual(@as(usize, 1), second);
    try std.testing.expectEqual(OpCode.push_true, chunk.code.items[0].op);
    try std.testing.expectEqual(OpCode.pop, chunk.code.items[1].op);
}

test "patchOperand rewrites a previously emitted jump target" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const jump = try chunk.emitWithOperand(allocator, .jump, 0);
    _ = try chunk.emit(allocator, .halt);
    chunk.patchOperand(jump, @intCast(chunk.code.items.len));

    try std.testing.expectEqual(@as(u32, 2), chunk.code.items[jump].operand);
}

test "addConstant returns sequential pool indices" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const a = try chunk.addConstant(allocator, .{ .int = 1 });
    const b = try chunk.addConstant(allocator, .{ .int = 2 });

    try std.testing.expectEqual(@as(u32, 0), a);
    try std.testing.expectEqual(@as(u32, 1), b);
}

test "addConstant interns a repeated scalar into the same pool entry" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const a = try chunk.addConstant(allocator, .{ .int = 7 });
    const b = try chunk.addConstant(allocator, .{ .int = 7 });

    try std.testing.expectEqual(a, b);
    try std.testing.expectEqual(@as(usize, 1), chunk.constants.items.len);
}

test "addConstant never interns an int onto an equal-valued float, or vice versa" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const int_idx = try chunk.addConstant(allocator, .{ .int = 1 });
    const float_idx = try chunk.addConstant(allocator, .{ .float = 1.0 });

    try std.testing.expect(int_idx != float_idx);
    try std.testing.expectEqual(@as(usize, 2), chunk.constants.items.len);
}

test "addConstant interns a repeated string literal, freeing the redundant allocation" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    // Two SEPARATELY allocated strings with the same content, exactly as
    // `Compiler.compileLiteral` builds one fresh per occurrence of the same
    // source literal — proves interning compares by content, not identity,
    // and that the second (redundant) allocation is freed rather than
    // leaked or double-freed (`std.testing.allocator` catches either).
    const a = try chunk.addConstant(allocator, try Value.newString(allocator, "hello"));
    const b = try chunk.addConstant(allocator, try Value.newString(allocator, "hello"));

    try std.testing.expectEqual(a, b);
    try std.testing.expectEqual(@as(usize, 1), chunk.constants.items.len);
    try std.testing.expectEqualStrings("hello", chunk.constants.items[0].asStringBytes().?);
}

test "addConstant does not intern distinct strings" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const a = try chunk.addConstant(allocator, try Value.newString(allocator, "foo"));
    const b = try chunk.addConstant(allocator, try Value.newString(allocator, "bar"));

    try std.testing.expect(a != b);
    try std.testing.expectEqual(@as(usize, 2), chunk.constants.items.len);
}

test "disassemble renders operands appropriately for each instruction shape" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const idx = try chunk.addConstant(allocator, .{ .int = 7 });
    _ = try chunk.emitWithOperand(allocator, .push_const, idx);
    _ = try chunk.emitWithOperand(allocator, .load_local, 2);
    _ = try chunk.emitWithOperand(allocator, .jump, 0);
    _ = try chunk.emit(allocator, .add);

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 push_const #0 (7)\n0001 load_local slot=2\n0002 jump -> 0\n0003 add\n",
        writer.buffered(),
    );
}

test "disassemble renders call and ret" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .call, 3);
    _ = try chunk.emit(allocator, .ret);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 call #3\n0001 ret\n", writer.buffered());
}

test "disassemble renders call_value with its argument count" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .load_local, 0);
    _ = try chunk.emitWithOperand(allocator, .call_value, 1);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 load_local slot=0\n0001 call_value #1\n", writer.buffered());
}

test "packIndexOperand/unpackIndexOperand round-trip slot and length" {
    const packed_operand = packIndexOperand(5, 10);
    const unpacked = unpackIndexOperand(packed_operand);
    try std.testing.expectEqual(@as(u32, 5), unpacked.slot);
    try std.testing.expectEqual(@as(u32, 10), unpacked.length);
}

test "disassemble renders load_index and store_index" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .load_index, packIndexOperand(2, 5));
    _ = try chunk.emitWithOperand(allocator, .store_index, packIndexOperand(2, 5));

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 load_index slot=2 len=5\n0001 store_index slot=2 len=5\n",
        writer.buffered(),
    );
}

test "the I/O instructions carry no operand — their stream comes off the stack" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .read);
    _ = try chunk.emit(allocator, .write);
    _ = try chunk.emit(allocator, .write_bytes);
    _ = try chunk.emit(allocator, .close);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 read\n0001 write\n0002 write_bytes\n0003 close\n",
        writer.buffered(),
    );
}

test "disassemble names the mode an open was written with" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .open, @intFromEnum(value_mod.OpenMode.read));
    _ = try chunk.emitWithOperand(allocator, .open, @intFromEnum(value_mod.OpenMode.write));
    _ = try chunk.emitWithOperand(allocator, .open, @intFromEnum(value_mod.OpenMode.append));

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 open read\n0001 open write\n0002 open append\n",
        writer.buffered(),
    );
}

test "a stream constant renders as the stream it names" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    const idx = try chunk.addConstant(allocator, .{ .stream = .ofStandard(.stdout) });
    _ = try chunk.emitWithOperand(allocator, .push_const, idx);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 push_const #0 (<stdout>)\n", writer.buffered());
}

test "disassemble renders make_list and make_map with their element/pair count" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .make_list, 3);
    _ = try chunk.emitWithOperand(allocator, .make_map, 2);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 make_list #3\n0001 make_map #2\n",
        writer.buffered(),
    );
}

test "disassemble renders make_struct, field_get, and field_set with their operand" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emitWithOperand(allocator, .make_struct, 0);
    _ = try chunk.emitWithOperand(allocator, .field_get, packFieldOperand(2, 1));
    _ = try chunk.emitWithOperand(allocator, .field_set, packFieldOperand(2, 1));

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 make_struct #0\n0001 field_get type=#2 field=#1\n0002 field_set type=#2 field=#1\n",
        writer.buffered(),
    );
}

test "Program.deinit frees the struct_types table (field_names slice and the table itself)" {
    const allocator = std.testing.allocator;
    var program: Program = .{};
    _ = try program.main.emit(allocator, .halt);

    var struct_types: std.ArrayList(StructType) = .empty;
    const field_names = try allocator.alloc([]const u8, 2);
    field_names[0] = "x";
    field_names[1] = "y";
    try struct_types.append(allocator, .{ .type_name = "Point", .field_names = field_names });
    program.struct_types = try struct_types.toOwnedSlice(allocator);

    program.deinit(allocator); // must not leak (checked by std.testing.allocator)
}

test "disassemble renders the operand-less map/list/json instructions" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .index_get);
    _ = try chunk.emit(allocator, .index_set);
    _ = try chunk.emit(allocator, .list_push);
    _ = try chunk.emit(allocator, .map_has);
    _ = try chunk.emit(allocator, .delete_value);
    _ = try chunk.emit(allocator, .map_keys);
    _ = try chunk.emit(allocator, .len_value);
    _ = try chunk.emit(allocator, .json_parse);

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "0000 index_get\n0001 index_set\n0002 list_push\n0003 map_has\n" ++
            "0004 delete_value\n0005 map_keys\n0006 len_value\n0007 json_parse\n",
        writer.buffered(),
    );
}

test "disassemble renders parse_int and parse_float" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .parse_int);
    _ = try chunk.emit(allocator, .parse_float);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 parse_int\n0001 parse_float\n", writer.buffered());
}

test "disassemble renders ord" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .ord);

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 ord\n", writer.buffered());
}

test "disassemble renders chr" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .chr);

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 chr\n", writer.buffered());
}

test "disassemble renders join" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .join);

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 join\n", writer.buffered());
}

test "disassemble renders get_env and has_env" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .get_env);
    _ = try chunk.emit(allocator, .has_env);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 get_env\n0001 has_env\n", writer.buffered());
}

test "disassemble renders path_exists, list_dir, path_remove, path_rename, and path_mkdir" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .path_exists);
    _ = try chunk.emit(allocator, .list_dir);
    _ = try chunk.emit(allocator, .path_remove);
    _ = try chunk.emit(allocator, .path_rename);
    _ = try chunk.emit(allocator, .path_mkdir);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 path_exists\n0001 list_dir\n0002 path_remove\n0003 path_rename\n0004 path_mkdir\n", writer.buffered());
}

test "disassemble renders exec" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .exec);

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 exec\n", writer.buffered());
}

test "disassemble renders now, random_float, and random_range" {
    const allocator = std.testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(allocator);

    _ = try chunk.emit(allocator, .now);
    _ = try chunk.emit(allocator, .random_float);
    _ = try chunk.emit(allocator, .random_range);

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try chunk.disassemble(&writer);

    try std.testing.expectEqualStrings("0000 now\n0001 random_float\n0002 random_range\n", writer.buffered());
}

test "Program.deinit frees the main chunk and every function's chunk" {
    const allocator = std.testing.allocator;
    var program: Program = .{};
    _ = try program.main.emit(allocator, .halt);

    var functions: std.ArrayList(Function) = .empty;
    var fn_chunk: Chunk = .{};
    _ = try fn_chunk.emit(allocator, .ret);
    try functions.append(allocator, .{ .name = "f", .arity = 0, .chunk = fn_chunk });
    program.functions = try functions.toOwnedSlice(allocator);

    program.deinit(allocator); // must not leak (checked by std.testing.allocator)
}

test "Program.disassemble includes a header per function" {
    const allocator = std.testing.allocator;
    var program: Program = .{};
    defer program.deinit(allocator);
    _ = try program.main.emitWithOperand(allocator, .call, 0);
    _ = try program.main.emit(allocator, .halt);

    var functions: std.ArrayList(Function) = .empty;
    var fn_chunk: Chunk = .{};
    _ = try fn_chunk.emit(allocator, .ret);
    try functions.append(allocator, .{ .name = "square", .arity = 1, .chunk = fn_chunk });
    program.functions = try functions.toOwnedSlice(allocator);

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try program.disassemble(&writer);

    try std.testing.expectEqualStrings(
        "== main ==\n0000 call #0\n0001 halt\n== square ==\n0000 ret\n",
        writer.buffered(),
    );
}
