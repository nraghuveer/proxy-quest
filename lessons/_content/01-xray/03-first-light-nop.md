---
id: 01-xray/03
title: "First light: NOP"
slug: 03-first-light-nop
project: "X-Ray"
stage: 3
estimated_time: "90–120 min"
chips:
  - free-running u32 head/tail
  - release / acquire
  - SQE lifecycle
  - io_uring_enter
  - user_data round-trip
  - Observer hook
---

# Stage 03: First light: NOP

In stage 01 you got a ring fd. In stage 02 you mapped three regions of shared memory and
found the four counters that matter: SQ head, SQ tail, CQ head, CQ tail. Nothing has
moved through the ring yet.

This stage sends the first request through. It's a `NOP`, the one opcode that does
nothing: the kernel reads your SQE, does no work, and posts a CQE that carries your
`user_data` back. "Does nothing" is the useful part. With no file, socket or device
involved, any bug you hit is in your ring code, and that ring code is what every later
stage runs on: file reads, a TCP echo server, a reverse proxy.

You'll write about a dozen small functions. Most are three to five lines long. Many of
those lines carry a memory-ordering decision that the tests **can't check**, so this
lesson spends a lot of time on them.

---

## Concept

### The lifecycle of one SQE

This is the trip every request takes, from your code into the kernel and back. Learn this
diagram well, because all later stages build on it.

```diagram
 YOUR PROCESS (user space)                          KERNEL (io_uring/io_uring.c)
 ─────────────────────────                          ────────────────────────────

 ① getSqe()        sqe = &sqes[sqe_tail & mask]
                   sqe_tail +%= 1          (local, private: kernel can't see it)
        │
 ② prepNop(sqe, 0xdeadbeef)
                   write opcode, fd, user_data ... into shared memory
        │
 ③ flushSq()       observer.on_submit(sqe)  (still private, safe to read)
                   @atomicStore(sq.tail, sqe_tail, .release) ───────┐
        │                                                           │  "SQEs up to
 ④ io_uring_enter(fd, to_submit, min_complete, flags) ══ syscall ═══╪═▶ tail are ready"
                                                                    ▼
                                                   io_submit_sqes()
                                                     smp_load_acquire(&sq.tail)
                                                     idx = sq_array[cached_head++ & mask]
                                                     read SQE, copy user_data into the request
                                                     run it (NOP: io_nop, res = 0)
                                                   io_commit_sqring()
                                                     smp_store_release(&sq.head)  ──┐ "slots up
                                                   post CQE:                        │  to head are
                                                     cqes[tail & mask] = {ud, res}  │  free again"
                                                   io_commit_cqring()               │
                                                     smp_store_release(&cq.tail) ─┐ │
                                                   (GETEVENTS: io_cqring_wait()   │ │
                                                    until min_complete are ready) │ │
                                    ◀══ return: #SQEs consumed ═══════════════════╪═╪═
        │                                                                         │ │
 ⑤ peekCqe()       @atomicLoad(cq.tail, .acquire) ◀──────────────────────────────┘ │
                   cqe = &cqes[cq_head & mask]                                      │
        │                                         getSqe's acquire(sq.head) ◀──────┘
 ⑥ read cqe.user_data == 0xdeadbeef, cqe.res == 0
        │
 ⑦ cqeSeen(cqe)    observer.on_complete(cqe)
                   @atomicStore(cq.head, head +% 1, .release) ──▶ kernel may reuse the slot
```

Steps ① and ② are **reserve and fill**. They touch shared memory but tell nobody. Step ③
**publishes**: one store, and the kernel can now act on everything before it. Step ④ is
the only syscall. Steps ⑤ to ⑦ **consume** the completion and hand the slot back.

The split between "reserve" (`getSqe`) and "publish" (`flushSq`) is what lets you batch.
You can call `getSqe` + `prep` ten times and publish all ten with one store and one
syscall. In stage 04 you'll measure what that saves.

### Four counters, two owners

Each counter has exactly **one writer**. That rule is why io_uring needs no locks.

| counter | lives in | written by | read by | you load/store it with |
|---|---|---|---|---|
| `*sq.tail` | SQ ring | **you** (publish) | kernel | `@atomicStore(.release)` |
| `*sq.head` | SQ ring | **kernel** (consumed) | you | `@atomicLoad(.acquire)` |
| `*cq.tail` | CQ ring | **kernel** (posted) | you | `@atomicLoad(.acquire)` |
| `*cq.head` | CQ ring | **you** (reaped) | kernel | `@atomicStore(.release)` |
| `sq.sqe_tail` | your struct | you | you | plain |
| `sq.sqe_head` | your struct | you | you | plain |

`sqe_tail` counts SQEs you've **handed out**. `sqe_head` counts how many of those you've
**published**. The shared `*sq.tail` is always equal to `sqe_head`, and `flushSq` is the
only code that changes either one.

```diagram
             kernel consumed      published, waiting       handed out, not yet
             (free to reuse)      for io_uring_enter       published (private)
          ──────────────────────┬────────────────────────┬─────────────────────┬────
  SQ:                           │                        │                     │
                          *sq.head                 *sq.tail            sq.sqe_tail
                          (kernel)            == sq.sqe_head (you)        (you)

  sqPending  = sqe_tail -% *sq.head    (everything the kernel hasn't eaten yet)
  to_submit  = *sq.tail -% *sq.head    (what flushSq returns)
```

### Free-running counters and the mask

None of the four counters is ever reduced modulo the ring size. They count up forever and
wrap at 2^32. To turn one into a slot index, you mask it at the moment you index:

```zig
// src/ring.zig (shape, not a full function)
const sqe = &self.sq.sqes[self.sq.sqe_tail & self.sq.mask]; // mask only here
self.sq.sqe_tail +%= 1;                                     // store the raw count
```

Here is an 8-slot SQ where the kernel has consumed 2 SQEs and you've published 4 more:

```memstrip
slots: 8
used: 2-5
head: 2
tail: 6
```

Why not store `tail & mask` and save the bit-twiddling? Three reasons:

1. **Full and empty must look different.** With masked counters, `head == tail` means
   both "empty" and "8 of 8 used". Free-running counters keep the difference:
   `tail -% head` is 0 when empty and 8 when full.
2. **The kernel does the same subtraction.** `io_sqring_entries()` computes
   `smp_load_acquire(&rings->sq.tail) - ctx->cached_sq_head`, both unsigned, both
   unmasked. If you store a masked tail, the kernel works it out from numbers that don't
   mean what it thinks.
3. **The wrap is free.** The ring size is a power of two (stage 01), so it divides 2^32.
   That means `(x +% 1) & mask` stays continuous when `x` wraps from `0xFFFF_FFFF` to `0`.
   For a counter that wrapped, `tail -% head` is still correct:

```diagram
  head = 0xFFFF_FFFE   tail = 0x0000_0002

  tail - head   in ℤ:     2 - 4294967294 = -4294967292    ✗ (u32 overflow: safety panic)
  tail -% head  mod 2^32: 4                               ✓ (FE, FF, 00, 01 → 4 entries)
```

> [!GOTCHA]
> **Write `-%` and `+%` on every counter.** Plain `-` on `u32` is a checked operation in
> Debug and ReleaseSafe. `ringUsed` is `inline`, and the test passes comptime-known
> arguments, so a plain `tail - head` doesn't even reach run time: the **compiler**
> rejects it (real output in the Checkpoint). In Debug and ReleaseSafe, a counter that
> wraps at run time hits a safety panic. In ReleaseFast it's undefined behaviour.
> `-%` says what you mean: arithmetic mod 2^32.

### What the kernel does inside `io_uring_enter`

Here is the non-SQPOLL path for a ring like yours, as of Linux 6.5 (the version Docker
Desktop runs: `kernel 6.5.11-linuxkit`). Function names are from `io_uring/io_uring.c`.

1. **`SYSCALL_DEFINE6(io_uring_enter, ...)`.** If `to_submit > 0`, it takes
   `ctx->uring_lock` and calls `io_submit_sqes(ctx, to_submit)`.
2. **`io_submit_sqes`** asks `io_sqring_entries()` how much is there: the acquire-loaded
   tail minus the kernel's **own private** `cached_sq_head`, clamped to `sq_entries`. It
   handles `min(to_submit, entries)` SQEs. The kernel never reads `*sq.head` back from
   shared memory. It only writes it. That's why a bogus head store from you can't confuse
   it, while a bogus tail store can.
3. **`io_get_sqe`** reads `sq_array[cached_sq_head++ & mask]` (the indirection array you
   filled with `array[i] = i` in stage 02). That value is the index of the SQE. An
   out-of-range index is dropped, and `*sq.dropped` is incremented.
4. **`io_init_req`** copies fields out of the SQE, including
   `req->cqe.user_data = READ_ONCE(sqe->user_data)`. After this the kernel works from its
   own copy, not from the SQE.
5. **The op runs.** `io_nop` (in `io_uring/nop.c`) is just `io_req_set_res(req, 0, 0);
   return IOU_OK;`. It completes **inline**, before the syscall returns.
6. **`io_commit_sqring`** does `smp_store_release(&rings->sq.head, ctx->cached_sq_head)`.
   The comment above it reads: *"Ensure any loads from the SQEs are done at this point,
   since once we write the new head, the application could write new data to them."*
7. **Completions are flushed** in `__io_submit_flush_completions`. Each CQE is written
   into `cqes[cached_cq_tail & mask]`, and then `io_commit_cqring` does
   `smp_store_release(&ctx->rings->cq.tail, ...)`, with the comment *"order cqe stores
   with ring update"*.
8. **If you passed `IORING_ENTER_GETEVENTS`**, the kernel calls
   `io_cqring_wait(ctx, min_complete, ...)` (with `min_complete` clamped to `cq_entries`),
   which sleeps until `min_complete` CQEs are ready. The return value is the number of
   SQEs consumed.

> [!INSIGHT]
> **Under the hood: why a NOP always "completes immediately".** Because `io_nop` finishes
> inline, by the time `io_uring_enter(fd, 1, 0, 0)` returns, the CQE is already in your
> CQ and `*cq.tail` has been bumped. That's why the tests can call `submit()` (no wait)
> and then find CQEs ready. Real I/O isn't like that: a READ that misses the page cache
> or a RECV with no data waiting returns from `io_uring_enter` *without* a CQE, and the
> CQE shows up later (posted from task_work or a worker thread). Don't let NOPs train you
> into assuming "submitted means completed". `waitCqe` and `min_complete` exist for the
> general case.

### Memory ordering: the four handshakes

This is the part of the stage that matters most, and the tests can't help you with it.

Your process and the kernel communicate through plain memory, with no lock. Every handoff
has a **writer** that fills in data and then flips a counter, and a **reader** that sees
the counter move and then reads the data. That only works if the reader is guaranteed to
see the data *at least as new as* the counter. "Release" and "acquire" are the guarantee.

- **`@atomicStore(u32, p, v, .release)`**: every read and write *before* this store in
  program order becomes visible before the store itself.
- **`@atomicLoad(u32, p, .acquire)`**: every read and write *after* this load in program
  order happens after the load.
- A release store and an acquire load **of the same location** pair up. If the acquire
  load sees the value the release store wrote, everything before the store
  *happens-before* everything after the load.

The kernel's side of each pairing is in the comment at the very top of
`io_uring/io_uring.c`. It's worth reading in full. The key sentences:

> *"After the application reads the CQ ring tail, it must use an appropriate smp_rmb() to
> pair with the smp_wmb() the kernel uses before writing the tail (using smp_load_acquire
> to read the tail will do). It also needs a smp_mb() before updating CQ head [...]
> (smp_store_release to store head will do). [...] the application must use an
> appropriate smp_wmb() before writing the SQ tail [...] (smp_store_release to store the
> tail will do). And it needs a barrier ordering the SQ head load before writing new SQ
> entries (smp_load_acquire to read head will do)."*

That's four handshakes, two per ring:

```diagram
 SUBMISSION: you write data, kernel reads it
 ───────────────────────────────────────────
   you                                         kernel
   sqe.opcode = NOP          ┐
   sqe.fd     = -1           │ program order
   sqe.user_data = 0xdead    ┘
   store(sq.tail, 1, RELEASE) ═══ pairs ═══▶ smp_load_acquire(&sq.tail) == 1
                                                 │ happens-before
                                                 ▼
                                             READ_ONCE(sqe->user_data) == 0xdead ✓

 SLOT REUSE: kernel finished reading, you may overwrite
 ───────────────────────────────────────────────────
                                             ... loads from the SQE ...
   load(sq.head, ACQUIRE) == 1 ◀═══ pairs ═══ smp_store_release(&sq.head, 1)
       │ happens-before
       ▼
   getSqe() hands slot 0 out again; prep overwrites it ✓ (the kernel is done reading it)

 COMPLETION: kernel writes data, you read it
 ───────────────────────────────────────────
                                             cqe->user_data = 0xdead
                                             cqe->res = 0
   load(cq.tail, ACQUIRE) == 1 ◀═══ pairs ═══ smp_store_release(&cq.tail, 1)
       │ happens-before
       ▼
   cqe.user_data == 0xdead ✓

 CQ SLOT RETURN: you finished reading, kernel may overwrite
 ──────────────────────────────────────────────────────
   x = cqe.user_data          ┐ program order
   observer.on_complete(cqe)  ┘
   store(cq.head, 1, RELEASE) ═══ pairs ═══▶ kernel reads cq.head to compute free slots
                                                 ▼
                                             cqes[0] = next completion ✓ (you already read it)
```

The rule of thumb: **store your own counter with release, load the kernel's counter with
acquire.** `*sq.flags` is kernel-written too, so load it with acquire as well (stage 04
uses it). Your local `sqe_tail`/`sqe_head` and your own read of `*cq.head` need no
atomics, because only you ever write them.

#### What actually goes wrong on arm64 (your Mac) and x86

Here is what Zig 0.16 emits for these three functions, compiled with
`-O ReleaseFast`:

```zig
// /tmp/o.zig (a scratch file)
export fn publish(tail: *u32, v: u32) void { @atomicStore(u32, tail, v, .release); }
export fn publishPlain(tail: *volatile u32, v: u32) void { tail.* = v; }
export fn readTail(tail: *u32) u32 { return @atomicLoad(u32, tail, .acquire); }
```

```diagram
                   aarch64-linux-musl          x86_64-linux-musl
 publish (release)  stlr w1, [x0]               mov dword ptr [rdi], esi
 publishPlain       str  w1, [x0]               mov dword ptr [rdi], esi
 readTail (acquire) ldar w0, [x0]               mov eax, dword ptr [rdi]
```

On **x86** all three are an ordinary `mov`. x86 is **TSO** (total store order): the
hardware never lets a store become visible before an earlier store, and never lets a load
move ahead of an earlier load. Release and acquire come for free in the hardware, and the
only thing the atomic adds is a **compiler** barrier.

On **arm64** they're different instructions. ARMv8 is weakly ordered. With a plain
`str`, the core may make the tail store visible to another core *before* the stores to
the SQE fields: store buffers drain in any order, and cache lines arrive whenever they
arrive. `stlr` (store-release) forbids that. Similarly, a plain `ldr` of the CQ tail
followed by `ldr` of `cqe.user_data` may run the second load first (out-of-order or
speculative execution), so you can see the new tail together with a stale CQE. `ldar`
(load-acquire) forbids that.

Concretely, here is what each missing ordering could cost you:

| you forget... | what can happen | where it can bite |
|---|---|---|
| release on SQ tail | kernel sees tail = N+1 but reads an SQE with an old opcode, fd or `user_data` | arm64 hardware with SQPOLL (kernel thread on another core); compiler reordering anywhere |
| acquire on CQ tail | you see the new tail and read a stale `user_data`/`res` from the slot | arm64 whenever a CQE is posted from another core (io-wq workers, SQPOLL, ...); compiler hoisting anywhere |
| release on CQ head | kernel reuses the slot while your read of it is still in flight, so you read the *next* completion's data | arm64 with completions arriving from another core |
| acquire on SQ head | your writes into a recycled SQE become visible before the kernel's reads of the old one finished | arm64 with SQPOLL |

> [!NOTE]
> **Why the tests can't catch this.** In this course's ring (no SQPOLL), the kernel's
> half of the submission handshake runs **on your own thread, inside your own syscall**.
> A single CPU always sees its own program order, and the syscall boundary orders
> everything anyway. NOP completions are posted inline in that same syscall, so the
> completion handshakes run on one core as well. A missing barrier simply has no second
> core to race with. Even when there is one (stage 05+ real I/O completing elsewhere),
> the window is a handful of nanoseconds. On x86 the hardware hides the bug entirely.
> You could ship a ring with every barrier missing, pass every test here, and then see
> one corrupted CQE a week in production on a Graviton box with SQPOLL. Write the
> orderings because the protocol requires them, not because a test tells you to.

> [!GOTCHA]
> **The compiler can break you on every architecture.** If you write the tail as
> `self.sq.tail.* = self.sq.sqe_tail;` through a plain `*u32`, LLVM is allowed to
> reorder that store with your SQE field stores (different addresses, no data
> dependency), or to fold it into a later store. A plain `while (self.cq.tail.* == head)
> {}` spin may be compiled to load the tail **once** and loop forever. Atomics with an
> explicit ordering tell the optimizer "this location is shared, keep the order". They
> are not just "hardware stuff for ARM".

> [!NOTE]
> **Isn't the syscall itself a barrier?** For the compiler, yes: `linux.io_uring_enter`
> ends in `syscall6`, an `asm volatile ("svc #0" ...)` with a `.{ .memory = true }`
> clobber (`std/os/linux/aarch64.zig`), so stores can't be moved across it. For the
> CPU, entering the kernel on the same core is also ordered. This is why liburing gets
> away with slightly relaxed orderings in a few places. We still use release and acquire
> consistently. It costs nothing on x86 and next to nothing on arm64, it's what the
> kernel comment asks for, and it stays correct when you turn on SQPOLL in Project 5,
> where there's **no** syscall between your tail store and the kernel's load.

### `user_data`: a 64-bit luggage tag

The kernel never interprets `sqe.user_data`. It copies it into the request
(`req->cqe.user_data = READ_ONCE(sqe->user_data)`) and back out into the CQE. It's how
you match a completion to whatever you asked for, because **completions are not
guaranteed to arrive in submission order**. NOPs happen to come back in order (each one
completes inline, one after the other), and the tests rely on that. A fast cached read,
on the other hand, can easily overtake a slow network RECV.

In stage 06 you'll pack `(connection_index << 8) | op` into it. In stage 08 you'll use it
as a key for latency timestamps. Today it's just `0xdeadbeef`, and if it comes back
intact your ring works.

### Decoding `cqe.res`

`cqe.res` follows the same convention as a raw syscall return: `>= 0` is a result (bytes,
an fd, 0 for a NOP), and `-errno` is a failure. The difference is that it's an **`i32`**,
while `sys.unwrap` from stage 01 takes a `usize`. If you `@bitCast` an `i32 = -22` into
a `u32`, then widen that to `usize`, you get `4294967274`, which looks like a perfectly
good byte count. You need to sign-extend first: `i32 → isize` (a normal coercion that
keeps the sign), then `isize → usize` (`@bitCast`). `-22` becomes
`0xFFFF_FFFF_FFFF_FFEA`, and `unwrap` recognises that as an error.

### The Observer hook

`ring.zig` ships a pre-supplied type:

```zig
// src/ring.zig (pre-supplied)
pub const Observer = struct {
    ctx: *anyopaque,
    on_submit: *const fn (ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void,
    on_complete: *const fn (ctx: *anyopaque, cqe: *const Cqe, now_ns: u64) void,
};
```

It's a hand-rolled interface (a context pointer plus function pointers, the same shape as
`std.mem.Allocator` and `std.Io`). `Ring.observer` is `?Observer`, and when it's set your
ring must call:

- **`on_submit` once per SQE, inside `flushSq`, for exactly the SQEs this flush
  publishes** (`sqe_head .. sqe_tail`), before the release store of the tail. Before the
  tail store the SQE is still private to you, so it's safe to read. After the store, the
  kernel owns it.
- **`on_complete` once per CQE, inside `cqeSeen`, before `cqAdvance(1)`.** Before the
  head store the slot is yours. After it, the kernel may overwrite it with the next
  completion, and the observer would read garbage.

The tests depend on this hook: the stage 03 `Spy` counts calls, the stage 06/07
`SendChecker` checks that every SEND you publish carries `MSG.NOSIGNAL`, and stage 08's
`xray.Stats` timestamps `on_submit`/`on_complete` per `user_data` to build latency
histograms. Get the "exactly once, at publish time" semantics right now, or those later
tests will report weird numbers.

Get `now_ns` from `sys.nowNs()` (pre-supplied, `CLOCK_MONOTONIC`). Read the clock **once
per flush**, and only if an observer is attached, so an uninstrumented ring pays nothing.

> [!INSIGHT]
> **Under the hood: "submitted" vs "published".** The kernel has no idea when you called
> `getSqe`. The first moment the request exists for the kernel is your tail store, and
> the first moment it can start is inside `io_uring_enter`. That's why the observer fires
> at flush time: in stage 08, "latency" means publish → reap, and including your own prep
> time would blame the kernel for user-space work.

---

## Goal

By the end of this stage:

- A NOP with `user_data = 0xdead_beef` goes out through your SQ and comes back through
  your CQ with the same `user_data` and `res = 0`.
- 1000 NOPs pass through a 4-entry ring, so every counter wraps around the ring 250
  times, and all four shared counters read exactly 1000.
- Every shared counter access uses the right ordering, even though no test can tell.
- `ring.observer` sees every published SQE and every consumed CQE exactly once.

`./quest test 03` goes green (stages 00 to 03).

---

## Your task

Files: **`projects/01-xray/src/ring.zig`** and **`projects/01-xray/src/ops.zig`**. Tests:
`projects/01-xray/tests/stage03.zig`. Implement in this order. The tests run in roughly
this order too, and the runner stops at the first `TODO` it hits.

### 1. `ringUsed`

```zig
// src/ring.zig
pub inline fn ringUsed(head: u32, tail: u32) u32
```

Entries between a free-running `head` and `tail`. **Test:** `ringUsed is wrap-safe`:
`(0, 0) → 0`, `(3, 7) → 4`, `(0xFFFF_FFFE, 2) → 4`, `(0xFFFF_FFFF, 0) → 1`.

### 2. `cqeResult`

```zig
// src/ring.zig
pub fn cqeResult(cqe: *const Cqe) sys.Error!u32
```

Sign-extend `cqe.res` and reuse `sys.unwrap`, then narrow to `u32`. **Test:** `cqeResult
decodes res`: `5 → 5`, `0 → 0`, `-22 → error.InvalidArgument`, `-9 →
error.BadFileDescriptor`.

### 3. `prepNop`

```zig
// src/ops.zig
pub fn prepNop(sqe: *Sqe, user_data: u64) void
```

Zero the **whole** SQE, then set `opcode = .NOP`, `fd = -1` and `user_data`. **Test:**
`prepNop overwrites every field of a dirty SQE` fills an SQE with `0xAA` bytes and checks
all 14 fields. Don't use the `prep_*` methods on `io_uring_sqe` (course rule, and note
that `prep_nop` there sets `fd = 0`, not `-1`).

### 4. `Ring.getSqe`

```zig
// src/ring.zig
pub fn getSqe(self: *Ring) ?*Sqe
```

Acquire-load `*sq.head`. If `sqe_tail -% head >= entries`, the SQ is full: return `null`.
Otherwise return `&sqes[sqe_tail & mask]` and bump `sqe_tail` (wrapping). **Do not touch
`*sq.tail`.** **Test:** `getSqe hands out consecutive slots without publishing them`: two
calls give `&sqes[0]` and `&sqes[1]`, `sqe_tail == 2`, shared tail still 0.

### 5. `Ring.flushSq`

```zig
// src/ring.zig
pub fn flushSq(self: *Ring) u32
```

If `sqe_tail != sqe_head`: call `observer.on_submit` for each SQE in
`sqe_head .. sqe_tail` (masked when indexing, if an observer is set), set
`sqe_head = sqe_tail`, then release-store `sqe_tail` into `*sq.tail`. Always return
`sqe_tail -% acquire(*sq.head)`, the number of SQEs sitting in the SQ for the kernel.
**Tests:** `flushSq publishes the tail` (returns 2, shared tail 2, `sqe_head` 2, a second
flush still returns 2 because nothing was consumed, head still 0) and `flushSq and cqeSeen
report to ring.observer` (2 `on_submit` calls after the first flush, still 2 after a
second flush, last `user_data` 11).

### 6. `Ring.submitAndWait` (and `Ring.cqOverflowFlag`, early)

```zig
// src/ring.zig
pub fn submitAndWait(self: *Ring, wait_nr: u32) sys.Error!u32
pub fn cqOverflowFlag(self: *Ring) bool   // officially stage 04, but you'll need it now
```

`to_submit = flushSq()`. If `to_submit == 0 and wait_nr == 0` and the overflow flag is
clear, return 0 **without** a syscall. Otherwise call `sys.enter(fd, to_submit, wait_nr,
flags)`, where `flags` has `linux.IORING_ENTER_GETEVENTS` if `wait_nr > 0` or the
overflow flag is set. Retry on `error.Interrupted`. Increment `enter_calls` once per
`io_uring_enter` you make (stage 04 counts them). Return what `enter` returns: the number
of SQEs consumed.

`cqOverflowFlag` is one line: acquire-load `*sq.flags` and test
`linux.IORING_SQ_CQ_OVERFLOW`. Stage 04 explains the overflow mechanism itself.

> [!GOTCHA]
> **Don't call a stub from a finished function.** STAGES.md's `submitAndWait` checks the
> overflow flag, but `cqOverflowFlag` is a stage 04 stub. If you call it as is, the stage
> 03 tests die in `first light` with `TODO(stage 04): Ring.cqOverflowFlag` (see the
> Checkpoint). Either implement `cqOverflowFlag` now (recommended, it's one line), or
> leave the overflow part out of `submitAndWait` until stage 04. If you leave it out,
> remember to add it back, or the stage 04 overflow test will catch you.

### 7. `Ring.submit`

```zig
// src/ring.zig
pub fn submit(self: *Ring) sys.Error!u32
```

`submitAndWait(0)`. **Test:** `first light` checks that `submit()` returns 1 and that the
kernel's `*sq.head` is 1 afterwards.

### 8. `Ring.peekCqe`

```zig
// src/ring.zig
pub fn peekCqe(self: *Ring) ?*Cqe
```

Acquire-load `*cq.tail`. Compare it with your own head (`self.cq.head.*`, a plain read is
fine because only you write it). Equal means empty, so return `null`. Otherwise return
`&cqes[head & mask]`. Don't consume anything. **Test:** `peekCqe is null on an empty CQ`.

### 9. `Ring.cqAdvance`

```zig
// src/ring.zig
pub fn cqAdvance(self: *Ring, n: u32) void
```

Release-store `head +% n` into `*cq.head`. No observer call here. **Test:** `cqAdvance(n)
moves the head by n` (head 3 after `cqAdvance(3)`, the 4th CQE still peekable with
`user_data` 3).

### 10. `Ring.cqeSeen`

```zig
// src/ring.zig
pub fn cqeSeen(self: *Ring, cqe: *Cqe) void
```

`observer.on_complete(ctx, cqe, sys.nowNs())` if an observer is set, **then**
`cqAdvance(1)`. **Tests:** `first light` (cq head 1 after `cqeSeen`, `peekCqe` null
afterwards), and the observer test (2 `on_complete` calls, last `user_data` 11).

### 11. `Ring.waitCqe`

```zig
// src/ring.zig
pub fn waitCqe(self: *Ring) sys.Error!*Cqe
```

Loop: if `peekCqe()` has one, return it. Otherwise `submitAndWait(1)` and try again.
**Tests:** `waitCqe submits pending SQEs itself` (an un-submitted NOP plus `waitCqe` must
return, guarded by a 5 s watchdog), `submitAndWait(n) returns with n completions ready`
(3 NOPs in order), and `1000 NOPs through a 4-entry ring` (shared SQ tail, SQ head and CQ
head all exactly 1000).

> [!GOTCHA]
> **The masked-tail bug passes 1000 round trips.** If `flushSq` stores
> `sqe_tail & mask`, all 1000 NOPs still come back with the right `user_data`, and only
> the final counter check fails (`shared sq tail: expected 1000, got 0`). Why does the
> loop survive? The kernel counts from its private `cached_sq_head` and only ever handles
> `min(to_submit, tail - cached_head)` SQEs. Your `to_submit` is 1, and the slot it
> reads (`cached_head & mask`) happens to be the right one. But after 4 NOPs, with
> `cached_head = 4` and your tail stuck at `0..3`, the kernel's
> `io_sqring_entries()` sees `0 - 4 = 0xFFFF_FFFC` entries, clamped to `sq_entries`. Pass
> a larger `to_submit` and it would happily run stale SQEs. Counters are free-running.
> Always.

---

## Hints

Try each function on your own first. Each tier gives away a little more.

### Hint 1 — Nudge: ringUsed

Unsigned subtraction already does the right thing modulo 2^32, as long as Zig lets it
wrap.

### Hint 2 — Approach: ringUsed

Zig has wrapping variants of the arithmetic operators: `+%`, `-%`, `*%`. Plain `-`
traps on underflow (and, with `inline` plus comptime arguments, fails to compile).

### Hint 3 — Near-solution: ringUsed

One expression: `tail`, the wrapping-minus operator, `head`.

### Hint 1 — Nudge: cqeResult

`sys.unwrap` already maps every errno you care about. Your only job is to get `cqe.res`
into the form `unwrap` expects, so that negative values stay in the top 4095 values of
`usize`.

### Hint 2 — Approach: cqeResult

Widen first, reinterpret second. Assigning an `i32` to an `isize` variable is a
sign-preserving coercion. Then `@bitCast` the `isize` to `usize` and pass it to
`sys.unwrap`. The success value fits in 32 bits, so `@intCast` it to `u32`.

### Hint 3 — Near-solution: cqeResult

```zig
// src/ring.zig
pub fn cqeResult(cqe: *const Cqe) sys.Error!u32 {
    const wide: isize = cqe.res;            // sign-extend (-22 stays -22)
    return @intCast(try sys.unwrap(/* reinterpret wide as usize */));
}
```

### Hint 1 — Nudge: prepNop

The test fills the SQE with `0xAA` bytes before calling you. Setting four fields leaves
ten fields of garbage, and in real code those slots hold whatever the previous request
left behind.

### Hint 2 — Approach: prepNop

`std.mem.zeroes(Sqe)` builds an all-zero value of any extern struct. Assign it through
the pointer, then set the three fields a NOP needs. `opcode` is the enum
`linux.IORING_OP`, so `.NOP` works. Later stages need the same zero-then-set step for
every op, so a private `reset(sqe, op, fd, user_data)` helper in `ops.zig` will pay off.

### Hint 3 — Near-solution: prepNop

```zig
// src/ops.zig
fn reset(sqe: *Sqe, op: linux.IORING_OP, fd: linux.fd_t, user_data: u64) void {
    sqe.* = std.mem.zeroes(Sqe);
    // set opcode, fd, user_data
}

pub fn prepNop(sqe: *Sqe, user_data: u64) void {
    reset(sqe, /* op */, /* fd */, user_data);
}
```

### Hint 1 — Nudge: getSqe

Two questions: "is there room?" (compare against the kernel's head) and "which slot?"
(your local tail, masked). Which counter is kernel-written, so it needs an acquire load?

### Hint 2 — Approach: getSqe

1. `const head = @atomicLoad(u32, self.sq.head, .acquire);`
2. If `ringUsed(head, self.sq.sqe_tail) >= self.sq.entries`, return `null`.
3. Take a pointer to `self.sq.sqes[self.sq.sqe_tail & self.sq.mask]`.
4. `self.sq.sqe_tail +%= 1;` and return the pointer.

Don't zero the SQE here. The `prep*` helpers do that.

### Hint 3 — Near-solution: getSqe

```zig
// src/ring.zig
pub fn getSqe(self: *Ring) ?*Sqe {
    const head = @atomicLoad(u32, self.sq.head, /* ordering? */);
    if (ringUsed(head, self.sq.sqe_tail) >= self.sq.entries) return null;
    const sqe = &self.sq.sqes[/* masked local tail */];
    self.sq.sqe_tail +%= 1;
    return sqe;
}
```

### Hint 1 — Nudge: flushSq

Three jobs in a fixed order: tell the observer, remember what you published, publish.
And the return value is computed whether or not there was anything new.

### Hint 2 — Approach: flushSq

- Guard everything except the return with `if (self.sq.sqe_tail != self.sq.sqe_head)`.
- Inside, `if (self.observer) |o|`: read `const now = sys.nowNs();` once, then walk
  `var i = self.sq.sqe_head; while (i != self.sq.sqe_tail) : (i +%= 1)` and call
  `o.on_submit(o.ctx, &self.sq.sqes[i & self.sq.mask], now)`. Use `!=` rather than `<`,
  because `<` breaks across the wrap.
- `self.sq.sqe_head = self.sq.sqe_tail;`, then
  `@atomicStore(u32, self.sq.tail, self.sq.sqe_tail, .release);`. The release store comes
  **last**, because it's the moment the kernel may take ownership.
- Return `ringUsed(@atomicLoad(u32, self.sq.head, .acquire), self.sq.sqe_tail)`.

### Hint 3 — Near-solution: flushSq

```zig
// src/ring.zig
pub fn flushSq(self: *Ring) u32 {
    if (self.sq.sqe_tail != self.sq.sqe_head) {
        if (self.observer) |o| {
            const now = sys.nowNs();
            var i = self.sq.sqe_head;
            while (i != self.sq.sqe_tail) : (i +%= 1) {
                o.on_submit(o.ctx, /* the SQE at i, masked */, now);
            }
        }
        self.sq.sqe_head = self.sq.sqe_tail;
        @atomicStore(u32, self.sq.tail, self.sq.sqe_tail, /* ordering? */);
    }
    return ringUsed(/* acquire-load the kernel's head */, self.sq.sqe_tail);
}
```

### Hint 1 — Nudge: submitAndWait

The whole point of this function is to *avoid* syscalls you don't need. When is entering
the kernel pointless? And when does the kernel need `GETEVENTS` to do anything for you?

### Hint 2 — Approach: submitAndWait

1. `const to_submit = self.flushSq();` and `const overflow = self.cqOverflowFlag();`.
2. Early out: `to_submit == 0 and wait_nr == 0 and !overflow` returns 0.
3. `flags = IORING_ENTER_GETEVENTS` if `wait_nr > 0 or overflow`, else 0.
4. `while (true)`: `self.enter_calls += 1;` then
   `return sys.enter(...) catch |err| switch (err) { error.Interrupted => continue, else => return err };`

Why is retrying with the same `to_submit` safe? In `io_uring_enter`, if anything was
submitted the syscall returns that count and swallows a wait error such as EINTR
(`if (!ret) ret = ret2;`). So `-EINTR` only reaches you when nothing was consumed.

### Hint 3 — Near-solution: submitAndWait

```zig
// src/ring.zig
pub fn submitAndWait(self: *Ring, wait_nr: u32) sys.Error!u32 {
    const to_submit = self.flushSq();
    const overflow = self.cqOverflowFlag();
    if (/* nothing to submit, nothing to wait for, no overflow */) return 0;
    var flags: u32 = 0;
    if (/* waiting, or overflow backlog to flush */) flags |= linux.IORING_ENTER_GETEVENTS;
    while (true) {
        self.enter_calls += 1;
        return sys.enter(self.fd, to_submit, wait_nr, flags) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
    }
}
```

### Hint 1 — Nudge: peekCqe, cqAdvance, cqeSeen

These three are mirror images of `getSqe`/`flushSq`, with the roles swapped: on the CQ,
the kernel writes the tail and you write the head.

### Hint 2 — Approach: peekCqe, cqAdvance, cqeSeen

- `peekCqe`: plain-read your head, acquire-load the tail, `if (head == tail) return
  null;`, otherwise return `&self.cq.cqes[head & self.cq.mask]`.
- `cqAdvance`: `@atomicStore(u32, self.cq.head, self.cq.head.* +% n, .release);`
- `cqeSeen`: `if (self.observer) |o| o.on_complete(o.ctx, cqe, sys.nowNs());` then
  `self.cqAdvance(1);`. Observer first: once the head moves, the slot is no longer yours.

### Hint 3 — Near-solution: peekCqe, cqAdvance, cqeSeen

```zig
// src/ring.zig
pub fn peekCqe(self: *Ring) ?*Cqe {
    const head = self.cq.head.*;                                  // ours: plain read
    const tail = @atomicLoad(u32, self.cq.tail, /* ordering? */); // kernel's
    if (head == tail) return null;
    return &self.cq.cqes[/* masked head */];
}
```

`cqAdvance` and `cqeSeen` are one and two lines respectively. Write them from Hint 2.

### Hint 1 — Nudge: waitCqe

You already have both halves: one function that looks without blocking, and one that
enters the kernel and waits for at least one completion.

### Hint 2 — Approach: waitCqe

`while (true) { if (self.peekCqe()) |cqe| return cqe; _ = try self.submitAndWait(1); }`.
Check first and enter second: if a CQE is already there, you save a syscall. Loop rather
than returning after one wait, because a wait can come back early (a signal while
`to_submit > 0`, see the `submitAndWait` hints).

### Hint 3 — Near-solution: waitCqe

Hint 2 *is* the function. If the `waitCqe submits pending SQEs itself` test times out,
your `submitAndWait(1)` is probably returning early without entering the kernel (check
the early-out condition), or entering without `IORING_ENTER_GETEVENTS`.

---

## Checkpoint

### What a stub looks like

Once stages 00 to 02 pass, the first run of stage 03 stops at the first TODO:

```terminal
$ ./quest test 03
...
── stage 03 — First light: NOP ──
  ✗ ringUsed is wrap-safe
      TODO(stage 03): ring.ringUsed: wrapping tail - head
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.


Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✗ stage 03 — First light: NOP

Stage 03 needs work. Fix it and run ./quest test 03 again.
```

### Three failures you might meet on the way

Plain `-` in `ringUsed` is caught at **compile time** (the call is `inline` with comptime
arguments; your line numbers will differ):

```terminal
$ ./quest test 03
building test binaries...
...
src/ring.zig:93:17: error: overflow of integer type 'u32' with value '-4294967292'
    return tail - head;
           ~~~~~^~~~~~
tests/stage03.zig:16:79: note: called inline here
...
✗ build failed: fix the compile errors above, then run ./quest test 03 again.
```

`submitAndWait` calls the still-stubbed `cqOverflowFlag`:

```terminal
$ ./quest test 03
...
  ✓ flushSq publishes the tail
  ✗ first light: a NOP comes back with its user_data
      TODO(stage 04): Ring.cqOverflowFlag: acquire-load sq flags & IORING_SQ_CQ_OVERFLOW
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.
```

`flushSq` stores a masked tail. Everything else passes:

```terminal
$ ./quest test 03
...
  ✓ submitAndWait(n) returns with n completions ready
  ✗ 1000 NOPs through a 4-entry ring (free-running counters)
      shared sq tail: expected 1000, got 0
      hint: store the free-running counter, never tail & mask
  ✓ cqAdvance(n) moves the head by n
  ✓ flushSq and cqeSeen report to ring.observer

  11 passed, 0 skipped, 1 failed
```

### Passing

```terminal
$ ./quest test 03
Proxy Quest · 01-xray · stages 00..03 · docker (aarch64-linux-musl)

building test binaries...
...
── stage 03 — First light: NOP ──
  ✓ ringUsed is wrap-safe
  ✓ cqeResult decodes res
  ✓ prepNop overwrites every field of a dirty SQE
  ✓ getSqe hands out consecutive slots without publishing them
  ✓ flushSq publishes the tail
  ✓ first light: a NOP comes back with its user_data
  ✓ peekCqe is null on an empty CQ
  ✓ waitCqe submits pending SQEs itself
  ✓ submitAndWait(n) returns with n completions ready
  ✓ 1000 NOPs through a 4-entry ring (free-running counters)
  ✓ cqAdvance(n) moves the head by n
  ✓ flushSq and cqeSeen report to ring.observer

  12 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP

All stages up to 03 pass. Next: ./quest test 04
```

Your first request made it into the kernel and back.

> [!NOTE]
> `xray nop` is listed for "stage 03/04", but its reap loop uses `Ring.copyCqes`, which
> you write in stage 04. Run it now and it panics with
> `TODO(stage 04): Ring.copyCqes: ...`. Run it at the end of the next stage, where it's
> the centrepiece.

**Before you move on, do an ordering audit.** Search `ring.zig` for every `sq.head`,
`sq.tail`, `cq.head`, `cq.tail` and `sq.flags`. Each access should be one of: an
`@atomicStore(.release)` of a counter you own, an `@atomicLoad(.acquire)` of a counter
the kernel owns, or a plain read of `cq.head` (yours). Anything else is a bug the tests
won't report.

---

## Stretch goal

1. **Read the barrier yourself.** Put your `flushSq` and `peekCqe` in a scratch file
   with `export` wrappers, then build both architectures:
   `zig build-obj scratch.zig -target aarch64-linux-musl -O ReleaseFast -femit-asm=a.s -fno-emit-bin`
   and the same with `x86_64-linux-musl`. Find the `stlr`/`ldar` on arm64 and their
   absence on x86. Then change `.release` to `.monotonic` and watch the `stlr` turn into
   `str`.
2. **Break the indirection array on purpose.** Write `sq.array[0] = 9999` (out of range),
   submit one NOP, and check `ring.sq.dropped.*` and `submit()`'s return value. Compare
   with `io_get_sqe` in `io_uring/io_uring.c`. Restore the identity mapping afterwards.
3. **Out-of-order `user_data`.** Prepare 3 NOPs, set `IOSQE_IO_DRAIN`
   (`linux.IOSQE_IO_DRAIN`) on the middle one's `sqe.flags`, and check whether the CQE
   order changes. Then read the `IOSQE_IO_DRAIN` section of io_uring_enter(2) and
   explain the result.
4. **Pin the counters near the wrap.** You can't set the kernel's counters, but you can
   unit-test the *logic*: write a test that drives `ringUsed`, a fake `getSqe` full check
   and a fake `peekCqe` comparison through `head = 0xFFFF_FFFC`, `tail = 0x0000_0003`.

---

## Further reading

- **Kernel source** (v6.5, the Docker Desktop kernel; read at
  https://github.com/torvalds/linux/tree/v6.5/io_uring):
  - `io_uring/io_uring.c`: the ordering comment at the top of the file;
    `io_submit_sqes`, `io_get_sqe`, `io_commit_sqring`, `io_init_req` (user_data copy),
    `__io_submit_flush_completions`, `io_cqring_wait`, and
    `SYSCALL_DEFINE6(io_uring_enter, ...)`.
  - `io_uring/io_uring.h`: `io_sqring_entries` (`smp_load_acquire(&rings->sq.tail) -
    ctx->cached_sq_head`) and `io_commit_cqring` (`smp_store_release` of the CQ tail).
  - `io_uring/nop.c`: the entire NOP implementation (about 10 lines).
  - `include/uapi/linux/io_uring.h`: `struct io_uring_sqe`, `struct io_uring_cqe`,
    `IORING_ENTER_*`, `IORING_SQ_*`.
- **Man pages**: io_uring(7) (the "Submission queue polling" and memory-ordering
  discussion, and the canonical C example with `io_uring_smp_store_release`),
  io_uring_enter(2) (`to_submit`, `min_complete`, `IORING_ENTER_GETEVENTS`),
  io_uring_setup(2) (`sq_off`/`cq_off`, the `array` indirection).
- **liburing**: `src/queue.c` (`__io_uring_flush_sq`, `io_uring_peek_batch_cqe`) and
  `src/include/liburing/barrier.h` (how C spells release/acquire).
- **Memory models**: Jeff Preshing, *Acquire and Release Semantics* and *Weak vs. Strong
  Memory Models* (preshing.com). Linux `Documentation/memory-barriers.txt` (the
  "ACQUIRE operations" / "RELEASE operations" sections). Arm *Learn the architecture:
  Memory Systems, Ordering, and Barriers* (developer.arm.com), for `LDAR`/`STLR`.
- **Zig**: the language reference sections on `@atomicLoad`, `@atomicStore` and
  `std.builtin.AtomicOrder` (`unordered`, `monotonic`, `acquire`, `release`, `acq_rel`,
  `seq_cst`), and wrapping operators. Compare your ring with
  `std/os/linux/IoUring.zig` (`get_sqe`, `flush_sq`, `cq_ready`, `cq_advance`) in
  `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/`. It's the ring we're deliberately
  *not* using, so read it after you pass.
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 03 contract), the module
  comment at the top of `src/ring.zig`, and `tests/stage03.zig`.
