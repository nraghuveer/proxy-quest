---
id: primers/p5
title: "comptime & generics"
slug: comptime
estimated_time: "22 min"
concepts:
  - comptime parameters
  - functions returning type
  - anytype
  - "@typeInfo and type builtins"
  - inline for / inline else
  - "@compileError"
used_in_stages:
  - 01-xray/01
  - 01-xray/03
  - 01-xray/05
  - 01-xray/06
  - 01-xray/08
---

# comptime & generics

Zig has no generics syntax, no macros, no templates, and no trait system. It has one
idea: **the compiler can run ordinary Zig code**, and at compile time **types are values**.
Generics, reflection, code generation, and good API errors all follow from that.

You will lean on this a lot in Project 1. Your `prep*` helpers in `ops.zig` fill a
64-byte `io_uring_sqe`, an `extern struct` the compiler knows down to the bit. Stage 08's
X-ray turns opcodes into names with `std.enums.tagName`, which is a few lines of
`@typeInfo`. And `std.Io.async` (see the std.Io primer) is a generic function that
type-erases itself into a vtable call. This primer gives you the tools to read all of
that and to write your own.

## TL;DR

- A `comptime` parameter must be known at compile time. A function whose parameters are
  types or comptime values and that **returns `type`** is a generic: `Ring(u64, 256)` is
  a brand-new struct type, memoised per argument set.
- `anytype` is "infer the type at each call site". Inspect it with `@TypeOf` and
  `@typeInfo`, and reject bad types early with `@compileError`.
- `@typeInfo(T)` turns a type into data you can loop over at compile time (fields, enum
  tags, function params). In 0.16 the old catch-all `@Type` is **gone**. Build types
  with `@Struct`, `@Enum`, `@Union`, `@Int`, `@Pointer`, `@Fn`, `@Tuple`, `@EnumLiteral`.
- `inline for` unrolls a loop over comptime-known items. `inline else` stamps out one
  switch prong per tag, with the tag comptime-known inside. Together they are the bridge
  from a runtime value to comptime code.
- Every distinct instantiation is more machine code and more compile time. Keep the
  generic shell thin and push the bulk into non-generic functions.

## Comptime parameters, and functions that return types

Start with the shape you will see everywhere in std:

```zig
// examples/p5_comptime_test.zig (excerpt)
pub fn Ring(comptime T: type, comptime capacity: u32) type {
    if (capacity == 0 or !std.math.isPowerOfTwo(capacity))
        @compileError(std.fmt.comptimePrint(
            "Ring capacity must be a power of two, got {d} (try {d})",
            .{ capacity, std.math.ceilPowerOfTwoAssert(u32, @max(capacity, 1)) },
        ));
    return struct {
        const Self = @This();
        pub const mask = capacity - 1; // comptime-known: folds into an AND

        items: [capacity]T = undefined,
        head: u32 = 0, // free-running: never wrapped by hand
        tail: u32 = 0,

        pub fn len(self: *const Self) u32 {
            return self.tail -% self.head;
        }
        pub fn push(self: *Self, item: T) error{Full}!void {
            if (self.len() == capacity) return error.Full;
            self.items[self.tail & mask] = item;
            self.tail +%= 1;
        }
        pub fn pop(self: *Self) ?T {
            if (self.len() == 0) return null;
            defer self.head +%= 1;
            return self.items[self.head & mask];
        }
    };
}
```

Read it as a function that runs inside the compiler:

1. The body runs **at compile time**, once per distinct `(T, capacity)`.
2. The `if` at the top is ordinary code. Since `capacity` is comptime-known, the check
   costs nothing at runtime, and a bad value becomes a compile error.
3. `return struct { ... }` returns an *anonymous struct type*. `T` and `capacity` are
   captured into it: `[capacity]T` is an array type, and `mask` is a constant.
4. `@This()` names "the struct I am inside", since the struct has no name of its own.

Free-running `u32` indices that are masked on use are exactly how the io_uring SQ and CQ
work (stage 03). This toy `Ring` is a userspace cousin of the rings you will map.

```zig
// examples/p5_comptime_test.zig (excerpt)
test "Ring(T, N) is a brand-new type per (T, N)" {
    var r: Ring(u64, 4) = .{};
    for (0..4) |i| try r.push(i);
    try testing.expectError(error.Full, r.push(99));
    try testing.expectEqual(@as(?u64, 0), r.pop());
    try r.push(4); // wraps around the array, indices keep counting
    try testing.expectEqual(@as(u32, 4), r.len());

    // Same arguments, same type (memoised). Different arguments, different type.
    try testing.expect(Ring(u64, 4) == Ring(u64, 4));
    try testing.expect(Ring(u64, 4) != Ring(u64, 8));
    try testing.expectEqual(@as(u32, 7), Ring(u8, 8).mask);
}
```

> [!INSIGHT]
> `Ring(u64, 4) == Ring(u64, 4)` is true because comptime calls are **memoised**: the
> same arguments give back the *same* type, not a structurally equal copy. That is why
> `std.ArrayList(u8)` written in two different files is one type, and why you can
> compare types with `==`.

Comptime parameters are not limited to `type`. Any value works, including slices of
values, as long as it is known at compile time. Here is a histogram whose bucket bounds
are part of its type and are validated by the compiler:

```zig
// examples/p5_comptime_test.zig (excerpt)
pub fn Histogram(comptime bounds: []const u64) type {
    comptime {
        if (bounds.len == 0) @compileError("Histogram needs at least one bound");
        for (bounds[1..], 1..) |b, i| if (b <= bounds[i - 1])
            @compileError(std.fmt.comptimePrint(
                "Histogram bounds must be strictly increasing: bounds[{d}]={d} <= bounds[{d}]={d}",
                .{ i, b, i - 1, bounds[i - 1] },
            ));
    }
    return struct {
        const Self = @This();
        /// one bucket per bound, plus an overflow bucket
        counts: [bounds.len + 1]u64 = @splat(0),

        pub fn record(self: *Self, v: u64) void {
            // `inline for` unrolls: each comparison is against a constant.
            inline for (bounds, 0..) |b, i| {
                if (v <= b) {
                    self.counts[i] += 1;
                    return;
                }
            }
            self.counts[bounds.len] += 1;
        }
    };
}

test "Histogram(bounds)" {
    const LatencyNs = Histogram(&.{ 1_000, 10_000, 100_000 });
    var h: LatencyNs = .{};
    for ([_]u64{ 5, 999, 1_000, 1_001, 50_000, 7_000_000 }) |v| h.record(v);
    try testing.expectEqualSlices(u64, &.{ 3, 1, 1, 1 }, &h.counts);
}
```

(Stage 08's real `Histogram` uses power-of-two buckets and `@clz` instead. See the bits
primer. Same idea, different bucket function.)

## Comptime-known versus runtime-known

Every value in Zig is either **comptime-known** (the compiler has the actual value) or
**runtime-known** (only its type is known). Literals, `const`s initialised from
comptime-known expressions, types, and `comptime` parameters are comptime-known. `var`s
and function parameters that are not `comptime` are runtime-known.

Try passing a runtime value where a comptime one is needed, and you get a precise error:

```zig
// examples/p5_error_runtime_arg.zig (SUPPOSED to fail)
const p5 = @import("p5_comptime_test.zig");

test "runtime capacity" {
    var n: u32 = 8;
    _ = &n;
    const r: p5.Ring(u8, n) = .{};
    _ = r;
}
```

```
p5_error_runtime_arg.zig:8:26: error: unable to resolve comptime value
p5_error_runtime_arg.zig:8:26: note: argument to comptime parameter must be comptime-known
p5_comptime_test.zig:13:31: note: parameter declared comptime here
```

The same function can run either way. The `comptime` keyword in front of an expression
forces compile-time evaluation:

```zig
// examples/p5_comptime_test.zig (excerpt)
fn fib(n: u32) u64 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

test "the same function, at comptime and at runtime" {
    // fib(20) makes ~22k calls; recursion counts against the comptime branch
    // budget (default 1000), so raise it for this one block.
    const at_compile_time = comptime blk: {
        @setEvalBranchQuota(100_000);
        break :blk fib(20); // evaluated by the compiler
    };
    var n: u32 = 20;
    _ = &n; // `n` is a runtime var now
    const at_run_time = fib(n); // evaluated by the CPU
    try testing.expectEqual(at_compile_time, at_run_time);

    // Big comptime loops need budget too.
    const squares = comptime blk: {
        @setEvalBranchQuota(5000);
        var t: [2000]u32 = undefined;
        for (&t, 0..) |*x, i| x.* = @intCast(i * i);
        break :blk t;
    };
    try testing.expectEqual(@as(u32, 1999 * 1999), squares[1999]);
}
```

> [!NOTE]
> Without the `@setEvalBranchQuota`, `comptime fib(20)` fails with
> `error: evaluation exceeded 1000 backwards branches` and the hint
> `use @setEvalBranchQuota() to raise the branch limit from 1000`. The quota exists so
> that an infinite comptime loop becomes an error instead of a hung compiler.

Some types are **comptime-only**: `type`, `comptime_int`, `comptime_float`, the
`std.builtin.Type` structs that `@typeInfo` returns, and any struct containing one of
them. Values of these types cannot exist at runtime. That is why this fails:

```zig
// examples/p5_error_plain_for.zig (SUPPOSED to fail)
const std = @import("std");

test "plain for over fields" {
    const S = struct { a: u8 = 1, b: u16 = 2 };
    const s: S = .{};
    var total: u32 = 0;
    for (std.meta.fields(S)) |f| total += @field(s, f.name); // plain `for`
    _ = &total;
}
```

```
p5_error_plain_for.zig:9:25: error: values of type 'builtin.Type.StructField' must be comptime-known, but index value is runtime-known
.../std/builtin.zig:666:15: note: struct requires comptime because of this field
.../std/builtin.zig:666:15: note: types are not available at runtime
```

A plain `for` produces a runtime loop with a runtime index, and a runtime index cannot
pick out a comptime-only value. The fix is `inline for`, which comes next.

## `inline for` and `inline else`: crossing from runtime to comptime

`inline for` unrolls the loop at compile time. Each iteration is its own copy of the
body, with the loop variable comptime-known. Use it whenever you iterate over types,
fields, or anything else comptime-only.

`inline else` is its sibling for `switch`. It generates one prong per remaining tag of
an enum or tagged union, and inside each prong **the tag is comptime-known**. This is
*the* tool for turning a runtime choice into a call to a comptime-specialised function.

Here is the pattern for typed SQE prep helpers:

```zig
// examples/p5_comptime_test.zig (excerpt)
/// The argument struct for each opcode we support. Anything else is a
/// compile error that names the opcode, instead of a silently wrong SQE.
pub fn Args(comptime op: IORING_OP) type {
    return switch (op) {
        .NOP => struct {},
        .READ => struct { fd: linux.fd_t, buf: []u8, offset: u64 },
        .WRITE => struct { fd: linux.fd_t, buf: []const u8, offset: u64 },
        .FSYNC => struct { fd: linux.fd_t, datasync: bool = false },
        else => @compileError("prep: no typed arguments for IORING_OP." ++ @tagName(op) ++
            " yet; add a case to Args()"),
    };
}

fn prep(sqe: *Sqe, comptime op: IORING_OP, args: Args(op), user_data: u64) void {
    sqe.* = std.mem.zeroes(Sqe);
    sqe.opcode = op;
    sqe.user_data = user_data;
    switch (op) { // `op` is comptime-known, so only one branch is even compiled
        .NOP => {},
        .READ, .WRITE => {
            sqe.fd = args.fd;
            sqe.addr = @intFromPtr(args.buf.ptr);
            sqe.len = @intCast(args.buf.len);
            sqe.off = args.offset;
        },
        .FSYNC => {
            sqe.fd = args.fd;
            sqe.rw_flags = if (args.datasync) linux.IORING_FSYNC_DATASYNC else 0;
        },
        else => comptime unreachable,
    }
}
```

Look at the parameter list: `args: Args(op)`. The *type* of the third parameter depends
on the *value* of the second. Write `prep(&sqe, .READ, .{ .fd = 5, .buf = &buf, .offset = 8192 }, 42)`
and the anonymous struct literal is checked against `Args(.READ)`. Forget `.offset`,
misspell `.fd`, or pass a `[]const u8` where a `[]u8` is needed, and it is a compile
error at the call site.

Now the runtime side. Say you have a list of operations decided at runtime:

```zig
// examples/p5_comptime_test.zig (excerpt)
/// A runtime-chosen operation. Field names match IORING_OP tag names on
/// purpose, so `inline else` can map tag -> opcode with @field.
const Op = union(enum) {
    NOP: Args(.NOP),
    READ: Args(.READ),
    WRITE: Args(.WRITE),
    FSYNC: Args(.FSYNC),
};

fn prepAny(sqe: *Sqe, op: Op, user_data: u64) void {
    switch (op) {
        // One prong is stamped out per tag; inside it, `tag` is comptime-known.
        inline else => |args, tag| prep(sqe, @field(IORING_OP, @tagName(tag)), args, user_data),
    }
}
```

`inline else => |args, tag|` expands to four prongs. In the `.WRITE` prong, `args` has
type `Args(.WRITE)` and `tag` is the comptime value `.WRITE`. `@tagName(tag)` is the
comptime string `"WRITE"`, and `@field(IORING_OP, "WRITE")` is `IORING_OP.WRITE`. So each
prong calls a fully specialised `prep`.

```diagram
 runtime value          inline else expands to              comptime-specialised calls
 ─────────────          ──────────────────────              ──────────────────────────
                        switch (op) {
 op: Op ──────────────▶   .NOP   => |a| prep(sqe, .NOP,   a, ud), ──▶ prep__NOP
 (tag known only          .READ  => |a| prep(sqe, .READ,  a, ud), ──▶ prep__READ
  at runtime)             .WRITE => |a| prep(sqe, .WRITE, a, ud), ──▶ prep__WRITE
                          .FSYNC => |a| prep(sqe, .FSYNC, a, ud), ──▶ prep__FSYNC
                        }
```

> [!INSIGHT]
> In Project 1 you write `prepRead`, `prepRecv` and friends as separate plain
> functions, because the tests call them by name. That is the right call: the field map
> per opcode is the lesson, and a generic dispatcher would hide it. The pattern above is
> what you reach for *later*, when you have twenty opcodes and want the compiler to
> catch "you passed recv args to a send".

## `anytype`: duck typing, checked per call

`anytype` parameters take their type from the argument at each call site. The function
is instantiated once per distinct argument type, just like a function with a `comptime
T: type` parameter.

```zig
// examples/p5_comptime_test.zig (excerpt)
/// Sums every field of a tuple or struct, whatever their integer types.
fn sumFields(x: anytype) u64 {
    const T = @TypeOf(x);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("sumFields expects a struct or tuple, got " ++ @typeName(T));
    var total: u64 = 0;
    inline for (info.@"struct".fields) |f| total += @field(x, f.name);
    return total;
}

/// Anything with a `writeAll(bytes) !void` method will do.
fn greet(sink: anytype, name: []const u8) !void {
    try sink.writeAll("hello, ");
    try sink.writeAll(name);
}

test "anytype" {
    try testing.expectEqual(@as(u64, 6), sumFields(.{ @as(u8, 1), @as(u16, 2), @as(u32, 3) }));
    try testing.expectEqual(@as(u64, 30), sumFields(struct { a: u8 = 10, b: u64 = 20 }{}));

    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try greet(&w, "ring");
    try testing.expectEqualStrings("hello, ring", w.buffered());
}
```

When to use which:

| Use | When |
|---|---|
| `comptime T: type` | The type is the point of the API (`ArrayList(T)`, `alignedAlloc(u8, ...)`) or you need it in the signature. |
| `anytype` | The caller should not have to spell the type (`std.debug.print`'s args tuple, `Allocator.free(memory: anytype)`). |
| A concrete interface (`*std.Io.Writer`, `Allocator`, `Io`) | Many types should share **one** compiled function. This is runtime polymorphism via a vtable. |

> [!INSIGHT]
> Zig 0.15 moved `std.Io.Writer` *away* from `anytype` writers to a concrete struct with
> a vtable and a buffer. Generic writers meant every function that printed was compiled
> once per writer type. A concrete interface compiles once. Keep that trade-off in mind
> when you reach for `anytype`.

## Reflection with `@typeInfo`

`@typeInfo(T)` returns a `std.builtin.Type`, a tagged union with one variant per kind of
type (`.int`, `.@"struct"`, `.@"enum"`, `.pointer`, `.@"fn"`, ...). Each variant carries
the details. Keywords are quoted (`.@"struct"`, `.@"enum"`, `.@"union"`, `.@"fn"`)
because they are keywords.

### An opcode-name table

Stage 08 prints one row per opcode with its name. Here is how to build a 256-entry name
table at compile time from the `IORING_OP` enum, which is a non-exhaustive `enum(u8)`:

```zig
// examples/p5_comptime_test.zig (excerpt)
/// 256 entries, one per possible u8 opcode, filled at compile time.
const op_names: [256][]const u8 = blk: {
    var names: [256][]const u8 = @splat("?");
    for (@typeInfo(IORING_OP).@"enum".fields) |f| names[f.value] = f.name;
    break :blk names;
};

fn opName(op: IORING_OP) []const u8 {
    return op_names[@intFromEnum(op)]; // a runtime array index: no switch, no search
}

test "opcode name table" {
    try testing.expectEqualStrings("READ", opName(.READ));
    try testing.expectEqualStrings("URING_CMD", opName(.URING_CMD));
    try testing.expectEqualStrings("?", opName(@enumFromInt(250))); // non-exhaustive enum
    // std.enums.tagName does the same job, returning null for unnamed values.
    try testing.expectEqual(@as(?[:0]const u8, null), std.enums.tagName(IORING_OP, @enumFromInt(250)));
}
```

Note that this is a plain `for`, not `inline for`. A container-level `const` initialiser
is *already* evaluated at compile time, so the whole block is comptime code, and `f` is
comptime-known in every iteration. The result, a `[256][]const u8` of string pointers,
is runtime-friendly data that ends up in the binary's read-only section.

### A struct printer

```zig
// examples/p5_comptime_test.zig (excerpt)
/// Prints `name=value` for every field of any struct. Enums print their tag.
fn dumpStruct(w: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    try w.print("{s}{{", .{@typeName(T)});
    inline for (@typeInfo(T).@"struct".fields, 0..) |f, i| {
        if (i != 0) try w.writeAll(" ");
        const v = @field(value, f.name);
        switch (@typeInfo(f.type)) {
            .@"enum" => try w.print("{s}={s}", .{ f.name, std.enums.tagName(f.type, v) orelse "?" }),
            .int => try w.print("{s}={d}", .{ f.name, v }),
            else => try w.print("{s}=<{s}>", .{ f.name, @typeName(f.type) }),
        }
    }
    try w.writeAll("}");
}
```

Fed a zeroed SQE with `opcode = .READ, fd = 3, len = 4096, user_data = 0x0702`, it
prints:

```
os.linux.io_uring_sqe.io_uring_sqe{opcode=READ flags=0 ioprio=0 fd=3 off=0 addr=0 len=4096 rw_flags=0 user_data=1794 buf_index=0 personality=0 splice_fd_in=0 addr3=0 resv=0}
```

Here `inline for` is required: `value` is runtime-known, so the loop body has to be
stamped out once per field. Note the `switch (@typeInfo(f.type))`: since `f.type` is
comptime-known, the switch is resolved at compile time and only the matching prong is
compiled for each field. A debug dump like this is a great stage 03 companion: dump the
SQE you just prepared and compare it with `man io_uring_enter`.

### Building types: `@Struct` and friends (new in 0.16)

If you knew `@Type(.{ .@"struct" = ... })` from 0.14, it is gone. In 0.16:

```
error: invalid builtin function: '@Type'
```

Its replacements are dedicated builtins, each with a direct signature: `@Int`, `@Struct`,
`@Union`, `@Enum`, `@Pointer`, `@Fn`, `@Tuple`, and `@EnumLiteral`. (Arrays, optionals and
error sets just use normal syntax: `[n]T`, `?T`, `error{...}`.) Here is a struct with one
counter per enum tag. It is the same trick `std.enums.EnumFieldStruct` uses:

```zig
// examples/p5_comptime_test.zig (excerpt)
/// One `u64` counter per tag of enum `E`, all defaulting to 0.
fn Counters(comptime E: type) type {
    const fields = @typeInfo(E).@"enum".fields;
    var names: [fields.len][]const u8 = undefined;
    for (fields, &names) |f, *n| n.* = f.name;
    const zero: u64 = 0;
    return @Struct(.auto, null, &names, &@splat(u64), &@splat(.{ .default_value_ptr = &zero }));
}

test "@Struct: a struct with one field per enum tag" {
    const Phase = enum { accept, connect, stream, close };
    var c: Counters(Phase) = .{};
    c.connect += 2;
    @field(c, "close") += 1; // field access by comptime-known name
    try testing.expectEqual(@as(u64, 2), c.connect);
    try testing.expectEqual(@as(u64, 0), c.accept);
    try testing.expectEqual(4, @typeInfo(Counters(Phase)).@"struct".fields.len);
}
```

`@Struct(layout, backing_integer, field_names, field_types, field_attributes)` takes
parallel arrays. `@splat` fills an array with copies of one value. The attributes type is
`std.builtin.Type.StructField.Attributes` (`@"comptime"`, `@"align"`,
`default_value_ptr`). The signatures of the others, as used in std:
`@Int(.unsigned, 7)`, `@Enum(TagInt, .exhaustive, names, values)`, and
`@Union(layout, tag_type, names, types, attrs)`.

> [!NOTE]
> `@typeInfo` still exists and is unchanged in spirit. Only the *construction* side
> (`@Type`) was split up.

## `@compileError`: errors that explain themselves

A generic that fails deep inside its body produces a wall of notes pointing at std
internals. A generic that checks its inputs up front, with `@compileError`, produces one
line that tells the user what to do. `examples/p5_compile_errors.zig` deliberately
misuses all three of our generics:

```zig
// examples/p5_compile_errors.zig
// p5_compile_errors.zig: this file is SUPPOSED to fail to compile.
// Run: zig test p5_compile_errors.zig   and read the error messages.
const p5 = @import("p5_comptime_test.zig");

test "bad ring capacity" {
    _ = p5.Ring(u8, 6){};
}

test "unsorted histogram bounds" {
    _ = p5.Histogram(&.{ 10, 100, 50 }){};
}

test "an opcode prep() does not know" {
    _ = p5.Args(.ACCEPT);
}
```

```
p5_comptime_test.zig:15:9: error: Ring capacity must be a power of two, got 6 (try 8)
p5_comptime_test.zig:65:13: error: Histogram bounds must be strictly increasing: bounds[2]=50 <= bounds[1]=100
p5_comptime_test.zig:212:17: error: prep: no typed arguments for IORING_OP.ACCEPT yet; add a case to Args()
```

Tips for writing good ones:

- Use `std.fmt.comptimePrint` to put the *actual* offending values in the message.
- `++` concatenates comptime strings, and `@typeName(T)` and `@tagName(x)` give you names.
- Check at the top of the function, before anything else can fail in a confusing way.
- Each error points at the line of the `@compileError`. The note chain under it
  ("called from here") leads back to the caller's line.

## The costs: code size and compile time

Comptime is not free. It is paid by the compiler and the binary instead of the CPU at
runtime.

- **Every distinct instantiation is a separate copy.** `Ring(u64, 4)` and `Ring(u64, 8)`
  share no code. An `inline else` over a 60-tag enum stamps out 60 prongs. An
  `inline for` over 64 fields is 64 copies of the body. Fine for small bodies, painful
  for large ones.
- **Every `anytype` call site with a new type is a new instantiation**, recursively for
  everything it calls generically.
- **Compile-time evaluation is interpreted.** It is much slower than native code, and it
  is bounded by `@setEvalBranchQuota`. Large tables are fine (stage 08's name lookups,
  CRC tables). Simulating a ring at comptime is not.

The fix, used all over std: **a thin generic shell over a non-generic core.** Look again
at `std.Io.async`:

```zig
// lib/zig/std/Io.zig (0.16.0, body of Io.async, trimmed)
const TypeErased = struct {
    fn start(context: *const anyopaque, result: *anyopaque) void {
        const args_casted: *const Args = @ptrCast(@alignCast(context));
        const result_casted: *Result = @ptrCast(@alignCast(result));
        result_casted.* = @call(.auto, function, args_casted.*);
    }
};
future.any_future = io.vtable.async(io.userdata, @ptrCast(&future.result), .of(Result),
    @ptrCast(&args), .of(Args), TypeErased.start);
```

Only the six-line `start` thunk is generic. The thread pool, the queueing, and the
fibers all live behind `vtable.async` and take bytes plus alignments, so they are
compiled exactly once. `Io.Queue(T)` does the same thing: it is a typed wrapper around
a non-generic `TypeErasedQueue` that moves bytes.

```diagram
   generic, per T (tiny)                  non-generic, compiled once (big)
 ┌──────────────────────────┐            ┌──────────────────────────────────┐
 │ Io.async(f, args)        │  bytes +   │ Threaded.async / Uring.async     │
 │  - compute Result, Args  │ ─────────▶ │  - allocate closure              │
 │  - TypeErased.start thunk│ alignments │  - queue on pool / make a fiber  │
 └──────────────────────────┘ + fn ptr   └──────────────────────────────────┘
```

## Try it

### Exercise 1: a name table for any `enum(u8)`

Generalise `op_names` into `fn nameTable(comptime E: type) [256][]const u8` that works for
any enum whose tag type is `u8`, such as `IORING_OP` or `IOSQE_BIT`, and produces a helpful
`@compileError` for anything else.

### Answer

```zig
// examples/p5_exercises_test.zig (excerpt)
fn nameTable(comptime E: type) [256][]const u8 {
    const info = @typeInfo(E);
    if (info != .@"enum" or info.@"enum".tag_type != u8)
        @compileError("nameTable wants an enum(u8), got " ++ @typeName(E));
    var names: [256][]const u8 = @splat("?");
    for (info.@"enum".fields) |f| names[f.value] = f.name;
    return names;
}

test "exercise 1: nameTable" {
    const ops = comptime nameTable(std.os.linux.IORING_OP);
    try testing.expectEqualStrings("SEND_ZC", ops[@intFromEnum(std.os.linux.IORING_OP.SEND_ZC)]);
    const bits = comptime nameTable(std.os.linux.IOSQE_BIT);
    try testing.expectEqualStrings("IO_LINK", bits[2]);
}
```

The call sites use `comptime nameTable(...)`. Without it, the function would be called at
runtime, which fails because `E: type` and the `@typeInfo` loop need comptime.

### Exercise 2: generated bucket bounds

Typing `&.{ 1_000, 10_000, 100_000, 1_000_000 }` by hand is error-prone. Write
`fn geometric(comptime start: u64, comptime factor: u64, comptime n: usize) [n]u64` and
use it to build a `Histogram`. Reject `factor < 2` at compile time.

### Answer

```zig
// examples/p5_exercises_test.zig (excerpt)
fn geometric(comptime start: u64, comptime factor: u64, comptime n: usize) [n]u64 {
    if (factor < 2) @compileError("factor must be >= 2 or the bounds won't increase");
    var out: [n]u64 = undefined;
    var x = start;
    for (&out) |*b| {
        b.* = x;
        x *= factor;
    }
    return out;
}

test "exercise 2: Histogram over geometric bounds" {
    const bounds = comptime geometric(1_000, 10, 4); // 1us, 10us, 100us, 1ms
    try testing.expectEqualSlices(u64, &.{ 1_000, 10_000, 100_000, 1_000_000 }, &bounds);
    var h: p5.Histogram(&bounds) = .{};
    h.record(5_000);
    h.record(2_000_000);
    try testing.expectEqual(@as(u64, 1), h.counts[1]);
    try testing.expectEqual(@as(u64, 1), h.counts[4]);
}
```

Note the return type `[n]u64`: a comptime parameter can appear in the return type.
`Histogram` still validates the result, so even a buggy `geometric` cannot produce a
silently broken histogram.

## Pitfalls

> [!GOTCHA]
> **Plain `for` over comptime-only data in a runtime function.** Iterating
> `@typeInfo(T).@"struct".fields` with `for` inside a normal function gives
> "values of type 'builtin.Type.StructField' must be comptime-known". Use `inline for`.
> At container level (a `const x = blk: {...}` initialiser) a plain `for` is fine,
> because the whole thing is already comptime.

> [!GOTCHA]
> **`inline else` on a non-exhaustive enum.** `IORING_OP` ends in `_`, so a `switch`
> on it must handle `_` as well. `inline else` cannot stamp out a prong for "every other
> number". Write explicit prongs for the tags you support plus `else`, or switch on your
> own exhaustive union as `prepAny` does.

> [!GOTCHA]
> **Accidental instantiation explosions.** `fn log(x: anytype)` called with 30 different
> struct types compiles 30 copies of `log` and of everything generic it calls. When
> compile times or binary size creep up, look for hot `anytype` paths and type-erase them
> (`*std.Io.Writer`, `[]const u8`, a vtable).

> [!GOTCHA]
> **`@Type` tutorials are out of date.** Most blog posts and Stack Overflow answers
> predate 0.16. Translate `@Type(.{ .int = .{ .signedness = .unsigned, .bits = n } })` to
> `@Int(.unsigned, n)`, and struct and enum construction to `@Struct` and `@Enum` with
> parallel arrays.

> [!GOTCHA]
> **Lazy analysis hides errors.** Zig only analyses functions that are referenced. A
> generic with a type error in its body (as opposed to a syntax error) compiles fine
> until somebody instantiates it. Give every generic
> at least one test that instantiates it, and use `comptime { _ = Foo(u8, 4); }` or
> `std.testing.refAllDecls` for library code.

## Further reading

- Zig language reference (0.16.0), sections **comptime**, **Generic Data Structures**,
  **inline for**, **inline switch prongs**, **@typeInfo**, **@compileError**,
  **@setEvalBranchQuota**, and the per-builtin entries for **@Struct**, **@Enum**,
  **@Int**, **@Union**.
- Source, 0.16.0:
  - `std/builtin.zig`: `Type` and its variants, including `StructField.Attributes`.
  - `std/enums.zig`: `tagName`, `fromInt`, `EnumFieldStruct` (an `@Struct` user),
    `EnumSet`.
  - `std/meta.zig`: `fields`, `FieldEnum`, `ArgsTuple` (what `io.async` uses to type its
    `args`).
  - `std/Io.zig`: `async`, `concurrent`, `Future`, the type-erasure pattern.
  - `std/multi_array_list.zig`: a heavy but readable `@Struct` user.
  - `std/os/linux.zig`: `IORING_OP`, `IOSQE_BIT`. `std/os/linux/io_uring_sqe.zig`: the
    SQE layout your `prep*` helpers fill.
- Loris Cro, *What is Zig's Comptime?* (kristoff.it blog): a gentle conceptual tour.
- `examples/p5_comptime_test.zig`, `examples/p5_exercises_test.zig`: every snippet
  above, runnable. `examples/p5_compile_errors.zig`, `examples/p5_error_runtime_arg.zig`,
  `examples/p5_error_plain_for.zig`: the deliberate compile errors.
