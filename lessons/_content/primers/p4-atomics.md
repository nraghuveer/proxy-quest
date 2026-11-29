---
id: primers/p4
title: Atomics & the memory model
slug: atomics
estimated_time: 25 min
concepts:
  - "@atomicLoad / @atomicStore / @atomicRmw"
  - std.atomic.Value
  - acquire / release
  - happens-before
  - x86 TSO vs arm64
  - false sharing
used_in_stages:
  - 01-xray/03
  - 01-xray/04
  - 01-xray/08
---

# Atomics & the memory model

In stage 03 you'll write an SQE into shared memory and then bump a counter, and a kernel thread *on another CPU core* will see the counter, read your SQE and run it. Stage 03's spec says: **release** on the SQ tail store, **acquire** on the CQ tail load. This primer explains why it's exactly those two, what goes wrong without them, and why your arm64 Mac is a better place to learn this than an x86 laptop.

The running example is a single-producer/single-consumer (SPSC) ring buffer, which is io_uring's SQ and CQ in miniature. You'll also run two real **litmus tests** that catch your CPU reordering memory operations.

```sh
cd lessons/_content/primers/examples
zig test p4_atomics.zig
zig run -OReleaseFast p4_litmus.zig        # store buffering
zig run -OReleaseFast p4_litmus_mp.zig     # message passing (arm64 shows reordering)
zig run -OReleaseFast p4_false_sharing.zig
```

## TL;DR

- Without atomics, **the compiler and the CPU can both reorder** your memory accesses, and a plain read racing with a plain write is undefined behaviour. Atomics give you indivisible accesses *plus* ordering guarantees.
- **release** (on a store) means "everything I wrote before this is visible to whoever *acquires* this value". **acquire** (on a load) means "nothing after this may happen before it". A release store read by an acquire load creates a **happens-before** edge.
- SPSC ring: the producer writes the slot with plain stores, then does a `release` store of `tail`. The consumer does an `acquire` load of `tail`, then reads the slot. The mirror image (`release` on `head` after reading, `acquire` on `head` before writing) stops the producer from overwriting a slot that's still being read. io_uring is two of these rings.
- **x86 is TSO**: the hardware already keeps almost everything in order except store→load, so acquire and release cost nothing and broken code often *works*. **arm64 is weakly ordered**: monotonic accesses really do get reordered. On an M-series Mac the message-passing test below catches it dozens of times per 500k runs.
- Variables written by different cores should sit on **different cache lines** (`align(std.atomic.cache_line)`, which is 128 on aarch64 and x86_64 in Zig 0.16). Otherwise you get false sharing, about 5× slower in the benchmark below.

## What can go wrong without atomics

Look at a producer and consumer with plain variables:

```text
// producer                     // consumer
slot = 42;                      while (tail == 0) {}   // spin
tail = 1;                       use(slot);
```

There are three separate ways this breaks:

1. **The compiler reorders.** The two producer stores go to different addresses with no dependency between them, so the optimizer may emit them in either order. On the consumer side it may **hoist** the `tail` load out of the loop. Nothing in the loop writes `tail`, so as far as the optimizer knows it can't change, and the loop never ends.
2. **The CPU reorders.** Even if the instructions are in order, a weakly ordered core (arm64) can make the `tail` store visible to other cores *before* the `slot` store, or satisfy the consumer's `slot` load *before* its `tail` load.
3. **Data races are UB.** In Zig's model (inherited from C11/LLVM), a non-atomic access that races with a write is undefined behaviour. Even "it's just a u32, it can't tear" is not something you're allowed to rely on.

Atomic operations fix all three: they're indivisible, the compiler won't remove or merge them, and the **ordering** you specify limits how *other* memory accesses can move around them.

## The toolbox

```zig
// examples/p4_atomics.zig
var x: u32 = 0;
@atomicStore(u32, &x, 5, .release);
_ = @atomicLoad(u32, &x, .acquire); // 5

const old = @atomicRmw(u32, &x, .Add, 3, .monotonic); // returns the OLD value (5); x is now 8

// cmpxchg returns null on success, the current value on failure.
@cmpxchgStrong(u32, &x, 8, 100, .acq_rel, .monotonic); // null: x == 100
@cmpxchgStrong(u32, &x, 8, 200, .acq_rel, .monotonic); // 100: failed, x unchanged
```

- `@atomicRmw` ops: `.Xchg`, `.Add`, `.Sub`, `.And`, `.Nand`, `.Or`, `.Xor`, `.Max`, `.Min` (see `std.builtin.AtomicRmwOp`).
- `@cmpxchgWeak` may fail **spuriously** (it's allowed to report failure even when the value matched). On arm64 without LSE atomics it compiles to an LL/SC pair (`ldaxr`/`stlxr`) that can lose its reservation. Use it in a loop:

```zig
// examples/p4_atomics.zig
/// The classic CAS loop: atomically apply any function.
fn atomicSaturatingInc(p: *u32, limit: u32) bool {
    var cur = @atomicLoad(u32, p, .monotonic);
    while (cur < limit) {
        cur = @cmpxchgWeak(u32, p, cur, cur + 1, .monotonic, .monotonic) orelse return true;
    }
    return false;
}
```

- **No `@fence`.** Zig 0.16 has no standalone fence builtin (`error: invalid builtin function: '@fence'`). You put the ordering on the operation itself, which is almost always clearer anyway.

### `std.atomic.Value(T)`

A thin `extern struct { raw: T }` wrapper whose methods are the builtins. It's nice because plain access becomes awkward (`v.raw`), so you can't *accidentally* do a non-atomic read:

```zig
// examples/p4_atomics.zig
var v: std.atomic.Value(u64) = .init(0);
_ = v.fetchAdd(10, .monotonic);
v.store(v.load(.monotonic) * 2, .monotonic); // NOT atomic as a whole: fine single-threaded
_ = v.swap(0, .acq_rel); // 20
```

The io_uring head and tail are kernel-defined `u32`s inside a mapping, and your `SubmissionQueue` holds them as `head: *u32`. So in `ring.zig` you'll use the builtins directly on those pointers. Use `Value` for your own shared state.

## The orderings

`std.builtin.AtomicOrder` has six members. From weakest to strongest:

| Ordering | Allowed on | Guarantees | C++ name |
|---|---|---|---|
| `.unordered` | load, store | no tearing, nothing else | (LLVM only) |
| `.monotonic` | all | atomic, and a single total order *for this one variable* | `relaxed` |
| `.acquire` | load, RMW | later reads/writes can't move **before** it | `acquire` |
| `.release` | store, RMW | earlier reads/writes can't move **after** it | `release` |
| `.acq_rel` | RMW | both | `acq_rel` |
| `.seq_cst` | all | acq/rel **plus** one global order of all seq_cst ops | `seq_cst` |

The compiler checks the combinations: `@atomicStore` with `.acquire` gives `error: @atomicStore atomic ordering must not be acquire or acq_rel`, and `@atomicLoad` with `.release` is rejected the same way. A store has nothing "after it" to keep from moving up, and a load has nothing "before it" to publish.

The picture to keep in your head is **one-way barriers**:

```diagram
          ───── program order ────▶

   ... a ... b ...  [RELEASE store X]  ... c ...
   a, b may NOT sink below it ▲         c MAY move up above it
                                        (release is a "roach motel": things can check in, not out)

   ... d ...  [ACQUIRE load X]  ... e ... f ...
   d MAY move down below it         e, f may NOT float above it ▼
```

### Happens-before

The key rule:

> If thread A does a **release** store to X, and thread B does an **acquire** load from X that **reads the value A stored**, then everything A did before the store *happens-before* everything B does after the load.

```diagram
   Thread A (producer)                       Thread B (consumer)
   ───────────────────                       ───────────────────
   data = {1,2,3,4}          (1)
          │ sequenced-before
          ▼
   ready.store(true, .release) (2) ──── synchronizes-with ────▶ ready.load(.acquire) == true (3)
                                                                       │ sequenced-before
                                                                       ▼
                                                                sum = data[0]+…+data[3]   (4)

   (1) → (2) → (3) → (4)   so (1) happens-before (4): B must see {1,2,3,4}. sum == 10, always.
```

```zig
// examples/p4_atomics.zig
const Mailbox = struct {
    data: [4]u64 = .{ 0, 0, 0, 0 }, // plain, non-atomic memory
    ready: std.atomic.Value(bool) = .init(false),
};

fn sender(m: *Mailbox) void {
    m.data = .{ 1, 2, 3, 4 }; // (1) plain writes
    m.ready.store(true, .release); // (2) publish
}

fn receiver(m: *Mailbox, out: *u64) void {
    while (!m.ready.load(.acquire)) std.atomic.spinLoopHint(); // (3) acquire
    out.* = m.data[0] + m.data[1] + m.data[2] + m.data[3]; // (4) guaranteed to see (1)
}
```

Two important details:

- The payload (`data`) is **not** atomic. The release/acquire pair on the *flag* is what makes the plain accesses safe. That's the whole point: one atomic pair protects any amount of plain data, and this is exactly how an SQE (64 plain bytes) gets protected by one `u32` tail.
- The edge only exists if B **reads the value A wrote** (or a later one). An acquire load that sees the old value synchronizes with nothing.

## The SPSC ring: io_uring in miniature

```zig
// examples/p4_atomics.zig
pub fn SpscRing(comptime T: type, comptime capacity: u32) type {
    std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        const mask = capacity - 1;

        // Each index on its own cache line: the producer hammers `tail`, the
        // consumer hammers `head`. Sharing a line would ping-pong it between cores.
        head: u32 align(std.atomic.cache_line) = 0, // written by consumer only
        tail: u32 align(std.atomic.cache_line) = 0, // written by producer only
        slots: [capacity]T align(std.atomic.cache_line) = undefined,

        /// Producer side (think: you, filling SQEs).
        pub fn push(self: *Self, item: T) bool {
            const tail = self.tail; // our own variable: a plain read is fine
            const head = @atomicLoad(u32, &self.head, .acquire); // (A) see consumer's frees
            if (tail -% head == capacity) return false; // full
            self.slots[tail & mask] = item; // (B) plain write of the payload
            @atomicStore(u32, &self.tail, tail +% 1, .release); // (C) publish (B)
            return true;
        }

        /// Consumer side (think: the kernel reading SQEs, or you reading CQEs).
        pub fn pop(self: *Self) ?T {
            const head = self.head; // our own variable
            const tail = @atomicLoad(u32, &self.tail, .acquire); // (D) pairs with (C)
            if (tail == head) return null; // empty
            const item = self.slots[head & mask]; // (E) guaranteed to see (B)
            @atomicStore(u32, &self.head, head +% 1, .release); // (F) slot may be reused, pairs with (A)
            return item;
        }
    };
}
```

There are two happens-before edges, one in each direction:

```diagram
        PRODUCER                                            CONSUMER
   ┌─────────────────────────┐                      ┌─────────────────────────┐
   │ (A) head ← load.acquire ◀──────────────────────┤ (F) head.store.release  │  "I'm done reading
   │      │                  │   edge 2: free slot  │      ▲                  │   slot h, reuse it"
   │      ▼                  │                      │      │                  │
   │ (B) slots[t & mask] = x │                      │ (E) x = slots[h & mask] │
   │      │                  │                      │      ▲                  │
   │      ▼                  │   edge 1: publish    │      │                  │
   │ (C) tail.store.release  ├──────────────────────▶ (D) tail ← load.acquire │  "slot t is ready,
   └─────────────────────────┘                      └─────────────────────────┘   read it"

   edge 1 (C→D): the consumer's read (E) sees the producer's write (B).
   edge 2 (F→A): the producer's next write into that slot (B') can't clobber the read (E).
```

Each edge needs **both** ends. Make (C) `.monotonic` and the CPU may publish the tail before the slot. Make (D) `.monotonic` and the consumer's CPU may load the slot *before* the tail, getting stale data even though the tail looks fine. Edge 2 is easy to forget, because the bug only shows when the ring is **full** and the producer wraps onto a slot the consumer is still copying out.

The test pushes a million sequential numbers through a 256-slot ring between two threads and checks that they arrive in order:

```zig
// examples/p4_atomics.zig
test "SpscRing: a million items across two threads, in order" {
    const r = try testing.allocator.create(SpscRing(u64, 256));
    defer testing.allocator.destroy(r);
    r.* = .{};
    var ok = false;
    const c = try std.Thread.spawn(.{}, consumer, .{ r, &ok });
    const p = try std.Thread.spawn(.{}, producer, .{r});
    p.join();
    c.join();
    try testing.expect(ok);
}
```

### Free-running counters

`head` and `tail` are **never masked when stored**. They count forever and wrap at 2³², and only the *index* is masked (`tail & mask`). Wrapping subtraction (`tail -% head`) still gives the right occupancy across the wrap:

```zig
// examples/p4_atomics.zig
var r: SpscRing(u8, 8) = .{ .head = std.math.maxInt(u32) - 2, .tail = std.math.maxInt(u32) - 2 };
for (0..6) |i| try testing.expect(r.push(@intCast(i)));
try testing.expect(r.tail < r.head); // tail wrapped past 0, head hasn't
try testing.expectEqual(@as(u32, 6), r.tail -% r.head);
```

If you stored masked indices, `head == tail` would mean both "empty" and "full". With free-running counters, empty is `tail -% head == 0` and full is `tail -% head == capacity`. That only works because capacity is a power of two that divides 2³², which is why io_uring rounds `entries` up to a power of two (stage 01). The stage 03 test "1000 NOPs through a 4-entry ring" catches masked stores.

## Mapping it onto io_uring

io_uring is two SPSC rings with the roles swapped:

```diagram
                    SQ ring (you → kernel)                  CQ ring (kernel → you)
                ┌───────────────────────────┐          ┌───────────────────────────┐
   producer     │ YOU                       │          │ KERNEL                    │
                │  getSqe:  head ← acquire  │  (A)     │  smp_load_acquire(head)   │
                │  write SQE fields (plain) │  (B)     │  write CQE                │
                │  flushSq: tail → release  │  (C)     │  smp_store_release(tail)  │
                ├───────────────────────────┤          ├───────────────────────────┤
   consumer     │ KERNEL                    │          │ YOU                       │
                │  smp_load_acquire(tail)   │  (D)     │  peekCqe: tail ← acquire  │
                │  read SQE                 │  (E)     │  read CQE (plain)         │
                │  smp_store_release(head)  │  (F)     │  cqAdvance: head → release│
                └───────────────────────────┘          └───────────────────────────┘
```

So the stage 03/04 orderings follow directly from the SPSC ring:

| Your code | Ordering | Why |
|---|---|---|
| `flushSq`: store `sq.tail` | **release** | the kernel must see fully written SQEs (and the `array` entries) before it sees the new tail |
| `getSqe`, `sqPending`: load `sq.head` | **acquire** | the kernel has finished reading the SQEs before the slot that you're about to overwrite is reported as free |
| `peekCqe`, `cqReady`: load `cq.tail` | **acquire** | your CQE reads can't be satisfied before you've seen the tail that covers them |
| `cqAdvance`: store `cq.head` | **release** | your CQE reads complete before the kernel is told it can reuse those slots |
| `cqOverflowFlag`: load `sq.flags` | **acquire** | the kernel's flag update is published the same way |
| `sample()` (stage 08) | **acquire** loads only | a read-only snapshot; it may be slightly stale, which is fine for a dashboard |

Why not just use `.seq_cst` everywhere? It would be correct but slower (on x86 a seq_cst store is an `xchg`, a full barrier), and it hides *which* edges matter. Here the only cross-thread communication is these one-directional handoffs, which is the textbook release/acquire case.

> [!NOTE]
> Stage 03's spec admits the orderings are "not testable": the bug is a rare timing window. On x86 the hardware never shows it. On arm64 it's rare in this workload because the kernel only reads your tail after you've made an `io_uring_enter` syscall, thousands of cycles later, by which time your stores have long since become visible. The timing hides the bug. It doesn't fix it. It becomes real in Project 5 with **SQPOLL**, where a kernel thread polls your tail *without* any syscall. There, the "does the kernel need waking" check (store tail, then load `IORING_SQ_NEED_WAKEUP`) is a store→load pattern that even release/acquire doesn't cover. liburing uses a full barrier at that point. See the store-buffering test below.

## Your hardware: x86 TSO vs arm64

**x86-64 is TSO (Total Store Order).** Each core writes through a FIFO store buffer, and the only reordering other cores can observe is **a store followed by a load to a different address** (the load can complete while the store is still buffered). Load→load, store→store and load→store all stay in order. So acquire and release are free on x86, both compiling to plain `mov`. That also means a missing acquire or release on x86 is *only* a compiler-reordering bug, which often doesn't show up.

**arm64 is weakly ordered.** Without barriers, the hardware may reorder *any* pair of independent accesses. Acquire and release become real instructions.

Here's what Zig 0.16 emits for each ordering (`zig build-obj -OReleaseFast -femit-asm`, checked on this machine):

| Operation | x86_64 | aarch64 (Apple M, macOS target) | aarch64-linux (baseline CPU) |
|---|---|---|---|
| load `.monotonic` | `mov` | `ldr` | `ldr` |
| load `.acquire` | `mov` | `ldapr` | `ldar` |
| load `.seq_cst` | `mov` | `ldar` | `ldar` |
| store `.monotonic` | `mov` | `str` | `str` |
| store `.release` | `mov` | `stlr` | `stlr` |
| store `.seq_cst` | **`xchg`** | `stlr` | `stlr` |
| `fetchAdd` | `lock xadd` | `ldadd` / `ldaddal` | `ldxr`/`stxr` loop (LL/SC) |

`ldapr` (load-acquire, RCpc, from ARMv8.3) is slightly weaker than `ldar` and is enough for acquire. The baseline `aarch64-linux-musl` target can't assume ARMv8.3 or LSE atomics, so it uses `ldar` and LL/SC loops. Pass `-Dcpu=apple_m1` (or `native`) to get the newer instructions.

### Litmus test 1: message passing (arm64 only)

```text
  thread A: data = 1; flag = 1          thread B: r1 = flag; r2 = data
  forbidden by release/acquire:  r1 == 1 and r2 == 0   ("saw the flag, not the data")
```

`p4_litmus_mp.zig` runs this 500,000 times with all-`.monotonic` accesses, then with release on the flag store and acquire on the flag load. On an Apple M-series Mac:

```text
$ zig run -OReleaseFast p4_litmus_mp.zig
monotonic:       saw flag but not data in 134 of 500000 runs
release/acquire: saw flag but not data in 0 of 500000 runs
```

(Three runs gave 134, 29 and 161, and always 0 with release/acquire.) The generated asm for the monotonic thread A is `str data; str flag`, in program order. **The compiler didn't reorder anything. Your CPU did.** On an x86 machine the first line would say 0, because TSO forbids store→store and load→load reordering. This is exactly the SQE-before-tail bug, caught in the act.

### Litmus test 2: store buffering (everyone, including x86)

```text
  thread A: x = 1; r1 = y               thread B: y = 1; r2 = x
  can both r1 and r2 be 0?
```

Intuitively no, since *someone* stored first. But each core's store can sit in its own store buffer while its load runs ahead, which is exactly the one reordering TSO allows. Release/acquire doesn't forbid it either (a release store followed by an acquire load to a *different* address can be reordered). Only `.seq_cst` on all four accesses does:

```text
$ zig run -OReleaseFast p4_litmus.zig
release/acquire: r1 == r2 == 0 in 181059 of 200000 runs
seq_cst:         r1 == r2 == 0 in 0 of 200000 runs
```

That's the SQPOLL wake-up race from the note above: "I published my tail, now let me check whether the kernel thread is asleep" against "I'm going to sleep, let me check whether there's a new tail". Patterns like that, Dekker-style mutual exclusion, and "I set my flag, then I check yours" are what `.seq_cst` is for.

> [!INSIGHT]
> Your Mac is a better place to *learn* memory ordering than an x86 box, because it actually reorders. The course's tests run in an aarch64 Linux VM on that same Apple silicon, so a missing `.release` has a real (if small) chance of biting you. Get the orderings right because you understand the edges, not because the tests pass.

## What the compiler may do (even on x86)

Independent of the hardware, the optimizer assumes single-threaded semantics for non-atomic memory. In practice it may:

- **Reorder** plain loads and stores to different addresses.
- **Hoist** a plain load out of a loop (`while (flag == 0) {}` becomes `if (flag == 0) while (true) {}`).
- **Merge** repeated stores (`x = 1; x = 2;` becomes `x = 2;`), or **invent** loads (re-read a variable instead of keeping it in a register).
- Move plain accesses *across* atomics, but only in the directions the ordering allows (the one-way barriers above). `.monotonic` atomics don't restrict the surrounding plain accesses at all.

What it may **not** do: remove or merge atomic operations in ways that change observable behaviour, or move accesses across an acquire or release in the forbidden direction. That's why `ring.zig` reads `sq.tail` (your own counter) plainly but must read `sq.head` (the kernel's) with `@atomicLoad`.

## Cache lines and false sharing

Cores keep caches coherent at **cache-line** granularity. When two cores write to *different* variables that share a line, each write invalidates the other core's copy, and the line bounces back and forth. Nothing is logically shared, but you pay as if it were.

```diagram
  Shared (a and b 8 bytes apart)              Padded (align(std.atomic.cache_line))
  ┌──────────── one 128-byte line ───────┐     ┌──── line 0 ────┐ ┌──── line 1 ────┐
  │ a │ b │                              │     │ a │            │ │ b │            │
  └───▲───▲──────────────────────────────┘     └───▲────────────┘ └───▲────────────┘
      │   │   every fetchAdd steals the line       │                  │   each core keeps
   core 0  core 1                                core 0            core 1   its own line
```

```zig
// examples/p4_false_sharing.zig
const Shared = struct {
    a: std.atomic.Value(u64) = .init(0), // a and b sit 8 bytes apart:
    b: std.atomic.Value(u64) = .init(0), // same cache line
};

const Padded = struct {
    a: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    b: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
};
```

Two threads, 20 million `fetchAdd`s each:

```text
$ zig run -OReleaseFast p4_false_sharing.zig
cache_line = 128 bytes; offset of b: shared 8, padded 128
same line:      231 ms
separate lines: 43 ms
```

About **5× slower** for identical work. `std.atomic.cache_line` is a comptime constant per target. For aarch64 *and* x86_64 Zig chooses **128**: Apple's big cores use 128-byte lines, and Intel's spatial prefetcher pulls in adjacent pairs of 64-byte lines (see the comments in `cacheLineForCpu` in `std/atomic.zig`).

The kernel does the same for io_uring. Stage 01's output shows `sq_off: head=0 tail=64` and `cq_off: head=128 tail=192`: the field you write (SQ tail, CQ head) and the field the kernel writes (SQ head, CQ tail) are on separate 64-byte lines. Your `SpscRing` does the same with `align(std.atomic.cache_line)`.

## Try it

### Exercise 1: batch publishing

Stage 03's `flushSq` publishes **many** SQEs with **one** release store. Add `pushMany(r, items) usize` to the SPSC ring: write as many items as fit, then publish them all with a single `@atomicStore(.release)`. Return how many were pushed. Why is one release enough for all of them?

### Answer

```zig
// examples/p4_exercises.zig
fn pushMany(comptime T: type, comptime cap: u32, r: *SpscRing(T, cap), items: []const T) usize {
    const mask = cap - 1;
    const tail = r.tail;
    const head = @atomicLoad(u32, &r.head, .acquire);
    const free = cap - (tail -% head);
    const n: u32 = @intCast(@min(free, items.len));
    for (items[0..n], 0..) |item, i| {
        r.slots[(tail +% @as(u32, @intCast(i))) & mask] = item; // plain writes
    }
    @atomicStore(u32, &r.tail, tail +% n, .release); // one publish for all n
    return n;
}
```

One release is enough because release orders **every** earlier write in program order, not just the most recent one. A consumer that acquires `tail + n` sees all `n` slots. The exercise file also runs a threaded test (200,000 items in batches of 16 through a 64-slot ring) to check that order is preserved. This is the same reason `getSqe` only bumps the local `sqe_tail` and `flushSq` does the one shared store: fewer atomic stores, and the kernel sees a whole batch at once.

### Exercise 2: find the bug

A teammate "optimizes" `pop`:

```text
pub fn pop(self: *Self) ?T {
    const head = self.head;
    const tail = @atomicLoad(u32, &self.tail, .acquire);
    if (tail == head) return null;
    @atomicStore(u32, &self.head, head +% 1, .release);   // moved up
    return self.slots[head & mask];
}
```

All the orderings are still release and acquire. What breaks, and when?

### Answer

The release on `head` now comes **before** the slot read, so it no longer orders that read. The producer can acquire the new `head`, decide the slot is free, and write the *next* item into it while the consumer is still reading. The consumer then returns an item from one lap later (or a torn mix of the two). It can only happen when the ring is **full** (the producer is exactly `capacity` ahead), so it passes casual tests and fails under load. That's edge 2 from the diagram. In io_uring terms, it's calling `cqAdvance` before you've finished copying the CQE out, which is why stage 03's `cqeSeen` takes the CQE *after* you've used it, and why stage 06's `run` copies the CQE before calling `cqeSeen`.

## Pitfalls

> [!GOTCHA]
> **Publishing before writing.** The release store of the tail must come *after* every SQE field write (and `array` entry). Writing the SQE after `flushSq` means the kernel may run a half-written SQE.

> [!GOTCHA]
> **Acquire on one side only.** Release without a matching acquire (or the reverse) creates no happens-before edge. Both ends of every edge must be at least release/acquire.

> [!GOTCHA]
> **Spinning on a plain variable.** `while (ring.cq.tail.* == head) {}` may compile into an infinite loop. Use `@atomicLoad(.acquire)` and `std.atomic.spinLoopHint()`. Better still, in io_uring don't spin at all: `io_uring_enter` with `GETEVENTS` sleeps in the kernel.

> [!GOTCHA]
> **Masking the stored counter.** Storing `tail & mask` instead of `tail` breaks full/empty detection and disagrees with the kernel, which compares free-running values. Mask only when indexing.

> [!GOTCHA]
> **Testing on x86 and calling it correct.** TSO hides missing acquire/release at the hardware level. Run threaded tests on arm64 (your Mac) and in ReleaseFast, where the compiler reorders the most.

> [!GOTCHA]
> **"It's atomic, so the whole operation is atomic."** `v.store(v.load(.monotonic) + 1, .monotonic)` is two atomics with a race between them. Use `fetchAdd`, or a cmpxchg loop for anything more complex.

## Further reading

- Zig Language Reference (0.16.0): **Atomics**, **@atomicLoad**, **@atomicStore**, **@atomicRmw**, **@cmpxchgWeak**, **@cmpxchgStrong**. https://ziglang.org/documentation/0.16.0/#Atomics
- std source (local):
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/atomic.zig`: `Value`, `cache_line`, `cacheLineForCpu` (with the 128-byte rationale), `spinLoopHint`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/builtin.zig`: `AtomicOrder`, `AtomicRmwOp`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux/IoUring.zig`: std's own ring (`flush_sq`, `cq_ready`, `cq_advance`). Compare its orderings with yours *after* stage 03.
- Jens Axboe, *Efficient IO with io_uring* (kernel.dk/io_uring.pdf): the "Memory ordering" section explains the SQ/CQ barriers from the kernel author's side.
- Kernel source `io_uring/io_uring.c`: the comment block at the top of the file describes which side uses `smp_load_acquire`/`smp_store_release` on which index. `man 7 io_uring` covers the same contract for application writers.
- liburing `src/include/liburing/barrier.h` (`io_uring_smp_store_release`, `io_uring_smp_load_acquire`, `io_uring_smp_mb`) and `src/queue.c`: the reference user-space implementation.
- Jeff Preshing, *Acquire and Release Semantics* and *Memory Reordering Caught in the Act* (preshing.com, 2012): the store-buffering litmus test above is his experiment, in Zig.
- Mara Bos, *Rust Atomics and Locks* (O'Reilly, 2023; free at marabos.nl/atomics): chapters 3 and 7 cover the memory model and the x86 vs arm64 codegen. Rust and Zig both use the C++ memory model (through LLVM), so everything carries over.
- Paul E. McKenney, *Is Parallel Programming Hard, And, If So, What Can You Do About It?*: the deep end, including the Linux kernel memory model.
