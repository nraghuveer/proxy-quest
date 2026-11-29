---
id: primers/p8
title: "Packed structs & bit tricks"
slug: packed-bits
estimated_time: "18 min"
concepts:
  - packed struct(uN)
  - "@bitCast"
  - user_data encoding
  - "@truncate / @intCast / std.math.cast"
  - "@clz / @ctz / @popCount"
  - flag sets
used_in_stages:
  - 01-xray/01
  - 01-xray/03
  - 01-xray/06
  - 01-xray/07
  - 01-xray/08
---

# Packed structs & bit tricks

io_uring speaks in bits. Every SQE carries a 64-bit `user_data` that comes back untouched
in its CQE, and that is your only way to know *which* operation just finished. Feature
flags (`IORING_FEAT_*`), SQE flags (`IOSQE_*`) and CQE flags (`IORING_CQE_F_*`) are all
bitmasks. In stage 08 you bucket latencies by their highest set bit.

Zig has unusually good tools for this. A `packed struct(u64)` gives you named fields
with an exact bit layout, and `@bitCast` converts it to a `u64` and back for free. The
bit-counting builtins compile to single instructions. And with comptime you can make the
compiler check your layouts against the kernel's constants.

## TL;DR

- `packed struct(u64) { a: u8, b: u32, c: u24 }` is a `u64` with named bit ranges.
  **The first field takes the lowest bits.** `@bitOffsetOf` and `@bitSizeOf` tell you
  exactly where each field is.
- `@bitCast` reinterprets bits between same-sized types (packed struct to integer, `i32`
  to `u32`). It costs nothing at runtime.
- Narrowing integers: `@truncate` keeps the low bits (never fails), `@intCast` asserts
  the value fits (panics in safe builds), and `std.math.cast` returns `?T` (use it for
  untrusted input).
- `@clz` (leading zeros), `@ctz` (trailing zeros) and `@popCount` are single
  instructions. `bits - @clz(v)` is "how many bits does `v` need", which is a log2
  bucket.
- Flags: a `packed struct(u8)` of `bool`s mirrors a C bitmask exactly (check it at
  comptime). `std.EnumSet` is for set *operations* and does not match any wire format.

## `packed struct`: exact bit layouts

Zig has three struct layouts:

| Layout | Field order | Padding | Use for |
|---|---|---|---|
| `struct` (auto) | compiler may reorder | compiler decides | everything by default |
| `extern struct` | declaration order | C ABI rules | C interop, kernel ABI (`io_uring_sqe` is one) |
| `packed struct(uN)` | declaration order, **from bit 0 upward** | none, ever | bit fields inside an integer |

A packed struct is really an integer. `packed struct(u64)` says "this *is* a `u64`", and
the compiler checks that the fields add up to exactly 64 bits.

Here is a `user_data` layout for a proxy with session slots that get reused:

```zig
// examples/p8_bits_test.zig (excerpt)
const Kind = enum(u8) { accept = 1, recv = 2, send = 3, close = 4, _ };

/// A 64-bit io_uring user_data with a layout we choose.
///
///   63            40 39                        8 7        0
///  +----------------+---------------------------+----------+
///  |  generation:24 |        session:32         |  kind:8  |
///  +----------------+---------------------------+----------+
const Tag = packed struct(u64) {
    kind: Kind, // bits 0..7  (first field = lowest bits)
    session: u32, // bits 8..39
    generation: u24, // bits 40..63

    pub fn encode(t: Tag) u64 {
        return @bitCast(t);
    }
    pub fn decode(user_data: u64) Tag {
        return @bitCast(user_data);
    }
};
```

The test pins the layout and shows that the packed struct is just a nicer way of writing
shifts and ORs:

```zig
// examples/p8_bits_test.zig (excerpt)
test "packed struct(u64) layout is exact" {
    try testing.expectEqual(64, @bitSizeOf(Tag));
    try testing.expectEqual(0, @bitOffsetOf(Tag, "kind"));
    try testing.expectEqual(8, @bitOffsetOf(Tag, "session"));
    try testing.expectEqual(40, @bitOffsetOf(Tag, "generation"));

    const t: Tag = .{ .kind = .send, .session = 7, .generation = 1 };
    try testing.expectEqual(@as(u64, 0x0000_0100_0000_0703), t.encode());

    // Same bits, by hand. The packed struct is just a nicer spelling of this.
    const manual: u64 = (@as(u64, 1) << 40) | (@as(u64, 7) << 8) | @intFromEnum(Kind.send);
    try testing.expectEqual(manual, t.encode());

    // Round trip, including a kind the enum has never heard of.
    const back = Tag.decode(0xABCDEF_FFFFFFFF_2A);
    try testing.expectEqual(@as(u8, 0x2A), @intFromEnum(back.kind));
    try testing.expectEqual(std.math.maxInt(u32), back.session);
    try testing.expectEqual(@as(u24, 0xABCDEF), back.generation);
}
```

```diagram
 Tag{ .kind = .send, .session = 7, .generation = 1 }  ──@bitCast──▶  0x0000_0100_0000_0703

 bit 63                                    bit 0
  │ 00 00 01 │ 00 00 00 07 │ 03 │
  └generation┘└──session───┘└kind┘
     (24)          (32)      (8)
```

> [!NOTE]
> Stage 06 and stage 07 specify their own layout, `(conn << 8) | op` with an
> `enum(u8)` op, and the tests check exact values such as `encode(.send, 7) == 0x0703`.
> That is the `Tag` above without the generation field. Whether you implement it with
> shifts or with a packed struct is up to you. Both compile to the same instructions.

### Why a generation counter?

Slots are reused. Session 2 closes, a new client gets slot 2, and *then* a late CQE for
the old session's RECV shows up (cancelation and teardown make this easy to hit). With
`(slot, kind)` alone you would hand that completion to the wrong connection. A
generation number that you bump every time a slot is reused makes stale completions
detectable:

```zig
// examples/p8_bits_test.zig (excerpt)
const Slot = struct { generation: u24 = 0, live: bool = false };

test "a stale CQE for a recycled slot is detected" {
    var slots: [4]Slot = @splat(.{});
    // Session 2 opens: generation 0. We submit a RECV tagged with it.
    slots[2] = .{ .generation = 0, .live = true };
    const old_recv: Tag = .{ .kind = .recv, .session = 2, .generation = slots[2].generation };
    // Session 2 closes and the slot is reused: bump the generation (wrapping).
    slots[2].generation +%= 1;
    // ...then the old RECV's CQE finally arrives.
    const cqe_tag = Tag.decode(old_recv.encode());
    const slot = slots[cqe_tag.session];
    try testing.expect(cqe_tag.generation != slot.generation); // stale: drop it
}
```

`+%=` is wrapping addition, so a `u24` generation wraps after 16 million reuses of one
slot. That is fine, since a CQE would have to be 16 million reuses late to be confused.
Project 1's stage 07 avoids the problem differently: it never frees a session while
`inflight > 0`. Generations are what you reach for when you *cannot* wait, such as with
multishot ops in Project 3.

> [!INSIGHT]
> `user_data` is also commonly a **pointer**. `std.Io.Uring` (see the std.Io primer) puts
> a `*Fiber` straight into `user_data`, and uses the pointer's alignment to smuggle a
> 2-bit tag into the low bits. More on that at the end of this primer.

### Taking the address of a packed field

Packed fields do not start on byte boundaries in general, so `&tag.session` is not a
`*u32`:

```zig
// examples/p8_error_packed_ptr.zig (SUPPOSED to fail)
const Tag = packed struct(u64) { kind: u8, session: u32, generation: u24 };

fn bump(p: *u32) void {
    p.* += 1;
}

test "address of a packed field" {
    var tag: Tag = .{ .kind = 1, .session = 2, .generation = 3 };
    bump(&tag.session);
}
```

```
p8_error_packed_ptr.zig:11:10: error: expected type '*u32', found '*align(8:8:8) u32'
p8_error_packed_ptr.zig:11:10: note: pointer host size '8' cannot cast into pointer host size '0'
p8_error_packed_ptr.zig:11:10: note: pointer bit offset '8' cannot cast into pointer bit offset '0'
```

`*align(8:8:8) u32` reads "a pointer to a `u32` stored at bit offset 8 inside an 8-byte
host integer". Copy the field out, modify it, and write it back. Alternatively, keep
packed structs as *values*: you decode, use the fields, and encode.

## `@bitCast`: reinterpreting bits

`@bitCast(x)` keeps every bit and changes only the type. The result type comes from
context (`const u: u64 = @bitCast(t);`), and both types must have the same bit size.
Typical uses in this course:

```zig
// examples/p8_bits_test.zig (excerpt)
test "@bitCast cheat sheet" {
    const tag: Tag = .{ .kind = .recv, .session = 9, .generation = 0 };
    const ud: u64 = @bitCast(tag); // packed struct -> integer
    const again: Tag = @bitCast(ud); // integer -> packed struct
    const as_unsigned: u32 = @bitCast(@as(i32, -1)); // two's complement bits
    try testing.expectEqual(@as(u64, 0x0902), ud);
    try testing.expectEqual(@as(u32, 9), again.session);
    try testing.expectEqual(@as(u32, 0xFFFF_FFFF), as_unsigned);
}
```

The same goes for flags: `sqe.flags = @bitCast(SqeFlags{ .io_link = true })` (see the
flag sets section below).

The CQE result `res: i32` is a good example of where you do *not* want `@bitCast`. A
negative `res` is `-errno`, and you want the *number* `errno`, so negate it and convert
it as a value:

```zig
// examples/p8_bits_test.zig (excerpt)
    // A CQE's res is an i32: negative means -errno.
    const res: i32 = -11;
    const errno: linux.E = @enumFromInt(@as(u16, @intCast(-res)));
    try testing.expectEqual(linux.E.AGAIN, errno);
```

(The syscall return convention in stage 01 is the same trick at `usize` width: the
kernel returns `-errno` as a huge unsigned number, and `linux.errno(rc)` decodes it.)

## Enums with explicit tag types

`enum(u8) { accept = 1, recv = 2, ... }` fixes both the size and the values, so the
enum can sit inside a packed struct or be compared with kernel numbers. Add `_` to make
it **non-exhaustive**: every `u8` is then a valid value, including ones you did not
name. That is the right choice for anything that comes back from the kernel or across
the network, because `@enumFromInt` on an exhaustive enum with an unnamed value is
illegal behaviour. `std.os.linux.IORING_OP` ends in `_` for exactly this reason: newer
kernels add opcodes.

```zig
// examples/p8_bits_test.zig (excerpt)
test "enum(u8) with `_`: unknown values are representable" {
    const k: Kind = @enumFromInt(200); // legal because Kind is non-exhaustive
    switch (k) {
        .accept, .recv, .send, .close => return error.TestUnexpectedResult,
        _ => {}, // the "some other number" prong
    }
    try testing.expectEqual(@as(?Kind, null), std.enums.fromInt(Kind, 300)); // does not fit in u8
    try testing.expectEqual(@as(?[:0]const u8, null), std.enums.tagName(Kind, k));
    try testing.expectEqualStrings("send", std.enums.tagName(Kind, .send).?);
}
```

The `_ =>` prong is the non-exhaustive version of `else`: it matches every unnamed
value, and the compiler still makes you list every *named* one. Add a tag later and
every switch that forgot it stops compiling.

## Narrowing integers: `@truncate`, `@intCast`, `std.math.cast`

```zig
// examples/p8_bits_test.zig (excerpt)
test "narrowing integers on purpose" {
    const big: u64 = 0x1234_5678_9ABC;
    // @truncate keeps the low bits. Never fails, never checks.
    try testing.expectEqual(@as(u16, 0x9ABC), @as(u16, @truncate(big)));
    // @intCast asserts the value fits (a panic in safe builds if it doesn't).
    const small: u64 = 4096;
    try testing.expectEqual(@as(u32, 4096), @as(u32, @intCast(small)));
    // std.math.cast: "does it fit?" as an optional. Use it on untrusted input.
    try testing.expectEqual(@as(?u32, null), std.math.cast(u32, big));
    try testing.expectEqual(@as(?u32, 4096), std.math.cast(u32, small));
    // ...
}
```

Pick by intent:

| You mean | Use | If it doesn't fit |
|---|---|---|
| "I want the low N bits" (unpacking, hashing) | `@truncate` | bits are dropped, by design |
| "This always fits, I checked" (`buf.len` into `sqe.len: u32`) | `@intCast` | panic: `integer does not fit in destination type` (Debug/ReleaseSafe), UB in ReleaseFast |
| "This might not fit" (parsed input, kernel values) | `std.math.cast(T, x)` | `null` |

> [!GOTCHA]
> `sqe.len = @intCast(buf.len)` in your `prepRead` is an assertion that the buffer is
> under 4 GiB. That is a reasonable thing to assert for a single READ, but know that you
> are asserting it.

Shifts are a related trap. The shift amount must have type `std.math.Log2Int(T)`, which
is `u6` for `u64`. `@as(u64, 1) << 64` is a compile error with a comptime amount, and a
runtime panic if `@intCast` squeezes a runtime 64 into a `u6`. That is stage 08's
`1 << 64` gotcha: the top histogram bucket's upper bound must be special-cased to
`maxInt(u64)`.

### `std.math` helpers you will actually use

```zig
// examples/p8_bits_test.zig (excerpt)
test "std.math helpers that show up around rings" {
    try testing.expect(std.math.isPowerOfTwo(@as(u32, 256)));
    try testing.expectEqual(@as(u32, 512), try std.math.ceilPowerOfTwo(u32, 300));
    try testing.expectEqual(@as(u5, 8), std.math.log2_int(u32, 256));
    try testing.expectEqual(@as(u32, 3), try std.math.divCeil(u32, 9000, 4096));
    try testing.expectEqual(u6, std.math.Log2Int(u64)); // the type of a u64 shift amount
    try testing.expectEqual(0xFF_FFFF, std.math.maxInt(u24));
}
```

`isPowerOfTwo` and `ceilPowerOfTwo` cover stage 01's ring sizing, `divCeil` gives "how
many 4 KiB blocks" for stage 05, and `maxInt` is the `Histogram.min` sentinel in stage 08.

## `@clz`, `@ctz`, `@popCount`

Three builtins that map to one or a few instructions on modern CPUs (`lzcnt`, `tzcnt`
and `popcnt` on x86_64; `clz`, `rbit` + `clz`, and a short NEON `cnt` sequence on arm64):

- `@clz(x)`: count **leading** zeros, from the most significant bit. `@clz(@as(u32, 0)) == 32`.
- `@ctz(x)`: count **trailing** zeros, from bit 0. `@ctz(@as(u32, 0)) == 32`.
- `@popCount(x)`: count the one bits.

The result type is the smallest unsigned integer that can hold the bit width: `u6` for a
`u32`, `u7` for a `u64`.

### A log2 bucket in one instruction

"How many bits does `v` need?" is `width - @clz(v)`. For `v > 0`, that is
`floor(log2(v)) + 1`, and it maps every value into a power-of-two bucket:

```zig
// examples/p8_bits_test.zig (excerpt)
/// floor(log2(v)) + 1 for v > 0, and 0 for v == 0: "how many bits does v need?"
fn bitLength(v: u32) u6 {
    return 32 - @as(u6, @clz(v));
}

test "@clz: a log2 bucket in one instruction" {
    try testing.expectEqual(@as(u6, 0), bitLength(0)); // @clz(0) == 32
    try testing.expectEqual(@as(u6, 1), bitLength(1));
    try testing.expectEqual(@as(u6, 2), bitLength(3));
    try testing.expectEqual(@as(u6, 10), bitLength(1000));
    try testing.expectEqual(@as(u6, 11), bitLength(1024)); // 2^10 starts a new bucket
    try testing.expectEqual(@as(u6, 32), bitLength(std.math.maxInt(u32)));
}
```

```diagram
 bucket:   0     1     2       3        4          ...   11              ...
 values:  {0}   {1}  {2,3}  {4..7}   {8..15}       ...  {1024..2047}     ...
 width:          1     2      4        8                  1024           (doubles each time)
```

Bucket `b ≥ 1` holds `[2^(b-1), 2^b - 1]`. Every bucket is twice as wide as the one
before. That is exactly right for latencies, where you care about 10 µs vs 20 µs and
10 ms vs 20 ms, but not 10.000 ms vs 10.001 ms. Stage 08 does this at `u64` width (65
buckets, numbered 0 to 64). Its edge cases, `bucketUpper(64)` and the percentile rank,
are yours to get right.

### Walking set bits

`x & (x - 1)` clears the lowest set bit, and `@ctz` tells you which bit that was. Put
them together and you visit only the set bits:

```zig
// examples/p8_bits_test.zig (excerpt)
test "@popCount and @ctz: count and walk set bits" {
    const mask: u32 = 0b1010_0110;
    try testing.expectEqual(@as(u6, 4), @popCount(mask));
    try testing.expectEqual(@as(u6, 1), @ctz(mask)); // lowest set bit
    try testing.expectEqual(@as(u6, 32), @ctz(@as(u32, 0)));

    var seen: [4]u5 = undefined;
    var n: usize = 0;
    var m = mask;
    while (m != 0) : (m &= m - 1) { // clear lowest set bit
        seen[n] = @intCast(@ctz(m));
        n += 1;
    }
    try testing.expectEqualSlices(u5, &.{ 1, 2, 5, 7 }, seen[0..n]);
}
```

That loop is how you would print `io_uring_params.features` by name (stage 01), or scan a
free-slot bitmap for the first free slot.

## Flag sets

### A packed struct of bools that mirrors the kernel

`IOSQE_*` are bit positions in the SQE's `flags: u8`. Mirror them with a `packed
struct(u8)`, and let a `comptime` block prove that the mirror matches the ABI:

```zig
// examples/p8_bits_test.zig (excerpt)
const SqeFlags = packed struct(u8) {
    fixed_file: bool = false, // IOSQE_FIXED_FILE       1 << 0
    io_drain: bool = false, // IOSQE_IO_DRAIN         1 << 1
    io_link: bool = false, // IOSQE_IO_LINK          1 << 2
    io_hardlink: bool = false, // IOSQE_IO_HARDLINK      1 << 3
    async: bool = false, // IOSQE_ASYNC            1 << 4
    buffer_select: bool = false, // IOSQE_BUFFER_SELECT    1 << 5
    cqe_skip_success: bool = false, // IOSQE_CQE_SKIP_SUCCESS 1 << 6
    _reserved: u1 = 0,

    // The compiler checks the mirror against the kernel ABI for us.
    comptime {
        const pairs = .{
            .{ "fixed_file", linux.IOSQE_FIXED_FILE },
            .{ "io_drain", linux.IOSQE_IO_DRAIN },
            .{ "io_link", linux.IOSQE_IO_LINK },
            .{ "io_hardlink", linux.IOSQE_IO_HARDLINK },
            .{ "async", linux.IOSQE_ASYNC },
            .{ "buffer_select", linux.IOSQE_BUFFER_SELECT },
            .{ "cqe_skip_success", linux.IOSQE_CQE_SKIP_SUCCESS },
        };
        for (pairs) |p| {
            if ((1 << @bitOffsetOf(SqeFlags, p[0])) != p[1])
                @compileError("SqeFlags." ++ p[0] ++ " is at the wrong bit");
        }
    }
};

test "packed flags <-> kernel bitmask" {
    const f: SqeFlags = .{ .io_link = true, .async = true };
    const raw: u8 = @bitCast(f);
    try testing.expectEqual(@as(u8, linux.IOSQE_IO_LINK | linux.IOSQE_ASYNC), raw);

    var sqe = std.mem.zeroes(linux.io_uring_sqe);
    sqe.flags = @bitCast(SqeFlags{ .cqe_skip_success = true });
    const back: SqeFlags = @bitCast(sqe.flags);
    try testing.expect(back.cqe_skip_success and !back.io_link);
}
```

Things worth noticing:

- Each `bool` in a packed struct is exactly **one bit**.
- The padding field `_reserved: u1 = 0` makes the struct add up to 8 bits. Its default
  of 0 means new SQEs never set reserved bits.
- The `comptime` block runs every time the type is analysed. Swap two fields and the
  build fails with "SqeFlags.io_link is at the wrong bit". The documentation cannot drift
  from the code.
- `async` is a perfectly good field name in 0.16. It stopped being a keyword when the
  language-level async was removed (see the std.Io primer).

This is the same style std uses for its own flag types. `std.Io.net` has
`SendFlags = packed struct(u8) { confirm, dont_route, eor, oob, fastopen, _: u3 }`, and
`std.posix.MAP` is a packed struct you have already used with `mmap`
(`.{ .TYPE = .SHARED, .POPULATE = true }`).

> [!NOTE]
> Bit order inside a packed struct is about the **integer**, not bytes in memory. Field 0
> is the least significant bit of the backing integer. How that integer is laid out in
> memory depends on the target's endianness, as for any integer. Both of the course's
> targets (aarch64 and x86_64) are little-endian, and the kernel defines the flags as
> integer masks anyway, so `@bitCast` to `u8`/`u32` is the right bridge.

### `std.EnumSet`: when you want a set, not a wire format

`std.EnumSet(E)` is a bitset indexed by an enum, with set operations: `initMany`,
`initOne`, `insert`, `remove`, `contains`, `count`, `setUnion`, `iterator`, and more.

```zig
// examples/p8_bits_test.zig (excerpt)
test "std.EnumSet: when you want set operations, not a wire format" {
    const Flag = enum { fixed_file, io_drain, io_link, io_hardlink, async };
    var a: std.EnumSet(Flag) = .initMany(&.{ .io_link, .async });
    const b: std.EnumSet(Flag) = .initOne(.io_drain);
    a.setUnion(b);
    try testing.expectEqual(@as(usize, 3), a.count());
    try testing.expect(a.contains(.io_drain));
    var it = a.iterator();
    try testing.expectEqual(Flag.io_drain, it.next().?); // declaration order
}
```

| | packed struct of bools | `std.EnumSet(E)` |
|---|---|---|
| Matches a C/kernel bitmask | yes, exactly (check it at comptime) | no: bits follow the enum's *index* order, and the backing type is internal |
| Named field access | `f.io_link` | `s.contains(.io_link)` |
| Set algebra, iteration, count | by hand (`@popCount(@as(u8, @bitCast(f)))`) | built in |
| Generic over "a flag" | no, each flag is a separate field | yes, the flag is a value of `E` |

Rule of thumb: **packed struct at the ABI boundary, EnumSet in your own logic.**

## Tagged pointers: what `std.Io.Uring` does with `user_data`

A pointer to a type with alignment 8 always has its low 3 bits zero. Those bits are free
storage. `std/Io/Uring.zig` uses them to tell completions apart:

```zig
// lib/zig/std/Io/Uring.zig (0.16.0, Completion.Userdata)
const Userdata = enum(usize) {
    unused,
    wakeup,
    futex_wake,
    close,
    cleanup,
    exit,
    /// If bit 0 is 1, a pointer to the `context` field of `Io.Batch.Storage.Pending`.
    /// If bits 0 and 1 are 0, a `*Fiber`.
    _,
};
```

And in its event loop (`idle`, line 1147):

```zig
// lib/zig/std/Io/Uring.zig (0.16.0, excerpt from idle)
_ => if (@as(?*Fiber, ready_fiber: switch (@as(u2, @truncate(cqe.user_data))) {
    0b00 => {
        const ready_fiber: *Fiber = @ptrFromInt(cqe.user_data & ~@as(usize, 0b11));
        // ...
```

Small integers (0 to 5) are special events. Anything else is a pointer, and its low 2
bits say what *kind* of pointer. Here is the trick in isolation:

```zig
// examples/p8_bits_test.zig (excerpt)
const Fiber = struct { id: u64 }; // @alignOf(Fiber) == 8 => low 3 bits of its address are 0

test "steal the alignment bits of a pointer for a tag" {
    var f: Fiber = .{ .id = 99 };
    comptime std.debug.assert(@alignOf(Fiber) >= 4);
    const ptr_bits: u64 = @intFromPtr(&f);
    try testing.expectEqual(@as(u64, 0), ptr_bits & 0b111);

    const ud = ptr_bits | 0b01; // tag 1 in the low bits
    const tag: u2 = @truncate(ud);
    const back: *Fiber = @ptrFromInt(ud & ~@as(u64, 0b11));
    try testing.expectEqual(@as(u2, 1), tag);
    try testing.expectEqual(@as(u64, 99), back.id);
}
```

The `comptime assert` on `@alignOf` is what makes this safe: if someone changes `Fiber`
so it is only 2-byte aligned, the build breaks instead of the tags corrupting pointers.

> [!INSIGHT]
> So there are two schools of `user_data`: **index + kind** (your proxy: a slot number
> and an op, stable across reallocation, easy to print in the X-ray) and **tagged
> pointer** (std.Io.Uring: zero lookups, but the object must stay put until the CQE
> arrives). Both are just bit packing in a `u64`.

## Try it

### Exercise 1: decode CQE flags

`cqe.flags` is a `u32`: `IORING_CQE_F_BUFFER` (bit 0), `IORING_CQE_F_MORE` (bit 1),
`IORING_CQE_F_SOCK_NONEMPTY` (bit 2), `IORING_CQE_F_NOTIF` (bit 3), and the upper 16 bits
(`IORING_CQE_BUFFER_SHIFT = 16`) hold a buffer ID when `F_BUFFER` is set. Write a
`packed struct(u32)` mirror with a comptime ABI check, and decode a CQE that has
`F_BUFFER | F_MORE` and buffer ID 7. (You will need this for buffer rings in Project 3.)

### Answer

```zig
// examples/p8_exercises_test.zig (excerpt)
const CqeFlags = packed struct(u32) {
    buffer: bool = false, // IORING_CQE_F_BUFFER        1 << 0
    more: bool = false, // IORING_CQE_F_MORE          1 << 1
    sock_nonempty: bool = false, // IORING_CQE_F_SOCK_NONEMPTY 1 << 2
    notif: bool = false, // IORING_CQE_F_NOTIF         1 << 3
    _pad: u12 = 0,
    buffer_id: u16 = 0, // upper 16 bits: IORING_CQE_BUFFER_SHIFT

    comptime {
        if (1 << @bitOffsetOf(CqeFlags, "more") != linux.IORING_CQE_F_MORE) @compileError("more");
        if (1 << @bitOffsetOf(CqeFlags, "notif") != linux.IORING_CQE_F_NOTIF) @compileError("notif");
        if (@bitOffsetOf(CqeFlags, "buffer_id") != linux.IORING_CQE_BUFFER_SHIFT) @compileError("bid");
    }
};

test "exercise 1: decode CQE flags" {
    const raw: u32 = (7 << linux.IORING_CQE_BUFFER_SHIFT) | linux.IORING_CQE_F_BUFFER | linux.IORING_CQE_F_MORE;
    const f: CqeFlags = @bitCast(raw);
    try testing.expect(f.buffer and f.more and !f.notif);
    try testing.expectEqual(@as(u16, 7), f.buffer_id);
}
```

Note that `_pad: u12` lumps together bits 4 to 15. The kernel has since defined more of
them (`IORING_CQE_F_BUF_MORE`, `IORING_CQE_F_SKIP`, ...). Give those bits names only when
you need them, and give each one an ABI check when you do.

### Exercise 2: name the set bits

Write `writeFeatures(w: *std.Io.Writer, features: u32) !void` that prints the name of
every set `IORING_FEAT_*` bit, in bit order, using `@ctz` and a name table. For
`SINGLE_MMAP | NODROP | EXT_ARG` it should print `SINGLE_MMAP NODROP EXT_ARG `.

### Answer

```zig
// examples/p8_exercises_test.zig (excerpt)
const feat_names = [_][]const u8{
    "SINGLE_MMAP", "NODROP", "SUBMIT_STABLE", "RW_CUR_POS", "CUR_PERSONALITY",
    "FAST_POLL", "POLL_32BITS", "SQPOLL_NONFIXED", "EXT_ARG",
};

fn writeFeatures(w: *std.Io.Writer, features: u32) !void {
    var m = features;
    while (m != 0) : (m &= m - 1) {
        const bit = @ctz(m);
        const name = if (bit < feat_names.len) feat_names[bit] else "?";
        try w.print("{s} ", .{name});
    }
}

test "exercise 2: name the set bits" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFeatures(&w, linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP | linux.IORING_FEAT_EXT_ARG);
    try testing.expectEqualStrings("SINGLE_MMAP NODROP EXT_ARG ", w.buffered());
}
```

The loop runs once per *set* bit, not once per possible bit. Stage 01 ships a
`feature_names` table in `ring.zig` that pairs each bit with its name. Same data,
different shape.

## Pitfalls

> [!GOTCHA]
> **Assuming the first field is the high bits.** In a `packed struct`, the *first* field
> is bit 0. If you draw your layout MSB-first (as most diagrams do), the field order in
> the code is the reverse of the drawing. Pin it with `@bitOffsetOf` tests.

> [!GOTCHA]
> **Exhaustive enums for kernel values.** `@enumFromInt` with a value that has no name in
> an exhaustive enum is illegal behaviour (a panic in safe builds). Anything decoded from
> `user_data`, a CQE, or the network should use a non-exhaustive enum (`_`) or go through
> `std.enums.fromInt`.

> [!GOTCHA]
> **`@intCast` as a type conversion.** It is an *assertion*. Use `@truncate` when you
> mean "low bits", and `std.math.cast` when the value may legitimately not fit.

> [!GOTCHA]
> **Shifting by the full width.** `x << 64` on a `u64` does not exist: the shift type is
> `u6`. Special-case the top bucket (or use `std.math.shl`, which returns 0 for
> oversized shifts) instead of letting a runtime `@intCast` panic.

> [!GOTCHA]
> **`@clz(0)` and `@ctz(0)` are the bit width, not undefined.** That is convenient (it
> makes `width - @clz(0) == 0`), but it means a "find first set bit" loop on an all-zero
> mask must check for zero first, or it gets index 32 or 64.

> [!GOTCHA]
> **Pointers to packed fields.** `&tag.session` is a `*align(8:8:8) u32`, not a `*u32`.
> Copy the field out, change it, and write it back.

## Further reading

- Zig language reference (0.16.0), sections **packed struct**, **extern struct**,
  **enum** (non-exhaustive enums), **@bitCast**, **@bitOffsetOf**, **@truncate**,
  **@intCast**, **@clz**, **@ctz**, **@popCount**, **@enumFromInt**, and **Wrapping
  Operations**.
- Source, 0.16.0:
  - `std/os/linux.zig`: `IORING_OP`, `IOSQE_BIT` and the `IOSQE_*` masks (line 6569),
    `IORING_CQE_F_*` (line 6782), `IORING_FEAT_*` (line 6877).
  - `std/os/linux/io_uring_sqe.zig`: the SQE `extern struct`.
  - `std/Io/Uring.zig`: `Completion.Userdata` (line 1093) and `idle` (line 1147), the
    tagged-pointer `user_data` scheme.
  - `std/Io/net.zig`: `SendFlags`, `ReceiveFlags`, `IncomingMessage.Flags` (packed flag
    structs in the wild).
  - `std/math.zig`: `cast`, `isPowerOfTwo`, `ceilPowerOfTwo`, `log2_int`, `Log2Int`,
    `divCeil`, `shl`.
  - `std/enums.zig`: `fromInt`, `tagName`, `EnumSet`.
- `man 7 io_uring`, `man 2 io_uring_enter` (the `user_data` field and the SQE/CQE flag
  lists).
- *Hacker's Delight* by Henry S. Warren Jr.: the classic book of bit tricks, including
  `x & (x - 1)`.
- `examples/p8_bits_test.zig`, `examples/p8_exercises_test.zig`: every snippet above,
  runnable. `examples/p8_error_packed_ptr.zig`: the deliberate compile error.
