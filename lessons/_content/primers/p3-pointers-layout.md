---
id: primers/p3
title: Pointers & memory layout
slug: pointers-layout
estimated_time: 22 min
concepts:
  - "*T, [*]T, []T, [*:0]T, *[N]T"
  - alignment & @alignCast
  - "@ptrCast / @intFromPtr"
  - extern vs packed structs
  - "@offsetOf / @sizeOf"
  - volatile
used_in_stages:
  - 01-xray/01
  - 01-xray/02
  - 01-xray/03
  - 01-xray/05
  - 01-xray/06
  - 01-xray/07
---

# Pointers & memory layout

io_uring is, at heart, a contract about **bytes at offsets**. The kernel hands you a file descriptor and a table of numbers (`sq_off.head = 0`, `sq_off.tail = 64`, `sq_off.array = 576`, …) and says: map this, and the thing you want is *that many bytes in*. To work with that you need Zig's pointer types, alignment, casts and struct layout, and you need to be precise about all of them.

This primer goes through the pointer family, alignment as part of a type, the casting builtins, the three struct layouts, and how to turn "a mapped region plus a byte offset" into a typed pointer, which is stage 02's core move. It ends with `volatile` and why it's *not* what you want for the ring.

All examples: `examples/p3_pointers.zig` and `examples/p3_exercises.zig`.

```sh
cd lessons/_content/primers/examples
zig test p3_pointers.zig
```

## TL;DR

- `*T` points at one thing. `*[N]T` points at an array whose length is in the *type*. `[*]T` points at an unknown number of things (indexable, no bounds). `[]T` is `[*]T` plus a runtime `len`. `[*:0]T` is "many, until a 0", which is how C strings look.
- **Alignment is part of the pointer type**: `*align(4096) u8`, `[]align(std.heap.page_size_min) u8`. Losing alignment is implicit. Gaining it takes `@alignCast`, which is checked in Debug.
- `@ptrCast` reinterprets the pointee type, `@intFromPtr`/`@ptrFromInt` convert between pointers and addresses, and `@bitCast` reinterprets values. None of them convert data.
- Auto `struct` layout is **unspecified** (fields may be reordered). `extern struct` follows the C ABI (declaration order, natural alignment, padding), which is what the kernel ABI needs. `packed struct` is bit-exact with no padding, backed by an integer, which suits flag words.
- To get a typed pointer from a region and an offset: do the byte arithmetic on a `[*]u8`, then `@ptrCast(@alignCast(...))` to the type you need.
- `volatile` is for **memory-mapped I/O**. It doesn't make anything atomic or ordered between CPUs. For shared-memory rings, use atomics (primer P4).

## The pointer family

```zig
// examples/p3_pointers.zig
var arr = [_]u8{ 'r', 'i', 'n', 'g', 0 };

const one: *u8 = &arr[0]; // exactly one u8
const whole: *[5]u8 = &arr; // one array: the length is in the TYPE
const many: [*]u8 = &arr; // unknown count: indexable, no bounds
const slice: []u8 = arr[0..4]; // ptr + runtime len
const cstr: [*:0]const u8 = arr[0..4 :0]; // unknown count, ends at a 0
```

```diagram
 memory:      ┌─────┬─────┬─────┬─────┬─────┐
              │ 'r' │ 'i' │ 'n' │ 'g' │  0  │
              └─────┴─────┴─────┴─────┴─────┘
               ▲
 *u8      ─────┤  one element. p.*  (no indexing)
 *[5]u8   ─────┤  len 5 known at comptime. p[i], p.len, bounds-checked
 [*]u8    ─────┤  "some number of". p[i], p[a..b], NO bounds, no .len
 []u8     ─────┤  { ptr, len = 4 }  two words, bounds-checked
 [*:0]u8  ─────┘  "until the 0". std.mem.span(p) -> [:0]u8
```

| Type | Size | `.len`? | Bounds checked? | Typical source |
|---|---|---|---|---|
| `*T` | 1 word | – | – | `&x` |
| `*[N]T` | 1 word | comptime `N` | yes | `&array`, `slice[a..b]` with comptime bounds |
| `[*]T` | 1 word | no | **no** | `slice.ptr`, C APIs, mmap'd memory |
| `[]T` | 2 words | runtime | yes | `array[a..b]`, allocators |
| `[*:0]T` | 1 word | scan for 0 | no | string literals, C strings, syscall paths |

**Coercions go from "more known" to "less known"** and never the other way:

```zig
// examples/p3_pointers.zig
const p: *[4]u32 = &arr;
const s: []u32 = p; // *[N]T -> []T (length comes along)
const m: [*]u32 = p; // *[N]T -> [*]T (length dropped)
const back: []u32 = m[0..4]; // [*]T -> []T needs you to supply the length

const two = arr[1..3]; // comptime-known bounds...
// @TypeOf(two) == *[2]u32       ...give an array pointer, not a slice
```

Sentinels and string literals:

```zig
// examples/p3_pointers.zig
const lit = "/tmp/f";
// @TypeOf(lit) == *const [6:0]u8
const as_slice: []const u8 = lit;
const as_cstr: [*:0]const u8 = lit; // what openDirect(path: [*:0]const u8) wants
```

Stage 05's `openDirect(path: [*:0]const u8)` takes a C string because `open(2)` does. A literal coerces directly. A runtime `[]const u8` needs a copy with a 0 appended (for example `std.posix.toPosixPath`, or `gpa.dupeZ`).

Two more facts: `?*T` is the same size as `*T` (address 0 means `null`), and `[*c]T` exists only for translated C code. Don't write it yourself.

## Alignment is part of the type

Every type has a natural alignment (`@alignOf(u32) == 4`, `@alignOf(linux.io_uring_sqe) == 8`), and a pointer's type records the alignment it **guarantees**. By default, `*u32` means `*align(4) u32`.

You can ask for more:

```zig
// examples/p3_pointers.zig
var page: [4096]u8 align(4096) = undefined;
const p: *align(4096) [4096]u8 = &page;
const loose: []u8 = p; // dropping alignment: always allowed
const tight: []align(4096) u8 = @alignCast(loose); // regaining it: checked
```

`@alignCast` tells the compiler "trust me, this address is aligned". In Debug and ReleaseSafe it *checks* that claim:

```text
thread 5060854 panic: incorrect alignment
ac.zig:9:21: 0x104691ce3 in main (ac)
    const p: *u32 = @ptrCast(@alignCast(&buf[off]));
```

Where you'll meet it in the course:

- **`sys.Region = []align(std.heap.page_size_min) u8`** (stage 02). `mmap` returns page-aligned memory, and the type says so. `std.posix.mmap` returns exactly this type.
- **`fileio.allocAligned` → `[]align(4096) u8`** (stage 05). O_DIRECT requires the buffer address, length and file offset to be aligned to the logical block size, and the type carries the address half of that promise:

  ```zig
  // examples/p3_pointers.zig
  const buf = try gpa.alignedAlloc(u8, .fromByteUnits(4096), 8192);
  defer gpa.free(buf);
  // @TypeOf(buf) == []align(4096) u8
  ```

  Stage 05's misaligned test then hands the kernel `buf[1..]`, which is a plain `[]u8`, and the kernel answers `EINVAL`.

> [!NOTE]
> `std.heap.page_size_min` depends on the **target**. On your Mac (`aarch64-macos`) it's **16384**, because Apple silicon uses 16 KiB pages. For the course's `aarch64-linux-musl` builds it's **4096**, with `page_size_max = 65536`, since arm64 Linux kernels can be configured with 4K, 16K or 64K pages. `std.heap.pageSize()` gives the real value at runtime. That's why the course uses `page_size_min` in the `Region` type and never a hard-coded 4096.

## Reinterpreting: the cast builtins

| Builtin | From → to | Changes bits? | Checked? |
|---|---|---|---|
| `@ptrCast(p)` | pointer → pointer of another pointee type | no | no |
| `@alignCast(p)` | pointer → same pointer, more alignment | no | **yes** (Debug/ReleaseSafe) |
| `@intFromPtr(p)` | pointer → `usize` | no | no |
| `@ptrFromInt(n)` | `usize` → pointer | no | null/alignment in safe modes |
| `@bitCast(v)` | value → value of the same bit size | no | no |
| `@intCast`/`@truncate` | int → int | maybe | `@intCast` yes |

All of them take the destination type from the **result location**: `const x: *u32 = @ptrCast(...)`.

```zig
// examples/p3_pointers.zig
var word: u32 align(4) = 0x11223344;
const bytes: *[4]u8 = @ptrCast(&word);
// bytes[0] == 0x44: little-endian (arm64 and x86_64 both)

var raw: [8]u8 align(4) = .{ 1, 0, 0, 0, 2, 0, 0, 0 };
const words: *[2]u32 = @ptrCast(@alignCast(&raw));
// words[1] == 2
```

Going from a *less* aligned pointer (a `u8` array) to a *more* aligned one (`u32`) needs both builtins: `@alignCast` to justify the alignment and `@ptrCast` to change the type. The nesting order `@ptrCast(@alignCast(x))` is the idiom. Both infer from the same result type.

`@intFromPtr` is how buffers reach the kernel. An io_uring SQE stores addresses as plain `u64`:

```zig
// examples/p3_pointers.zig
var x: u64 = 7;
const sqe_addr: u64 = @intFromPtr(&x);
const p: *u64 = @ptrFromInt(sqe_addr);
p.* += 1; // x == 8
```

You'll write `sqe.addr = @intFromPtr(buf.ptr)` in stage 05's `prepRead`. In stage 06, ACCEPT's `off` field holds a *pointer* to the socklen (`@intFromPtr(addrlen)`), while in stage 07 CONNECT's `off` holds the length *value*. The tests check both. They're both `u64` fields, so the type system can't tell them apart for you, and that's exactly why it's a gotcha.

> [!GOTCHA]
> Once an address is a `u64` inside an SQE, **Zig's lifetime reasoning is gone**. If the buffer is a stack variable in a function that returns before the CQE arrives, the kernel writes into a dead stack frame. That's why stage 05 drains in-flight reads before returning on error ("the kernel may still be writing into `buf`") and why stage 07's `Proxy` must not move while SQEs point into it.

## Struct layout: auto, `extern`, `packed`

```zig
// examples/p3_pointers.zig
const Auto = struct { a: u8, b: u32, c: u8 };
const Extern = extern struct { a: u8, b: u32, c: u8 };
const Packed = packed struct { a: u8, b: u32, c: u8 };
```

```diagram
 extern struct { a: u8, b: u32, c: u8 }      @sizeOf == 12, @alignOf == 4
 offset: 0    1    2    3    4    5    6    7    8    9   10   11
        ┌────┬────┬────┬────┬────┬────┬────┬────┬────┬────┬────┬────┐
        │ a  │ pad│ pad│ pad│ b  │ b  │ b  │ b  │ c  │ pad│ pad│ pad│
        └────┴────┴────┴────┴────┴────┴────┴────┴────┴────┴────┴────┘
                              ▲ @offsetOf(Extern, "b") == 4      ▲ tail padding: size is a
                                                                   multiple of the alignment
 auto struct (same fields)                   @sizeOf == 8 on 0.16 (compiler reordered: b, a, c)
        ┌────┬────┬────┬────┬────┬────┬────┬────┐
        │ b  │ b  │ b  │ b  │ a  │ c  │ pad│ pad│      ← an implementation detail, not a promise
        └────┴────┴────┴────┴────┴────┴────┴────┘
 packed struct (same fields)                 @bitSizeOf == 48, backed by a u48
   bits: [0..8) a   [8..40) b   [40..48) c   no padding, @bitOffsetOf(Packed, "b") == 8
```

| | auto `struct` | `extern struct` | `packed struct` |
|---|---|---|---|
| Field order in memory | unspecified (may reorder) | declaration order | declaration order, from the LSB |
| Padding | compiler's choice | C ABI rules | none |
| Can cross an ABI (kernel, C, files, network)? | **no** | **yes** | yes, as its backing integer |
| Field types allowed | anything | C-compatible only | ints, bools, enums, packed structs… |
| Taking `&field` | normal pointer | normal pointer | may be a bit-pointer (`&p.b` is `*align(8:8:6) u32`) |

The kernel ABI structs in `std.os.linux` are all `extern`:

```zig
// examples/p3_pointers.zig
@typeInfo(linux.io_uring_sqe).@"struct".layout == .@"extern"
@sizeOf(linux.io_uring_sqe) == 64
@sizeOf(linux.io_uring_cqe) == 16
@offsetOf(linux.io_uring_sqe, "user_data") == 32
@offsetOf(linux.io_uring_cqe, "res") == 8
```

Those numbers are the kernel's `struct io_uring_sqe` from `include/uapi/linux/io_uring.h`, byte for byte. When stage 01 prints `sq_off: head=0 tail=64 … array=576`, those offsets point into memory laid out by the kernel's C compiler. Only `extern` layout lets you match it.

**`packed struct(uN)` is a typed view of a flags word.** `IORING_FEAT_*` and `IORING_SETUP_*` are bitmasks in a `u32`. You can work on them with `&` and `|`, or give them names:

```zig
// examples/p3_pointers.zig
const Features = packed struct(u32) {
    single_mmap: bool,
    nodrop: bool,
    submit_stable: bool,
    _rest: u29,
};

const raw: u32 = linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP;
const f: Features = @bitCast(raw);
// f.single_mmap and f.nodrop and !f.submit_stable
```

The `(u32)` pins the backing integer, so the compiler rejects the struct if the fields don't add up to 32 bits. Zig's own `std.os.linux.MAP` and the macOS `PROT` type are packed structs like this, which is why `std.posix.mmap` takes `.{ .READ = true, .WRITE = true }`.

## From "region + offset" to a typed pointer

This is the move stage 02 is built on. The kernel gives you:

- a **region**: bytes you `mmap`ed, as `[]align(page_size_min) u8`, and
- an **offsets table**: `io_uring_params.sq_off` and `.cq_off`, with fields like `head`, `tail`, `ring_mask`, `array` and `cqes`, each a byte offset into the region.

Here's the technique on a made-up "mailbox" layout, so you still get to apply it to the real one yourself:

```zig
// examples/p3_pointers.zig
/// A made-up shared-memory "mailbox": the producer tells us where things are
/// with byte offsets, just like io_uring_params.sq_off/cq_off do.
const MailboxOffsets = extern struct {
    count: u32, // byte offset of a u32 counter
    slots: u32, // byte offset of an array of u64 slots
    nslots: u32,
};

test "byte offset -> *u32 and -> []u64" {
    const R = region(4096);
    const base: []align(std.heap.page_size_min) u8 = &R.bytes;
    const off: MailboxOffsets = .{ .count = 64, .slots = 128, .nslots = 8 };

    // 1. Byte arithmetic happens on a [*]u8 (base.ptr) or via slicing.
    // 2. @ptrCast changes the element type; @alignCast proves alignment.
    const count: *u32 = @ptrCast(@alignCast(base.ptr + off.count));
    const slots_many: [*]u64 = @ptrCast(@alignCast(base.ptr + off.slots));
    const slots: []u64 = slots_many[0..off.nslots];

    count.* = 3;
    slots[2] = 0xfeed;
    // ...and the test checks the bytes landed at exactly base+64 and base+128+16.
}
```

```diagram
 base.ptr  (page-aligned, from mmap)
   │
   ▼  +0                +64              +128
   ┌──────────────────┬────────────────┬───────┬───────┬───────┬─────┐
   │  …               │ count: u32     │ s[0]  │ s[1]  │ s[2]  │ …   │
   └──────────────────┴────────────────┴───────┴───────┴───────┴─────┘
                       ▲                ▲
   base.ptr + 64 ──────┘                └── base.ptr + 128 ──▶ @ptrCast to [*]u64 ──▶ [0..nslots]
   ([*]u8 arithmetic)     @ptrCast(@alignCast(…)) to *u32
```

Why each step:

1. **`base.ptr + off.count`**: pointer arithmetic is defined on many-item pointers (`[*]T`), and `+ n` advances by `n` *elements*. With `[*]u8`, elements are bytes, which is exactly what kernel offsets are. (`&base[off.count]` works too, with a bounds check.)
2. **`@alignCast`**: `[*]u8` guarantees alignment 1. A `*u32` needs 4 and a `u64` slot needs 8. The base is page-aligned, but the compiler doesn't track that through `+ off.count` at runtime, so you assert it. If the kernel (or you) got an offset wrong, Debug builds panic with `incorrect alignment` *at the cast*, not three stages later.
3. **`@ptrCast`**: changes the pointee type, with the target inferred from `const count: *u32`.
4. **Slicing a `[*]T`** gives you back bounds checks, because you supply the length (`nslots`). For io_uring the length comes from `sq_entries`/`cq_entries`.

The real thing works on a real mapping. This version runs on macOS with an anonymous map:

```zig
// examples/p3_pointers.zig
const posix = std.posix;
const len = std.heap.pageSize();
const mem = try posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
defer posix.munmap(mem);

// @TypeOf(mem) == []align(std.heap.page_size_min) u8
const head: *u32 = @ptrCast(@alignCast(mem.ptr + 64));
head.* = 42;
```

> [!INSIGHT]
> Stage 02 wants **MAP_SHARED**, not MAP_PRIVATE. With a private mapping you get a copy-on-write snapshot: your writes to `tail` never reach the kernel, and the kernel's writes to `head` never reach you. Everything compiles, every pointer is "correct", and the ring stays silent. (The anonymous example above uses PRIVATE because nobody else is sharing it.)

### Sizes from offsets

Mapping length works the same way: "where the last thing starts + how big it is". Stage 02's `cqRingSize` is `cq_off.cqes + cq_entries * @sizeOf(Cqe)`. `@sizeOf` includes tail padding, so `N * @sizeOf(T)` is always the stride of a `[N]T` array. If you get this wrong, the last CQE lands past the end of your mapping: a `SIGSEGV`, or with `SINGLE_MMAP` and the smaller of the two sizes, a quiet out-of-bounds access.

## `volatile`: for MMIO, not for threads

```zig
// examples/p3_pointers.zig
var reg: u32 = 0;
const mmio: *volatile u32 = &reg;
mmio.* = 1; // not merged with the next store
mmio.* = 2;
```

A `*volatile T` tells the compiler: **every load and store through this pointer is an observable side effect**. Don't drop them, merge them, duplicate them or invent extra ones, and keep them in program order relative to other volatile accesses. That's exactly what a memory-mapped device register needs. Writing an NVMe doorbell register twice *means* something, and reading a status register might clear it.

What `volatile` does **not** do:

- It doesn't make an access **atomic** (a volatile `u64` may tear on some targets).
- It emits **no CPU barrier**. The hardware can still reorder it with other memory accesses, and on arm64 it does (see P4).
- It creates **no happens-before** between threads (or between you and the kernel on another core).

The io_uring head and tail live in ordinary RAM shared with the kernel, which runs on *other CPUs*. That's a concurrency problem, not an MMIO problem, so the tool is `@atomicLoad(u32, sq.head, .acquire)` / `@atomicStore(u32, sq.tail, v, .release)`, as stage 03 specifies.

> [!NOTE]
> If you read liburing or kernel code you'll see `READ_ONCE`/`WRITE_ONCE`, which in C are built on `volatile`, plus explicit `smp_load_acquire`/`smp_store_release` barriers. The Linux kernel predates the C11 memory model and has its own. Zig gives you the C11-style model directly, so you use atomics with orderings instead of volatile plus fences. If you ever write a user-space NVMe driver (SPDK-style), the device BAR registers are where `volatile` belongs.

## Try it

### Exercise 1: a checked `ptrAt`

Write `fn ptrAt(comptime T: type, region: []u8, offset: usize) error{ OutOfBounds, Misaligned }!*T` that returns a typed pointer `offset` bytes into `region`. It should return an error, *not* panic, if `T` wouldn't fit or the address isn't aligned for `T`. (This is a reasonable helper for stage 02, if you want extra safety while you learn the layout.)

### Answer

```zig
// examples/p3_exercises.zig
fn ptrAt(comptime T: type, region: []u8, offset: usize) error{ OutOfBounds, Misaligned }!*T {
    if (offset > region.len or region.len - offset < @sizeOf(T)) return error.OutOfBounds;
    const addr = @intFromPtr(region.ptr) + offset;
    if (!std.mem.isAligned(addr, @alignOf(T))) return error.Misaligned;
    return @ptrCast(@alignCast(region.ptr + offset));
}
```

The bounds check is written as `region.len - offset < @sizeOf(T)` *after* checking `offset > region.len`, so it can't overflow. `offset + @sizeOf(T) > region.len` would wrap for huge offsets. The tests check offsets 64 (ok), 66 (misaligned for `u32`), 254 (a `u32` doesn't fit) and 248 (a `u64` fits exactly).

### Exercise 2: predict the layout

Without running anything, give `@offsetOf` for each field and `@sizeOf` for both structs. Then explain the difference.

```zig
// examples/p3_exercises.zig
const Before = extern struct { flags: u8, user_data: u64, res: i32 };
const After = extern struct { user_data: u64, res: i32, flags: u8 };
```

### Answer

- `Before`: `flags` 0, `user_data` **8** (7 bytes of padding to reach 8-alignment), `res` 16, size **24** (4 bytes of tail padding to a multiple of 8).
- `After`: `user_data` 0, `res` 8, `flags` 12, size **16** (3 bytes of tail padding).

Ordering `extern` fields from largest to smallest alignment minimises padding. You can't do this to a kernel struct (the ABI fixes the order), but you can for your own `extern` structs. For an auto `struct`, the compiler is allowed to do it for you.

## Pitfalls

> [!GOTCHA]
> **Using an auto `struct` for an ABI.** Its layout is unspecified, and the compiler *did* reorder `Auto` above (size 8, not 12). Anything shared with the kernel, C, a file or the network must be `extern` (or `packed`).

> [!GOTCHA]
> **Pointer arithmetic on the wrong element type.** `[*]u32 + 64` advances 256 bytes, not 64. Do offset arithmetic on `[*]u8` (bytes), and cast only at the end.

> [!GOTCHA]
> **`@ptrCast` without `@alignCast`.** Going from bytes to a wider type won't compile without it (`@ptrCast increases pointer alignment`). Add `@alignCast` rather than lowering the target alignment with `*align(1) u32`, unless the data really is unaligned (network packets, file formats). Then `align(1)` or `std.mem.readInt` is the honest choice.

> [!GOTCHA]
> **Indexing past what you mapped.** A `[*]T` has no bounds. Slice it to the real length (`[0..sq_entries]`) as soon as you can, so Debug builds check your indices.

> [!GOTCHA]
> **Reaching for `volatile` to "make the kernel see my write".** It won't order your SQE writes before the tail store on arm64. Use `.release` on the store (P4).

## Further reading

- Zig Language Reference (0.16.0): **Pointers** (*volatile*, *Alignment*, *allowzero*, *Sentinel-Terminated Pointers*), **Slices**, **extern struct**, **packed struct**, **@ptrCast**, **@alignCast**, **@intFromPtr**, **@ptrFromInt**, **@bitCast**, **@offsetOf**, **@bitOffsetOf**, **@sizeOf**. https://ziglang.org/documentation/0.16.0/#Pointers
- std source (local):
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/posix.zig`: `mmap` (note `@ptrFromInt(rc)` → `[]align(page_size_min) u8`), `munmap`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux.zig` and `std/os/linux/io_uring_sqe.zig`: `io_uring_sqe`, `io_uring_cqe`, `io_uring_params`, `io_sqring_offsets`, `io_cqring_offsets` as `extern struct`s
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/heap.zig`: `page_size_min`, `page_size_max`, `pageSize()`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/mem.zig`: `isAligned`, `alignForward`, `span`, `readInt`
- `man 7 io_uring` (the "Submission queue" / "Completion queue" layout) and `man 2 mmap` (`MAP_SHARED` vs `MAP_PRIVATE`, `MAP_POPULATE`).
- Kernel UAPI header `include/uapi/linux/io_uring.h`: the C definitions Zig's `extern struct`s mirror.
