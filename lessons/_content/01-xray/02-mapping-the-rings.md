---
id: 01-xray/02
title: "Mapping the rings"
slug: 02-mapping-the-rings
project: "X-Ray"
stage: 2
estimated_time: "60–75 min"
chips:
  - mmap(MAP_SHARED) of a ring fd
  - sq_off / cq_off offsets
  - IORING_FEAT_SINGLE_MMAP
  - the SQ indirection array
  - shared head / tail
  - errdefer + munmap cleanup
---

# Stage 02: Mapping the rings

In Stage 01 the kernel built a ring and gave you an fd plus a treasure map
(`sq_off`, `cq_off`). Now you follow the map. You'll `mmap` the kernel's ring memory
into your address space, turn a dozen byte offsets into typed Zig pointers, and end up
with a `Ring` whose `head` and `tail` pointers point at **the same physical memory the
kernel reads and writes**.

Nothing gets submitted yet. That's Stage 03. But once this stage passes, submitting is
just storing to memory you already hold. This stage is the plumbing that makes io_uring
"a syscall-free interface" at all.

---

## Concept

### Three regions, three magic offsets

A ring fd isn't a file, so `mmap`'s `offset` argument isn't a file position. It's a
**selector** that picks which kernel object you want mapped:

| `offset` | constant (`std.os.linux`) | what you get | size to map |
|---|---|---|---|
| `0x0` | `IORING_OFF_SQ_RING` | SQ ring: head, tail, mask, entries, flags, dropped, index array | `sq_off.array + sq_entries * 4` |
| `0x8000000` | `IORING_OFF_CQ_RING` | CQ ring: head, tail, mask, entries, overflow, CQE array | `cq_off.cqes + cq_entries * 16` |
| `0x10000000` | `IORING_OFF_SQES` | the SQE array: `sq_entries` × 64-byte `io_uring_sqe` | `sq_entries * 64` |

Here's the kernel side, from `io_uring/io_uring.c` in v6.5 (newer kernels moved this
code to `io_uring/memmap.c`):

```c
// io_uring/io_uring.c: io_uring_validate_mmap_request(), paraphrased (v6.5)
switch (offset & IORING_OFF_MMAP_MASK) {
case IORING_OFF_SQ_RING:
case IORING_OFF_CQ_RING:
        ptr = ctx->rings;            /* both offsets: the SAME struct io_rings */
        break;
case IORING_OFF_SQES:
        ptr = ctx->sq_sqes;
        break;
/* ... IORING_OFF_PBUF_RING, which you'll meet in Project 3 ... */
default:
        return ERR_PTR(-EINVAL);
}
page = virt_to_head_page(ptr);
if (sz > page_size(page))            /* you can't map past the allocation */
        return ERR_PTR(-EINVAL);
```

`io_uring_mmap()` then `remap_pfn_range()`s those physical pages into your VMA. No
copy, no buffer, no double-buffering. Your virtual addresses and the kernel's point at
the same RAM.

Look at the first two `case` labels. On a modern kernel, the "SQ ring" and the "CQ
ring" are **one allocation**, `struct io_rings`. That's what `IORING_FEAT_SINGLE_MMAP`
(Linux 5.4) promises: "map `IORING_OFF_SQ_RING` once, big enough for both, and you have
both rings." Before 5.4 they were separate allocations and needed separate mappings.
That's why the protocol still has two offsets and your code still handles both cases.

### The real layout, byte by byte

Here is `struct io_rings`, from `include/linux/io_uring_types.h` (abridged):

```c
// include/linux/io_uring_types.h (v6.5, abridged)
struct io_uring {
        u32 head ____cacheline_aligned_in_smp;
        u32 tail ____cacheline_aligned_in_smp;
};

struct io_rings {
        struct io_uring sq, cq;
        u32 sq_ring_mask, cq_ring_mask;
        u32 sq_ring_entries, cq_ring_entries;
        u32 sq_dropped;
        atomic_t sq_flags;
        u32 cq_flags;
        u32 cq_overflow;
        struct io_uring_cqe cqes[] ____cacheline_aligned_in_smp;
};
```

`sq_off` and `cq_off` are nothing but `offsetof(struct io_rings, ...)`, filled in by
`io_uring_create()`. Lay the Stage 01 numbers (`xray params 8`, LinuxKit 6.5.11) over
that struct and you get the whole single mapping:

```diagram
 mmap(fd, IORING_OFF_SQ_RING)  ==  struct io_rings  (SINGLE_MMAP: one region for both rings)
 8 SQ entries, 16 CQ entries

 byte   ┌────────────────────────────────────────┐
    0   │ sq.head          kernel writes         │ ◄ sq_off.head          ┐
        │ (60 bytes padding)                     │                        │ one cache
   64   ├────────────────────────────────────────┤                        │ line each:
        │ sq.tail          YOU write             │ ◄ sq_off.tail          │ producer and
  128   ├────────────────────────────────────────┤                        │ consumer never
        │ cq.head          YOU write             │ ◄ cq_off.head          │ share a line
  192   ├────────────────────────────────────────┤                        │
        │ cq.tail          kernel writes         │ ◄ cq_off.tail          ┘
  256   ├────────────────────────────────────────┤
        │ sq_ring_mask     = 7                   │ ◄ sq_off.ring_mask     (256)
        │ cq_ring_mask     = 15                  │ ◄ cq_off.ring_mask     (260)
        │ sq_ring_entries  = 8                   │ ◄ sq_off.ring_entries  (264)
        │ cq_ring_entries  = 16                  │ ◄ cq_off.ring_entries  (268)
        │ sq_dropped                             │ ◄ sq_off.dropped       (272)
        │ sq_flags                               │ ◄ sq_off.flags         (276)
        │ cq_flags                               │ ◄ cq_off.flags         (280)
        │ cq_overflow                            │ ◄ cq_off.overflow      (284)
  288   ├────────────────────────────────────────┤
        │ (padding to the next cache line)       │
  320   ├────────────────────────────────────────┤
        │ cqes[0]   16 B: user_data, res, flags  │ ◄ cq_off.cqes
        │ cqes[1]                                │
        │   ...                                  │
        │ cqes[15]                               │
  576   ├────────────────────────────────────────┤ ◄ end of CQ ring  (cqRingSize = 576)
        │ sq_array[0..8]   u32 SQE indices       │ ◄ sq_off.array
  608   └────────────────────────────────────────┘ ◄ end of SQ ring  (sqRingSize = 608)

 mmap(fd, IORING_OFF_SQES)  (always its own mapping)

 byte   ┌──────────┬──────────┬──────────┬─────┬──────────┐
    0   │ sqes[0]  │ sqes[1]  │ sqes[2]  │ ... │ sqes[7]  │  8 × 64 B = 512
        └──────────┴──────────┴──────────┴─────┴──────────┘
```

Now the Stage 01 mystery is solved: **the SQ index array lives after the CQEs.** The
kernel sizes the allocation in `rings_size()`: `struct_size(rings, cqes, cq_entries)`,
rounded up to a cache line, and then the `u32` array. So
`sq_off.array = ALIGN(320 + 16 × cq_entries, 64)`:

| sq / cq entries | 320 + 16·cq | aligned | `sq_off.array` you saw |
|---|---|---|---|
| 1 / 2 | 352 | 384 | 384 |
| 4 / 8 | 448 | 448 | 448 |
| 8 / 16 | 576 | 576 | 576 |
| 4096 / 8192 | 131392 | 131392 | 131392 |

> [!INSIGHT]
> **Under the hood: why your two "ring sizes" overlap.** `sqRingSize` is "everything up
> to the end of the SQ array" and `cqRingSize` is "everything up to the end of the
> CQEs". Both are measured from the start of the *same* struct, so they aren't two
> regions laid end to end. They're two prefixes of one region. Under SINGLE_MMAP you
> map `max(sqRingSize, cqRingSize)` bytes once, and both rings are in it. On every
> kernel with this layout the SQ array comes last, so the max is `sqRingSize`. Take the
> max anyway: the ABI promises offsets, not an order, and with
> `IORING_SETUP_NO_SQARRAY` (below) there's no SQ array at the end at all. Also notice that `head`
> and `tail` each get a whole 64-byte cache line. You write SQ tail and CQ head; the
> kernel (possibly on another CPU) writes SQ head and CQ tail. If they shared a line,
> every store would bounce that line between cores ("false sharing"). Those 240 bytes
> of padding are a performance feature.

### Who writes what: two single-producer, single-consumer queues

Each ring has exactly one producer and one consumer, and each counter has exactly one
writer. That's why io_uring needs no locks in shared memory, only careful load and
store ordering (Stage 03).

```diagram
        SUBMISSION QUEUE                              COMPLETION QUEUE
   you produce, kernel consumes                 kernel produces, you consume

   you ──► sqes[i] = {op, fd, ...}              kernel ──► cqes[t & mask] = {user_data, res}
   you ──► array[tail & mask] = i               kernel ──► cq.tail += 1    (store-release)
   you ──► sq.tail += 1   (store-release)       you    ──► read cqes[head & mask]
   kernel ─► reads array, copies sqes[i]        you    ──► cq.head += 1    (store-release)
   kernel ─► sq.head += 1

   ┌───────────┬───────────┬───────────┐        ┌───────────┬───────────┬───────────┐
   │ field     │ written by│ read by   │        │ field     │ written by│ read by   │
   ├───────────┼───────────┼───────────┤        ├───────────┼───────────┼───────────┤
   │ sq.head   │ kernel    │ you       │        │ cq.head   │ you       │ kernel    │
   │ sq.tail   │ you       │ kernel    │        │ cq.tail   │ kernel    │ you       │
   │ sq_array  │ you       │ kernel    │        │ cqes[]    │ kernel    │ you       │
   │ sqes[]    │ you       │ kernel    │        │ overflow  │ kernel    │ you       │
   │ flags     │ kernel    │ you       │        │           │           │           │
   │ dropped   │ kernel    │ you       │        │           │           │           │
   └───────────┴───────────┴───────────┘        └───────────┴───────────┴───────────┘
```

Why share the counters at all, instead of having `io_uring_enter` return them? Because
then you can **see progress without a syscall.** You can check whether completions are
ready by loading `cq.tail`. With SQPOLL (Project 5) a kernel thread watches your
`sq.tail` and you never enter the kernel at all. The counters live in shared memory
*so that* the fast path is plain loads and stores.

This also tells you which fields are safe to cache. `ring_mask` and `ring_entries` are
written once by the kernel during setup and never again, so `Ring.init` reads them
**once** into plain `u32` fields. `head`, `tail`, `flags`, `dropped` and `overflow`
change under your feet, so you keep **pointers** to them. Look at the pre-declared
structs and you'll see exactly this split: `mask: u32` but `head: *u32`.

> [!NOTE]
> The kernel doesn't trust these shared fields either. It keeps its own private copies
> (`ctx->sq_entries`, `ctx->cached_sq_head`, `ctx->cached_cq_tail`) and uses the shared
> mask and entries only to *tell you* the values. Scribble `0xFFFFFFFF` over
> `sq_ring_mask` and you break only your own process. The kernel's indexing is
> unaffected. That's a general rule for kernel/user shared memory: the kernel reads
> anything userspace can write exactly once (`READ_ONCE`), validates it, and never
> believes it twice.

### The SQ indirection array: why there's a level of indirection

The CQ is simple: slot `t & mask` *is* the CQE. The SQ is not. Slot `tail & mask` of the
SQ ring holds a **`u32` index** into the separate SQE array:

```diagram
                    sq.head = 2                  sq.tail = 5
                        ▼                             ▼
 sq_array (in ring)  ┌─────┬─────┬─────┬─────┬─────┬─────┬─────┬─────┐
   slot:               0     1     2     3     4     5     6     7
   value:            │  ·  │  ·  │  6  │  1  │  6  │  ·  │  ·  │  ·  │
                     └─────┴─────┴──┬──┴──┬──┴──┬──┴─────┴─────┴─────┘
                                    │     │     └───────────────┐
                                    │     └──────┐              │
                                    ▼            ▼              ▼
 sqes (own mmap)     ┌──────┬──────┬──────┬──────┬──────┬──────┬──────┬──────┐
                     │ sqe0 │ sqe1 │ sqe2 │ sqe3 │ sqe4 │ sqe5 │ sqe6 │ sqe7 │
                     └──────┴──────┴──────┴──────┴──────┴──────┴──────┴──────┘
   the kernel will run sqes[6], then sqes[1], then sqes[6] again
```

When the kernel consumes an entry, it reads `sq_array[head & mask]` (with `READ_ONCE`),
and if that index is `>= sq_entries` it drops the entry and bumps `sq_dropped` (that's
what `dropped` counts). Otherwise it copies that SQE.

Why the extra hop? The original design (Jens Axboe, *Efficient IO with io_uring*)
decouples *where an SQE lives* from *when it's submitted*. An application can keep
SQEs in fixed slots tied to its own request objects, fill them in any order, and submit
them in a different order, or submit a pre-built SQE again, by writing just a 4-byte
index. In practice almost every program, liburing included, uses the **identity
mapping**, `array[i] = i`, and hands SQEs out in ring order. That's what you'll do. Fill
the array once in `init`, and from then on publishing an SQE is nothing but bumping
`sq.tail`:

```memstrip
slots: 8
used: 0-2
head: 0
tail: 3
```

(Identity mapping: slots 0..2 are pending and point at `sqes[0..2]`. No array writes
needed when you publish.)

The kernel developers eventually agreed the hop wasn't worth it. Linux 6.6 added
`IORING_SETUP_NO_SQARRAY` (it's in Zig's `std.os.linux`), which removes the array
entirely: SQ slot `tail & mask` simply *is* `sqes[tail & mask]`. Recent liburing
versions try it by default when the kernel supports it. We keep the array, because
seeing the indirection is the point, and because your code then works on 5.x kernels
too.

### From byte offsets to Zig pointers

`mmapShared` gives you a `sys.Region`, which is `[]align(std.heap.page_size_min) u8`.
Every field is `region.ptr + offset`. In Zig you get there in two steps:

1. `&region[off]` is a `*u8`. Indexing the slice also gives you a free bounds check in
   Debug builds, which matters (see the gotchas).
2. `@ptrCast(@alignCast(...))` re-types it as `*u32`, `[*]u32`, `[*]Sqe` or `[*]Cqe`.
   `@alignCast` checks at runtime that the address really is aligned for the target
   type, which every offset the kernel gives you is.

Then slice the many-pointers to their real lengths, `[0..sq_entries]` for the SQ array
and the SQEs and `[0..cq_entries]` for the CQEs, and you have bounds-checked views of
kernel memory. A small private helper (`fn u32At(region, off) *u32`) keeps `init`
readable. Nothing in `Ring` points *into* the `Ring` struct itself, only into the
mappings, so returning `Ring` by value is fine.

> [!NOTE]
> **`MAP_SHARED | MAP_POPULATE`, `PROT_READ | PROT_WRITE`.** In Zig 0.16 the `prot` and
> `flags` arguments of `linux.mmap` are packed structs, not integers:
> `.{ .READ = true, .WRITE = true }` and `.{ .TYPE = .SHARED, .POPULATE = true }`.
> `offset` is an `i64`. `MAP_POPULATE` pre-faults the page tables so the first touch on
> your hot path doesn't take a page fault. liburing passes the same flags.

### Cleanup, and why order (mostly) doesn't matter

Teardown is: unmap the SQEs, unmap the CQ region **only if it's a different mapping**,
unmap the SQ region, close the fd. Under SINGLE_MMAP `cq_region` is the very same slice
as `sq_region`, so a blind second `munmap` would unmap that address range twice. Today
that's a harmless no-op. In a program with other threads, the range could already
belong to a brand-new mapping by then, and you'd unmap someone else's memory.

> [!INSIGHT]
> **Under the hood: a mapping keeps the ring alive.** Each `mmap` of the ring fd takes
> a reference on the underlying `struct file`. The ring is torn down
> (`io_uring_release()` → `io_ring_ctx_wait_and_kill()`) only on the *final*
> `fput`, when the fd **and every mapping** are gone. So `close(fd)` before `munmap`
> doesn't free anything early, and the ring survives until the last `munmap`. The flip
> side: **leak a mapping and you leak the whole ring**, its kernel memory, its worker
> threads, all of it, even though the fd is closed. That's why `deinit` does unmap and
> close together, and why `init` needs an `errdefer` for every mapping that succeeded
> before a later step failed.

---

## Goal

Turn an fd into a fully usable `Ring`:

- `sys.mmapShared` / `sys.munmap`: map and unmap ring regions.
- `ring.sqRingSize` / `ring.cqRingSize`: how many bytes each ring needs.
- `Ring.init`: setup, map all three regions (or two, under SINGLE_MMAP), resolve every
  pointer, cache mask and entries, and fill the identity index array, all leak-free on
  every error path.
- `Ring.deinit`: unmap exactly what was mapped, close the fd.

When you're done, `./quest test 02` shows 14 green checks on top of stages 00 and 01.

---

## Your task

Implement these in order.

### 1. `mmapShared`: `projects/01-xray/src/sys.zig`

```zig
// src/sys.zig
pub fn mmapShared(fd: fd_t, len: usize, offset: u64) Error!Region
```

`mmap(null, len, PROT_READ|PROT_WRITE, MAP_SHARED|MAP_POPULATE, fd, offset)`. Unwrap the
result with your Stage 01 `unwrap` (an mmap failure is a `-errno` like any other), turn
the address into a `[*]align(std.heap.page_size_min) u8` and return `ptr[0..len]`.

Test: *mmapShared maps a ring region*: `region.len` is exactly `len`, the address is
page-aligned, and `*(region + sq_off.ring_entries) == 8` is visible through the mapping.

### 2. `munmap`: `src/sys.zig`

```zig
// src/sys.zig
pub fn munmap(region: Region) void
```

`linux.munmap(region.ptr, region.len)`, ignoring the result. There's nothing useful to
do if it fails during teardown.

### 3. `sqRingSize` and `cqRingSize`: `projects/01-xray/src/ring.zig`

```zig
// src/ring.zig
pub fn sqRingSize(p: *const Params) usize   // sq_off.array + sq_entries * @sizeOf(u32)
pub fn cqRingSize(p: *const Params) usize   // cq_off.cqes + cq_entries * @sizeOf(Cqe)
```

Do the arithmetic in `usize`, not `u32`. Test: *sqRingSize / cqRingSize follow the
offsets* compares against real params (8 entries: 608 and 576 on the Docker kernel).

### 4. `Ring.init`: `src/ring.zig`

```zig
// src/ring.zig
pub const InitOptions = struct { flags: u32 = 0, cq_entries: u32 = 0 };
pub fn init(entries: u32, opts: InitOptions) sys.Error!Ring
```

1. Zero an `io_uring_params`, copy `opts.flags` in. If `opts.cq_entries != 0`, also set
   `IORING_SETUP_CQSIZE` and `params.cq_entries`. Call `sys.setup`.
2. If `features & IORING_FEAT_SINGLE_MMAP`, map **once** at `IORING_OFF_SQ_RING` with
   `max(sqRingSize, cqRingSize)` bytes and set `cq_region = sq_region` (same slice).
   Otherwise map the SQ ring (`sqRingSize`) at `IORING_OFF_SQ_RING` and the CQ ring
   (`cqRingSize`) at `IORING_OFF_CQ_RING`.
3. Map the SQEs: `sq_entries * @sizeOf(Sqe)` bytes at `IORING_OFF_SQES`.
4. Resolve every pointer from `params.sq_off` / `params.cq_off`: `sq.head`, `sq.tail`,
   `sq.flags`, `sq.dropped`, `sq.array` (len `sq_entries`), `sq.sqes` (len `sq_entries`,
   the whole SQE region), `cq.head`, `cq.tail`, `cq.overflow`, `cq.cqes` (len
   `cq_entries`).
5. Read `ring_mask` and `ring_entries` **once** from each mapped ring into `mask` and
   `entries`.
6. Fill `sq.array` with the identity mapping, `array[i] = i`.
7. Keep the params in `ring.params`. `sqe_head`, `sqe_tail`, `enter_calls` and
   `observer` keep their defaults.
8. On any failure, undo everything that already succeeded (`errdefer`).

Tests:
- *Ring.init(8) maps the rings*: sq entries 8 / mask 7, cq 16 / 15, `array.len == 8`,
  `sqes.len == 8`, `cqes.len == 16`, `params.sq_entries == 8`, and `fd` is open.
- *head and tail start at zero*: all four shared counters, plus `sqe_head` / `sqe_tail`.
- *every pointer lands at its offset inside the mapped regions*: each pointer is exactly
  `base + offset`, `sq.sqes.ptr == sqe_region.ptr`, the arrays fit inside their regions,
  and `sqe_region.len >= 8 * 64`.
- *SINGLE_MMAP: the CQ ring shares the SQ mapping*: `cq_region.ptr == sq_region.ptr`
  and `len >= max(sqRingSize, cqRingSize)`.
- *the SQ index array starts as the identity mapping*: 16 entries, `array[i] == i`.
- *init honours cq_entries*: `init(4, .{ .cq_entries = 32 })` gives cq 32 / mask 31.
- *init propagates setup errors*: `init(0, .{})` gives `error.InvalidArgument`.

### 5. `Ring.deinit`: `src/ring.zig`

```zig
// src/ring.zig
pub fn deinit(self: *Ring) void
```

Unmap the SQE region, unmap the CQ region **only if `cq_region.ptr != sq_region.ptr`**,
unmap the SQ region, close the fd. Optionally finish with `self.* = undefined;` so a
use-after-deinit hits `0xaa` garbage in Debug instead of silently working.

Tests: *deinit closes the ring fd* (`fcntl(F_GETFD)` fails afterwards), *many rings
can be created and destroyed* (200 × `init(64)` / `deinit`), and three that check what
you can't see from the struct:

- *the kernel sees what you write through the mappings (MAP_SHARED)*: the test
  hand-writes a NOP into `sqes[0]`, stores `*sq.tail = 1`, and checks that the kernel
  reads `SqTail: 1` in `/proc/self/fdinfo/<fd>`. Then a raw `io_uring_enter` must
  consume it, and the CQE must show up in *your* `cq` mapping with the right
  `user_data`.
- *init + deinit leave no mappings behind*: the number of `io_uring` lines in
  `/proc/self/maps` must be back where it started after `deinit`.
- *deinit unmaps every region exactly once*: a forked child counts your `munmap` calls
  per region (a seccomp filter traps `munmap` on each region's address), so unmapping
  the aliased CQ region a second time is caught too.

> [!GOTCHA]
> **`MAP_PRIVATE` looks fine until you write.** A private mapping starts out showing the
> kernel's pages, so the tests that only *read* through the map (like the one that
> reads `ring_entries`) pass. But the first time *you* write (filling the identity
> array!), the kernel gives your process a private copy-on-write page. From then on
> your tail stores go into a copy the kernel never sees, and you stop seeing the
> kernel's head and tail updates. The MAP_SHARED test catches it:
>
> ```terminal
>   ✗ the kernel sees what you write through the mappings (MAP_SHARED)
>       you stored 1 into *ring.sq.tail, but the kernel still reads SqTail = 0 (from /proc/self/fdinfo/3)
>       hint: map the rings with MAP_SHARED. With MAP_PRIVATE your first write copies the page, so the kernel never sees your writes and stage 03's NOPs never run
> ```
>
> The kernel looked at *its* `sq.tail`, still 0, and found nothing to do. Use
> `.TYPE = .SHARED`.

> [!GOTCHA]
> **Under SINGLE_MMAP, map the bigger of the two sizes.** Map only `cqRingSize` and the
> SQ array (which lives *after* the CQEs) falls off the end of your region. Zig's slice
> bounds check catches it the moment you take `&sq_region[sq_off.array]`:
>
> ```terminal
>   ✗ Ring.init(8) maps the rings
>       panic: index out of bounds: index 576, len 576
> thread 1 panic: index out of bounds: index 576, len 576
> ```
>
> In C this would "work". The 576-byte request is rounded up to a whole page, so the
> store lands in mapped memory, and you'd ship a bug that bites on a kernel with a
> different layout. Indexing the slice instead of doing raw `ptr + off` arithmetic is
> what bought you that panic.

> [!GOTCHA]
> **Leaks and double unmaps don't crash, so the tests count.** 200 leaked rings fit
> comfortably in Docker's limits, and a second `munmap` of an already-unmapped address
> just returns 0. As you saw in the INSIGHT above, though, a leaked mapping keeps the
> whole ring alive. So the last two Stage 02 tests count instead. A `deinit` that only
> closes the fd gives:
>
> ```terminal
>   ✗ init + deinit leave no mappings behind
>       2 io_uring mapping(s) still in /proc/self/maps after deinit (416 before init, 418 while the ring was up)
>       hint: deinit must munmap sqe_region, sq_region and (when it is a separate mapping) cq_region, not just close the fd. A mapping keeps the ring's memory alive even after the fd is closed
>   ✗ deinit unmaps every region exactly once
>       deinit never unmapped sq_region (the address shared by the SQ and CQ rings), so that mapping leaks
>       hint: sys.munmap(self.sq_region) in deinit
> ```
>
> (416 is every mapping the earlier tests leaked.) A blind `munmap(cq_region)` under
> SINGLE_MMAP gives:
>
> ```terminal
>   ✗ deinit unmaps every region exactly once
>       deinit unmapped the SQ/CQ ring mapping twice
>       hint: with IORING_FEAT_SINGLE_MMAP, cq_region IS sq_region (same pointer). Unmap the CQ region only if cq_region.ptr != sq_region.ptr. A second munmap of that address silently unmaps whatever got mapped there in between (in a real program, another thread's memory)
> ```
>
> The rule to check by reading: every `mmapShared` in `init` needs a matching
> `errdefer` and a matching `munmap` in `deinit`, and the aliased CQ region needs
> exactly zero of each.

---

## Hints

### Hint 1 — Nudge: mmapShared

`std.os.linux.mmap` returns a raw `usize`, just like `io_uring_setup`. You already have
the function that turns that into either an error or an address. What's left is turning
an integer address into a typed, aligned slice.

### Hint 2 — Approach: mmapShared

Call `linux.mmap(null, len, prot, flags, fd, @intCast(offset))` with the packed-struct
`prot` and `flags` from the NOTE above. `try unwrap(rc)` gives the address. Then
`@ptrFromInt` into a `[*]align(std.heap.page_size_min) u8` (the alignment is in the
*type*, and mmap really does return page-aligned addresses), and slice `[0..len]`.
`munmap` is a one-liner over `region.ptr` and `region.len`.

### Hint 3 — Near-solution: mmapShared

```zig
// src/sys.zig
pub fn mmapShared(fd: fd_t, len: usize, offset: u64) Error!Region {
    const rc = linux.mmap(
        null,
        len,
        .{ /* read + write */ },
        .{ /* shared, populate */ },
        fd,
        @intCast(offset),
    );
    const addr = try unwrap(rc);
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
    return /* ? */;
}
```

### Hint 1 — Nudge: sqRingSize / cqRingSize

Each ring "ends" where its last array ends. You know where each array starts (an
offset) and how long it is (a count times an element size).

### Hint 2 — Approach: sqRingSize / cqRingSize

`@as(usize, p.sq_off.array) + @as(usize, p.sq_entries) * @sizeOf(u32)`, and the same
shape with `cq_off.cqes`, `cq_entries` and `@sizeOf(Cqe)`. The widening `@as(usize, ...)`
keeps the multiplication out of `u32`. With 32768 entries and a CQE32 ring you'd be
closer to the edge than you think.

### Hint 1 — Nudge: Ring.init

Think of `init` as a sequence of acquisitions, each with its own undo: fd, SQ mapping,
maybe a CQ mapping, SQE mapping. Zig has a keyword that registers an undo action right
after each acquisition and runs it only if a *later* step fails.

### Hint 2 — Approach: Ring.init

1. `var p = std.mem.zeroes(Params);`, apply `opts`, then
   `const fd = try sys.setup(entries, &p); errdefer sys.close(fd);`.
2. `const single = p.features & linux.IORING_FEAT_SINGLE_MMAP != 0;`. Compute both sizes,
   and under `single` use the max for the SQ mapping.
3. Map the SQ ring, then `errdefer sys.munmap(sq_region);`.
4. `const cq_region = if (single) sq_region else try sys.mmapShared(...)`, then
   `errdefer if (!single) sys.munmap(cq_region);`.
5. Map the SQE region. It's the last fallible step, so it needs no `errdefer`. Nothing
   after it can fail.
6. Write a helper `fn u32At(region: sys.Region, off: u32) *u32` that does
   `@ptrCast(@alignCast(&region[off]))`. Use it for head, tail, flags, dropped and
   overflow, and dereference it (`.*`) for mask and entries.
7. For the arrays, make many-pointers the same way (`[*]u32` at `sq_off.array`,
   `[*]Cqe` at `cq_off.cqes`, `[*]Sqe` at the start of the SQE region) and slice them.
8. Build the `Ring` literal, run `for (ring.sq.array, 0..) |*slot, i| slot.* = @intCast(i);`,
   and return it.

Note that `cq_off` pointers are resolved against `cq_region`, not `sq_region`, even
though they're the same thing under SINGLE_MMAP. Then the non-SINGLE_MMAP path is
correct for free.

### Hint 3 — Near-solution: Ring.init

```zig
// src/ring.zig
pub fn init(entries: u32, opts: InitOptions) sys.Error!Ring {
    var p = std.mem.zeroes(Params);
    p.flags = opts.flags;
    if (opts.cq_entries != 0) { /* CQSIZE flag + p.cq_entries */ }
    const fd = try sys.setup(entries, &p);
    errdefer sys.close(fd);

    const single = p.features & linux.IORING_FEAT_SINGLE_MMAP != 0;
    var sq_size = sqRingSize(&p);
    const cq_size = cqRingSize(&p);
    if (single) sq_size = @max(sq_size, cq_size);

    const sq_region = try sys.mmapShared(fd, sq_size, linux.IORING_OFF_SQ_RING);
    errdefer sys.munmap(sq_region);
    const cq_region = if (single) sq_region else /* map CQ ring */;
    errdefer /* only if we really mapped it */;
    const sqe_region = try sys.mmapShared(fd, /* bytes */, linux.IORING_OFF_SQES);

    const so = p.sq_off;
    const co = p.cq_off;
    const array_ptr: [*]u32 = @ptrCast(@alignCast(&sq_region[so.array]));
    // ... sqes_ptr from sqe_region.ptr, cqes_ptr from &cq_region[co.cqes]

    const ring: Ring = .{
        .fd = fd,
        .params = p,
        .sq = .{
            .head = u32At(sq_region, so.head),
            .mask = u32At(sq_region, so.ring_mask).*,
            // ... tail, entries, flags, dropped, array, sqes
        },
        .cq = .{ /* head, tail, mask, entries, overflow, cqes, all from cq_region */ },
        .sq_region = sq_region,
        .cq_region = cq_region,
        .sqe_region = sqe_region,
    };
    // identity-fill ring.sq.array
    return ring;
}
```

### Hint 1 — Nudge: Ring.deinit

Undo `init` in reverse order. One of the three regions might not be its own mapping.

### Hint 2 — Approach: Ring.deinit

`munmap` the SQE region. `if (self.cq_region.ptr != self.sq_region.ptr)` `munmap` the CQ
region. `munmap` the SQ region. `sys.close(self.fd)`. Then `self.* = undefined;`. Compare
`.ptr`, not the slices: slices aren't comparable with `==` in Zig, and pointer identity
is exactly the question "is this the same mapping?".

---

## Checkpoint

```terminal
$ ./quest test 02
```

**Before you start**, with Stage 01 done, you'll see:

```terminal
── stage 02 — Mapping the rings ──
  ✗ sqRingSize / cqRingSize follow the offsets
      TODO(stage 02): ring.sqRingSize: sq_off.array + sq_entries * 4
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.


Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✗ stage 02 — Mapping the rings

Stage 02 needs work. Fix it and run ./quest test 02 again.
```

**When everything works:**

```terminal
Proxy Quest · 01-xray · stages 00..02 · docker (aarch64-linux-musl)

building test binaries...

── stage 00 — Zig 0.16 catch-up ──
  ✓ writeBanner prints the exact banner line
  ✓ writeBanner does not pad two-digit stages further
  ✓ writeReport numbers lines and flushes them to the sink
  ✓ writeReport with a tiny buffer still delivers every byte
  ✓ writeReport with no lines
  ✓ parsePorts parses a clean list
  ✓ parsePorts trims whitespace and skips empty items
  ✓ parsePorts of an empty string is an empty slice
  ✓ parsePorts rejects bad ports without leaking

  9 passed, 0 skipped, 0 failed

── stage 01 — Hello, ring fd ──
  ✓ errnoOf: success values decode to 0
  ✓ errnoOf: -errno values decode to the errno
  ✓ unwrap passes results through and maps errnos to errors
  ✓ setup(8) returns a ring fd and fills in params
  ✓ setup rounds entries up to a power of two
  ✓ setup(0) fails with error.InvalidArgument
  ✓ IORING_SETUP_CQSIZE picks the CQ size
  ✓ the kernel has the features later stages rely on
  ✓ writeParams prints the exact summary
  ✓ writeParams: flags in hex, no features, unknown bits
  ✓ writeParams on a real ring
  ✓ enter with nothing to do returns 0

  12 passed, 0 skipped, 0 failed

── stage 02 — Mapping the rings ──
  ✓ sqRingSize / cqRingSize follow the offsets
  ✓ mmapShared maps a ring region
  ✓ Ring.init(8) maps the rings
  ✓ head and tail start at zero
  ✓ every pointer lands at its offset inside the mapped regions
  ✓ SINGLE_MMAP: the CQ ring shares the SQ mapping
  ✓ the SQ index array starts as the identity mapping
  ✓ init honours cq_entries
  ✓ init propagates setup errors
  ✓ deinit closes the ring fd
  ✓ many rings can be created and destroyed
  ✓ the kernel sees what you write through the mappings (MAP_SHARED)
  ✓ init + deinit leave no mappings behind
  ✓ deinit unmaps every region exactly once

  14 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings

All stages up to 02 pass. Next: ./quest test 03
```

No new CLI subcommand this time. `xray nop` arrives once your ring can submit in
Stage 03. If you want to see your mapping with your own eyes, that's the first stretch
goal.

---

## Stretch goal

Optional and untested. Keep `./quest test 02` green.

1. **Hexdump the ring.** In a scratch program run under `./quest shell`, `Ring.init(8)`
   and dump the first `sqRingSize` bytes of `sq_region` as 16 bytes per line. Find
   `07 00 00 00` at 256 (sq mask), `0f 00 00 00` at 260 (cq mask), `08` at 264, `10` at
   268, and your identity array `00 01 02 ... 07` (as `u32`s) at 576.
2. **Find your mappings in `/proc/self/maps`.** Print the lines that mention `io_uring`
   while a ring is alive. How many mappings does a SINGLE_MMAP ring have, and how big
   are they after page rounding? Compare `init(8)` with `init(4096)`. When does the ring
   region spill past one page?
3. **Exercise the old path.** Temporarily pretend SINGLE_MMAP is absent (treat `single`
   as `false`) and run the tests. The SINGLE_MMAP test fails, as it should, and
   everything else must still pass with two separate mappings. Then
   print both region addresses: they differ, yet `cq.head` and `sq.head` live in the same
   kernel `struct io_rings`. Write a value through `cq_region` at `cq_off.head` and read
   it back through `sq_region` at the same offset. Restore the real check afterwards.
4. **Try `IORING_SETUP_NO_SQARRAY`.** On a 6.6+ kernel (Docker Desktop's 6.5 will say
   `InvalidArgument`, which is itself a useful lesson in feature-probing), create a ring
   with that flag and see what `sq_off.array` and `sqRingSize` look like. Your `init`
   would need a branch: no array to resolve and no identity fill.

---

## Further reading

- **Man pages**: `io_uring_setup(2)` (the mmap offsets, `IORING_FEAT_SINGLE_MMAP`, and
  C snippets mapping all three regions), `io_uring(7)` (the shared-memory model, who
  writes which counter, and a complete example program), `mmap(2)` (`MAP_SHARED` vs `MAP_PRIVATE`,
  `MAP_POPULATE`), `munmap(2)`, `proc_pid_maps(5)`.
- **Kernel source** (https://elixir.bootlin.com/linux/v6.5/source):
  - `include/linux/io_uring_types.h`: `struct io_uring`, `struct io_rings` (the layout
    diagram above), `struct io_ring_ctx` (`rings`, `sq_array`, `sq_sqes`,
    `cached_sq_head`, `cached_cq_tail`)
  - `io_uring/io_uring.c`: `rings_size()` (why the SQ array follows the CQEs),
    `io_allocate_scq_urings()`, `io_uring_create()` (the `sq_off`/`cq_off` fill-in),
    `io_uring_validate_mmap_request()` and `io_uring_mmap()` (the offset switch),
    `io_get_sqe()` (the indirection array read, and `sq_dropped`), `io_uring_release()`
    and `io_ring_ctx_wait_and_kill()` (teardown on the last reference)
  - `io_uring/memmap.c` (6.10+): where the mmap code lives on newer kernels
  - `include/uapi/linux/io_uring.h`: `IORING_OFF_*`, `struct io_sqring_offsets`,
    `struct io_cqring_offsets`, `IORING_SETUP_NO_SQARRAY`
- **liburing** (https://github.com/axboe/liburing), `src/setup.c`: `io_uring_mmap()` and
  `io_uring_setup_ring_pointers()` do exactly what your `Ring.init` does, in C, and
  `io_uring_unmap_rings()` has the same "don't unmap the CQ twice" check as your `deinit`.
- **Jens Axboe, "Efficient IO with io_uring"** (https://kernel.dk/io_uring.pdf): the
  sections on ring setup and the SQ index array.
- **Zig std** (`/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux.zig`): `mmap`,
  `munmap`, `PROT`, `MAP`, `IORING_OFF_SQ_RING` / `IORING_OFF_CQ_RING` /
  `IORING_OFF_SQES`, `io_uring_cqe`. Also `linux/io_uring_sqe.zig` for the 64-byte SQE.
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 02 contract),
  `projects/01-xray/tests/stage02.zig`, and the doc comments on `SubmissionQueue` and
  `CompletionQueue` in `projects/01-xray/src/ring.zig`.
