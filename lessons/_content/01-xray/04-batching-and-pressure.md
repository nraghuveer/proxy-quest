---
id: 01-xray/04
title: "Batching & pressure"
slug: 04-batching-and-pressure
project: "X-Ray"
stage: 4
estimated_time: "75–100 min"
chips:
  - to_submit / min_complete
  - IORING_ENTER_GETEVENTS
  - syscall amortisation
  - SQ full
  - CQ overflow backlog
  - IORING_FEAT_NODROP
---

# Stage 04: Batching & pressure

Your ring works. One NOP goes in and one CQE comes out. Now ask the question that made
io_uring worth inventing: **what does each request cost, and how do you make it
cheaper?**

The answer is almost always "fewer syscalls". In this stage you'll measure it with your
own ring: 100,000 NOPs one at a time, then in batches of 8, 32, 256. Then you'll push the
ring until it runs out of room at both ends. On the SQ side you'll have more requests than
slots. On the CQ side the kernel will have more completions than you have room for, and
you'll see the kernel's quiet emergency mechanism, the **overflow backlog**, and the one
syscall flag that gets those completions back.

---

## Concept

### What a syscall costs

`io_uring_enter` is a real syscall: a trap into EL1 on arm64 (`svc #0`), an fd lookup,
the `uring_lock`, and a trip back out. In the Docker Desktop VM on Apple silicon, that
round trip costs about **400 ns**. A NOP itself costs almost nothing, because the kernel
only allocates a request, sets `res = 0` and posts a CQE. So with batch size 1 you're
paying for the syscall, not the work.

Here are real `xray nop` runs on this course's reference ring (`./quest run`, which is a
**Debug** build, on an M-series Mac):

```terminal
$ ./quest run -- nop --count 100000 --batch 1
100000 NOPs, batch 1: 100000 io_uring_enter calls, 475 ns/op
$ ./quest run -- nop --count 100000 --batch 2
100000 NOPs, batch 2: 50000 io_uring_enter calls, 282 ns/op
$ ./quest run -- nop --count 100000 --batch 4
100000 NOPs, batch 4: 25000 io_uring_enter calls, 186 ns/op
$ ./quest run -- nop --count 100000 --batch 8
100000 NOPs, batch 8: 12500 io_uring_enter calls, 140 ns/op
$ ./quest run -- nop --count 100000 --batch 16
100000 NOPs, batch 16: 6250 io_uring_enter calls, 111 ns/op
$ ./quest run -- nop --count 100000 --batch 32
100000 NOPs, batch 32: 3125 io_uring_enter calls, 101 ns/op
$ ./quest run -- nop --count 100000 --batch 64
100000 NOPs, batch 64: 1563 io_uring_enter calls, 86 ns/op
$ ./quest run -- nop --count 100000 --batch 128
100000 NOPs, batch 128: 782 io_uring_enter calls, 92 ns/op
$ ./quest run -- nop --count 100000 --batch 256
100000 NOPs, batch 256: 391 io_uring_enter calls, 82 ns/op
```

The syscall count is exactly `ceil(count / batch)`: `1563 = ⌈100000 / 64⌉`. Your ring
should match these counts **exactly**, and the tests check this (64 vs 8). The times
will vary from run to run (batch 128 being slower than 64 above is just noise), but the
shape will be the same:

```diagram
 ns/op (Debug build)
 475 ┤█
     │█
 282 ┤█ █
 186 ┤█ █ █
 140 ┤█ █ █ █
 111 ┤█ █ █ █ █
 101 ┤█ █ █ █ █ █
  82 ┤█ █ █ █ █ █ █ █ █      ← floor: your own code (getSqe, prep, copy) + kernel per-op work
     └┬─┬─┬─┬─┬─┬─┬─┬─┬─
      1 2 4 8 16 32 64 128 256   batch
```

A simple model fits the data surprisingly well:

```diagram
  cost per op  ≈  c  +  S / B

  S = syscall round trip, shared by the whole batch   ≈ 395 ns
  c = per-op work (user + kernel), not shared          ≈  81 ns  (Debug)
  B = batch size

  check B = 8:   81 + 395/8 ≈ 130 ns    measured 140 ns
```

Most of `c` is your own code compiled in **Debug**. Build the same ring with
`-Doptimize=ReleaseFast` and run it directly (see Stretch goal):

```terminal
$ for b in 1 8 32 256; do docker run --rm --security-opt seccomp=unconfined \
    -v "$PWD/zig-out/bin":/quest:ro alpine:3.20 /quest/xray nop --count 100000 --batch $b; done
100000 NOPs, batch 1: 100000 io_uring_enter calls, 421 ns/op
100000 NOPs, batch 8: 12500 io_uring_enter calls, 72 ns/op
100000 NOPs, batch 32: 3125 io_uring_enter calls, 36 ns/op
100000 NOPs, batch 256: 391 io_uring_enter calls, 23 ns/op
```

At batch 1 the optimised build barely helps (421 vs 475 ns), because the syscall
dominates and the compiler can't optimise the kernel. At batch 256 it's 3.5× faster
(23 vs 82 ns), because what's left is your code. **That's the reason io_uring exists:
once the syscall is amortised, your own hot loop is the bottleneck, and you can fix
that.**

> [!INSIGHT]
> **Under the hood: why the batch shares the cost.** Inside `io_uring_enter`, the kernel
> takes `ctx->uring_lock` once, calls `io_submit_sqes(ctx, to_submit)`, which loops over
> SQEs with one `io_submit_state` (batched request allocation, batched completion
> flushing), then posts all the CQEs in one `__io_submit_flush_completions`, which does
> **one** `smp_store_release` of the CQ tail and one `io_commit_sqring` store of the SQ
> head for the whole batch. Entry, lock, fd lookup and exit are paid once per syscall,
> not once per SQE. Your side does the same: one release store of `*sq.tail` per flush and
> one release store of `*cq.head` per `copyCqes`.

### `io_uring_enter`'s three knobs

```zig
// src/sys.zig (stage 01)
pub fn enter(fd: fd_t, to_submit: u32, min_complete: u32, flags: u32) Error!u32
```

- **`to_submit`**: "consume up to this many SQEs from the SQ." The kernel takes
  `min(to_submit, tail - cached_head)` (also clamped to `sq_entries`).
- **`min_complete`**: "don't return until this many CQEs are ready." It's **ignored
  unless `IORING_ENTER_GETEVENTS` is set**, and the kernel clamps it to `cq_entries`.
- **`IORING_ENTER_GETEVENTS`**: "do the completion side": run pending task_work, flush
  the CQ overflow backlog into the ring, then wait in `io_cqring_wait()` until
  `min_complete` CQEs are present.

| `to_submit` | `min_complete` | `GETEVENTS` | the kernel... | your function |
|---|---|---|---|---|
| 0 | 0 | no | does nothing useful | **skip the syscall** |
| N | 0 | no | submits N, returns | `submit()` |
| N | M | yes | submits N, waits for M | `submitAndWait(M)` |
| 0 | M | yes | just waits for M | `waitCqe()` with nothing pending |
| 0 | 0 | yes | flushes overflow and task_work, returns immediately | `copyCqes` when the overflow flag is set |
| N | M | **no** | submits N, **ignores M**, returns | a bug |

The last row is the classic mistake: you pass `min_complete = 8`, forget the flag, and
get back immediately with an empty CQ. The first row is what the `submit with nothing to
do makes no syscall` test checks. A syscall that does nothing costs the same ~400 ns as
one that does a lot.

> [!GOTCHA]
> **`min_complete` without `IORING_ENTER_GETEVENTS` is silently ignored.** The kernel
> only reaches `io_cqring_wait()` inside `if (flags & IORING_ENTER_GETEVENTS)`. If
> `submitAndWait(8)` returns and `cqReady()` is less than 8 with no overflow involved,
> check your flags first.

### Accounting: three subtractions

All three are wrapping subtractions of free-running counters, exactly like `ringUsed`
from stage 03:

```diagram
  SQ  ─────────┬─────────────────────┬───────────────────┬──────
               │ published, waiting  │ handed out, not   │
           *sq.head               *sq.tail          sq.sqe_tail
           (acquire)             = sqe_head            (local)
               ◀────────── sqPending() ────────────────▶
               sqSpaceLeft() = entries - sqPending()

  CQ  ─────────┬─────────────────────┬────────────────────────────
               │ posted, unreaped    │ free for the kernel
           *cq.head               *cq.tail
            (yours)               (acquire)
               ◀──── cqReady() ─────▶
```

`sqPending` counts from `sqe_tail`, not from the shared tail. An SQE you've handed out
but not yet published still occupies a slot. If you counted only published SQEs,
`getSqe` could hand that slot out a second time.

### SQ full

An 8-entry SQ after 8 `getSqe` calls and no submit:

```memstrip
slots: 8
used: 0-7
head: 0
tail: 8
```

The 9th `getSqe` must return `null`. Handing out `sqes[8 & 7] = sqes[0]` would overwrite
an SQE the kernel hasn't read yet, and that SQE would silently become a different
request. After `submitAndWait(8)` the kernel's `io_commit_sqring` moves `*sq.head` to 8,
and all 8 slots are free again. Note that the CQEs are still waiting in the CQ: **SQ
space and CQ space are independent**.

`getSqeAuto` is the convenience wrapper most code wants: try `getSqe`. If the SQ is full,
`submit()` (one syscall, which makes the kernel consume everything published) and try
once more. Why can it still fail? Because "submit" doesn't guarantee "consumed". The
kernel can stop early: `io_submit_sqes` breaks out on a request allocation failure
(returning `-EAGAIN` if it consumed nothing), and with SQPOLL (Project 5) a kernel thread
consumes at its own pace. That's when you return `error.SubmissionQueueFull` and let the
caller decide what to do, rather than spinning.

```diagram
 getSqeAuto × 6 on a 4-entry ring (test: "getSqeAuto submits when the SQ is full")

  call  getSqe()   action                          enter_calls
  1     slot 0     -                               0
  2     slot 1     -                               0
  3     slot 2     -                               0
  4     slot 3     -                               0
  5     null       submit(): flush 4, enter(4,0,0)  1   → kernel head = 4
                   getSqe() → slot 0 (4 & 3)
  6     slot 1     -                               1
```

### Batch reaping with `copyCqes`

`peekCqe` + `cqeSeen` does one release store per CQE. `copyCqes(out, wait_nr)` reaps a
whole batch: it copies `n = min(cqReady(), out.len)` CQEs **by value** into your buffer,
indexing `cqes[(head +% i) & mask]`, then advances the head **once** by `n`. Copying is
what makes the single advance safe. After the head store the kernel may overwrite those
slots, but you're holding copies.

The batch can wrap around the end of the CQE array, and indexing each element with
`(head +% i) & mask` takes care of that. Here is an 8-slot CQ with head at slot 6 and 4
ready, so the batch is slots 6, 7, 0, 1:

```diagram
  slot:     0     1     2     3     4     5     6     7
          [ C ] [ D ] [   ] [   ] [   ] [   ] [ A ] [ B ]
                       ▲                       ▲
                    tail (…10 & 7 = 2)       head (…6 & 7 = 6)

  out[0..4] = A, B, C, D        (head+0)&7=6, (head+1)&7=7, (head+2)&7=0, (head+3)&7=1
```

> [!GOTCHA]
> **`out` can be smaller than what's ready.** The test `copyCqes handles CQ wrap-around
> and small output buffers` reaps with `out: [3]Cqe` from a 4-entry ring (8 CQEs), 40
> times over. Copy `min(ready, out.len)`, advance by exactly that, and leave the rest for
> the next call. Advancing by `ready` instead silently throws completions away.

### CQ overflow: when completions have nowhere to go

`io_uring_setup` gives you `cq_entries = 2 × sq_entries` by default (stage 01). If you
reap what you submit, that's plenty: at most `sq_entries` requests are in flight per
submit. But nothing **forces** you to reap. Submit 4 NOPs three times on a 4-entry ring
(8-slot CQ) without reaping, and the kernel has 12 completions and 8 slots.

What does the kernel do with completion #9? It depends on one feature bit.

**Before Linux 5.5 (no `IORING_FEAT_NODROP`)** the CQE was dropped and
`*cq.overflow` (the kernel's `rings->cq_overflow`) was incremented. Your request finished,
but you'd never hear about it.

**Since 5.5, with `IORING_FEAT_NODROP`** (your stage 01 `features` line shows it), the
kernel keeps the completion on a private list. Here is the path in Linux 6.5,
`io_uring/io_uring.c`:

1. Posting a CQE goes through `__io_get_cqe()`, which returns `NULL` when the ring is
   full. It *also* returns `NULL` whenever the overflow list is non-empty: *"Posting into
   the CQ when there are pending overflowed CQEs may break ordering guarantees [...]
   Force overflow the completion."* Once the backlog exists, every new CQE joins the back
   of it.
2. On `NULL`, `io_cqring_event_overflow()` `kmalloc`s an `io_overflow_cqe` (charged to
   your memory cgroup, `GFP_ATOMIC | __GFP_ACCOUNT`), fills in `user_data`/`res`/`flags`,
   and `list_add_tail`s it onto `ctx->cq_overflow_list`.
3. When that list goes from empty to non-empty, it sets the kernel-internal
   `IO_CHECK_CQ_OVERFLOW_BIT` and does
   `atomic_or(IORING_SQ_CQ_OVERFLOW, &ctx->rings->sq_flags)`. **That's the bit you can
   see**, in the *SQ* ring's `flags` word (not the CQ ring).
4. The backlog is moved back into the CQ only by `__io_cqring_overflow_flush()`, which
   copies as many as fit and, once the list is empty, clears both bits
   (`atomic_andnot(IORING_SQ_CQ_OVERFLOW, ...)`).
5. On this non-SQPOLL path, the flush is called from **`io_cqring_wait()`**, and
   `io_uring_enter` only calls that **if you pass `IORING_ENTER_GETEVENTS`**.

```diagram
 the "CQ overflow: with NODROP nothing is lost" test, 4-entry SQ, 8-entry CQ

  submit #1   NOPs 0-3   → CQ [0 1 2 3 . . . .]          ready 4
  submit #2   NOPs 4-7   → CQ [0 1 2 3 4 5 6 7]          ready 8   (full)
  submit #3   NOPs 8-11  → CQ full → kmalloc ×4 → backlog: 8 → 9 → 10 → 11
                           sq_flags |= IORING_SQ_CQ_OVERFLOW
                           *cq.overflow == 0           (nothing *lost*)

  copyCqes(out[3]) ×3    → 0 1 2 | 3 4 5 | 6 7        CQ empty, backlog still 4
  copyCqes(out[3])       → ready == 0 && overflow flag
                           → submitAndWait(0) → enter(0, 0, GETEVENTS)
                              → io_cqring_wait → __io_cqring_overflow_flush
                              → CQ [8 9 10 11 ...], flag cleared
                         → 8 9 10
  copyCqes(out[3])       → 11                         all 12 in order ✓
```

> [!GOTCHA]
> **The backlog only comes back with `GETEVENTS`.** Peeking at the CQ never brings it
> back: the kernel isn't running while you peek. A plain `submit()` with nothing to
> submit is skipped entirely (row 1 of the table). Even an `enter(N, 0, 0)` that submits
> doesn't flush it on this path. This is exactly what the test catches:
> `CQEs recovered: expected 12, got 8`. You need *both* halves: `copyCqes` must call into
> the kernel when nothing is ready but the flag is set, **and** `submitAndWait` must not
> skip the syscall when the flag is set, and must add `GETEVENTS` when it is.

> [!NOTE]
> **`*cq.overflow` is a count of *dropped* CQEs, not backlogged ones.** The name is
> historical, from before NODROP. With NODROP it only increases if the overflow
> `kmalloc` fails (`io_account_cq_overflow`). In that case the kernel also sets
> `IO_CHECK_CQ_DROPPED_BIT`, and your next waiting `io_uring_enter` fails with
> **`EBADR`**. io_uring_enter(2) describes this as *"extremely rare and indicates the
> machine is running critically low on memory."* The same man page documents `EBUSY` for
> overcommitting the CQ ("the application should wait for some completions and try
> again"). Our `sys.unwrap` maps `EBUSY` to `error.DeviceBusy`, and `EBADR` falls into
> `error.Unexpected`.

> [!INSIGHT]
> **Under the hood: overflow is a pressure signal, not a feature.** Each backlogged CQE
> is a separate kernel allocation and a linked-list node, taken under
> `completion_lock`, and it pushes every *later* CQE onto the slow path too (step 1
> above), until you drain. A ring in steady overflow is slower than a ring with the
> right size. When `cqOverflowFlag()` shows up in your stage 08 X-Ray view, the fix is to
> reap more often or to size the CQ up front with `InitOptions{ .cq_entries = ... }`
> (`IORING_SETUP_CQSIZE`, stage 02), not to depend on NODROP. In Project 3, multishot
> RECV makes one SQE produce *many* CQEs, and then the 2× rule no longer protects you at
> all.

---

## Goal

- `sqPending`, `sqSpaceLeft`, `cqReady` and `cqOverflowFlag` report ring occupancy
  without making a syscall.
- The 9th `getSqe` on an 8-ring returns `null`, and `getSqeAuto` turns "full" into exactly
  one `io_uring_enter`.
- 64 NOPs cost exactly 64 syscalls one by one and exactly **8** in batches of 8, and an
  idle `submit()` costs **0**.
- `copyCqes` reaps in order across the wrap, into buffers of any size.
- 12 completions pushed into an 8-slot CQ all come back, in order, with
  `*cq.overflow == 0`.

`./quest test 04` goes green, and `./quest run -- nop` reproduces the syscall counts above.

---

## Your task

All in **`projects/01-xray/src/ring.zig`**. Tests: `projects/01-xray/tests/stage04.zig`.

### 1. `Ring.sqPending`

```zig
// src/ring.zig
pub fn sqPending(self: *Ring) u32
```

`sqe_tail -% acquire(*sq.head)`: SQEs handed out that the kernel hasn't consumed,
whether or not they've been flushed. **Test:** `getSqe returns null when the SQ is full`
(8 after eight `getSqe`s, 0 after `submitAndWait(8)`).

### 2. `Ring.sqSpaceLeft`

```zig
// src/ring.zig
pub fn sqSpaceLeft(self: *Ring) u32
```

`entries - sqPending()`. **Test:** same test, 8 on a fresh ring, 0 when full, 8 again
after submitting.

### 3. `Ring.cqReady`

```zig
// src/ring.zig
pub fn cqReady(self: *Ring) u32
```

`acquire(*cq.tail) -% *cq.head`. **Tests:** `a batch of 8 NOPs costs one io_uring_enter`
(`cqReady() == 8`), `copyCqes reaps a whole batch in order` (0 after the copy).

### 4. `Ring.cqOverflowFlag`

```zig
// src/ring.zig
pub fn cqOverflowFlag(self: *Ring) bool
```

Acquire-load `*sq.flags`, test `linux.IORING_SQ_CQ_OVERFLOW`. If you wrote it in stage 03
as recommended, you're done. **Test:** `CQ overflow: with NODROP nothing is lost` (set
with 12 unreaped CQEs, clear after draining).

### 5. Revisit `Ring.submitAndWait`

No new code if you followed stage 03 exactly, but this is where it gets tested:

- `enter_calls += 1` per `io_uring_enter`, including EINTR retries. **Tests:** `a batch
  of 8 NOPs costs one io_uring_enter` (delta 1), `batching: 64 NOPs one-by-one vs in
  batches of 8` (64 and 8).
- No syscall when `to_submit == 0`, `wait_nr == 0` and the overflow flag is clear.
  **Test:** `submit with nothing to do makes no syscall` (delta 0).
- When the overflow flag is set: don't skip, and set `IORING_ENTER_GETEVENTS` even if
  `wait_nr == 0`. **Test:** the overflow test.

### 6. `Ring.getSqeAuto`

```zig
// src/ring.zig
pub fn getSqeAuto(self: *Ring) (sys.Error || error{SubmissionQueueFull})!*Sqe
```

`getSqe()`. If that's `null`, `submit()` once and `getSqe()` again. If it's still `null`,
return `error.SubmissionQueueFull`. **Test:** `getSqeAuto submits when the SQ is full`
(6 calls on a 4-ring cost exactly **1** enter, and all 6 `user_data`s come back in order).

### 7. `Ring.copyCqes`

```zig
// src/ring.zig
pub fn copyCqes(self: *Ring, out: []Cqe, wait_nr: u32) sys.Error!u32
```

1. `ready = cqReady()`. If `ready < wait_nr`, **or** `ready == 0` and the overflow flag
   is set, call `submitAndWait(wait_nr)` and re-read `ready`.
2. `n = min(ready, out.len)`. Copy `cqes[(head +% i) & mask]` into `out[i]` for
   `i in 0..n`, calling `observer.on_complete` for each copied CQE (if set).
3. `cqAdvance(n)` **once**. Return `n`.

**Tests:** `copyCqes reaps a whole batch in order` (user_data 100..107, cq head 8),
`copyCqes handles CQ wrap-around and small output buffers` (40 NOPs, `out` of 3, strict
order), `copyCqes(out, wait_nr) waits for wait_nr completions` (4 unsubmitted SQEs,
`wait_nr = 4`, must submit and wait itself, 5 s watchdog), and the overflow test.

---

## Hints

### Hint 1 — Nudge: sqPending, sqSpaceLeft, cqReady

Each is one line built from `ringUsed` and one acquire load. The only real question is
which counter is the "head" and which is the "tail" in each case, and which of them the
kernel owns.

### Hint 2 — Approach: sqPending, sqSpaceLeft, cqReady

- `sqPending`: `ringUsed(acquire(sq.head), self.sq.sqe_tail)`. Use the **local**
  `sqe_tail`, not `*sq.tail`.
- `sqSpaceLeft`: `self.sq.entries - self.sqPending()`. This can't underflow, because
  `getSqe` never lets pending exceed `entries`.
- `cqReady`: `ringUsed(self.cq.head.*, acquire(cq.tail))`.

### Hint 3 — Near-solution: sqPending, sqSpaceLeft, cqReady

```zig
// src/ring.zig
pub fn sqPending(self: *Ring) u32 {
    return ringUsed(@atomicLoad(u32, self.sq.head, .acquire), /* local tail */);
}
pub fn cqReady(self: *Ring) u32 {
    return ringUsed(/* your head, plain */, @atomicLoad(u32, self.cq.tail, .acquire));
}
```

### Hint 1 — Nudge: getSqeAuto

You have `getSqe` (which never blocks) and `submit` (which frees SQ slots). Try once,
make room once, try once more. Don't loop: a loop that spins on a ring the kernel isn't
draining is a hang.

### Hint 2 — Approach: getSqeAuto

`if (self.getSqe()) |sqe| return sqe;` then `_ = try self.submit();` then
`return self.getSqe() orelse error.SubmissionQueueFull;`. The return type
`(sys.Error || error{SubmissionQueueFull})!*Sqe` already lets `try` pass `submit`'s
errors through.

### Hint 3 — Near-solution: getSqeAuto

Hint 2 is the whole function: three statements. If the test reports `enter_calls after
6 getSqeAuto on a 4-entry ring` as 0, your `submit()` isn't entering the kernel (look at
the early-out in `submitAndWait`). If it reports 2 or more, you're submitting on every
call instead of only when `getSqe` fails.

### Hint 1 — Nudge: copyCqes

Split it into a "should I enter the kernel first?" decision and a plain copy loop. The
decision has two triggers, and the overflow test is about the second one.

### Hint 2 — Approach: copyCqes

1. `var ready = self.cqReady();`
2. `if (ready < wait_nr or (ready == 0 and self.cqOverflowFlag()))`, then
   `_ = try self.submitAndWait(wait_nr);` and `ready = self.cqReady();`. With
   `wait_nr == 0` and the flag set, `submitAndWait` makes `enter(…, 0, GETEVENTS)`,
   which flushes the backlog.
3. `const n: u32 = @intCast(@min(ready, out.len));`, and read `head = self.cq.head.*`
   once.
4. `for (0..n) |i|`: `out[i] = self.cq.cqes[(head +% @as(u32, @intCast(i))) & self.cq.mask];`,
   then call the observer with `&out[i]` (your copy). Get `now` once before the loop, and
   only if an observer is set.
5. `self.cqAdvance(n);` and `return n;`.

Why only when `ready == 0`? If CQEs are ready, drain those first. The flush can only move
backlog entries into **free** slots (`__io_cqring_overflow_flush` returns early when the
ring is full), so entering the kernel while the CQ is still full is a wasted syscall.

### Hint 3 — Near-solution: copyCqes

```zig
// src/ring.zig
pub fn copyCqes(self: *Ring, out: []Cqe, wait_nr: u32) sys.Error!u32 {
    var ready = self.cqReady();
    if (ready < wait_nr or (/* empty but the kernel holds a backlog */)) {
        _ = try self.submitAndWait(wait_nr);
        ready = self.cqReady();
    }
    const n: u32 = @intCast(@min(ready, out.len));
    const head = self.cq.head.*;
    const now = if (self.observer != null) sys.nowNs() else 0;
    for (0..n) |i| {
        out[i] = self.cq.cqes[/* (head + i) wrapping, then masked */];
        if (self.observer) |o| o.on_complete(o.ctx, &out[i], now);
    }
    self.cqAdvance(n);
    return n;
}
```

### Hint 1 — Nudge: submitAndWait's overflow path

Look at the early-out and the flags line. Which one would keep a ring with an empty CQ,
an empty SQ and a full backlog from ever entering the kernel?

### Hint 2 — Approach: submitAndWait's overflow path

Read `const overflow = self.cqOverflowFlag();` right after `flushSq()`. Add `and
!overflow` to the early-out condition, and `or overflow` to the GETEVENTS condition. Two
small changes, and the backlog can drain.

### Hint 3 — Near-solution: submitAndWait's overflow path

```zig
// src/ring.zig (inside submitAndWait)
if (to_submit == 0 and wait_nr == 0 and !overflow) return 0;
var flags: u32 = 0;
if (wait_nr > 0 or overflow) flags |= linux.IORING_ENTER_GETEVENTS;
```

---

## Checkpoint

### The stub

With stage 03 done, stage 04 stops at its first TODO:

```terminal
$ ./quest test 04
...
── stage 04 — Batching & pressure ──
  ✗ getSqe returns null when the SQ is full
      TODO(stage 04): Ring.sqSpaceLeft: entries - sqPending()
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.


Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✗ stage 04 — Batching & pressure

Stage 04 needs work. Fix it and run ./quest test 04 again.
```

### The overflow trap

Here is what you get when everything works except the overflow path, which is the most
common last bug in this stage:

```terminal
$ ./quest test 04
...
── stage 04 — Batching & pressure ──
  ✓ getSqe returns null when the SQ is full
  ✓ a batch of 8 NOPs costs one io_uring_enter
  ✓ submit with nothing to do makes no syscall
  ✓ copyCqes reaps a whole batch in order
  ✓ copyCqes handles CQ wrap-around and small output buffers
  ✓ copyCqes(out, wait_nr) waits for wait_nr completions
  ✓ getSqeAuto submits when the SQ is full
  ✓ batching: 64 NOPs one-by-one vs in batches of 8
  ✗ CQ overflow: with NODROP nothing is lost
      CQEs recovered: expected 12, got 8
      hint: after the CQ drains, the 4 overflowed CQEs only come back if you io_uring_enter with IORING_ENTER_GETEVENTS: copyCqes must do that when nothing is ready but cqOverflowFlag() is set

  8 passed, 0 skipped, 1 failed
```

Eight came back, the four in the kernel's backlog never did, and the overflow flag is
still set.

### Passing

```terminal
$ ./quest test 04
Proxy Quest · 01-xray · stages 00..04 · docker (aarch64-linux-musl)

building test binaries...
...
── stage 04 — Batching & pressure ──
  ✓ getSqe returns null when the SQ is full
  ✓ a batch of 8 NOPs costs one io_uring_enter
  ✓ submit with nothing to do makes no syscall
  ✓ copyCqes reaps a whole batch in order
  ✓ copyCqes handles CQ wrap-around and small output buffers
  ✓ copyCqes(out, wait_nr) waits for wait_nr completions
  ✓ getSqeAuto submits when the SQ is full
  ✓ batching: 64 NOPs one-by-one vs in batches of 8
  ✓ CQ overflow: with NODROP nothing is lost

  9 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✓ stage 04 — Batching & pressure

All stages up to 04 pass. Next: ./quest test 05
```

### Now measure your own ring

`xray nop` (in `src/main.zig`, pre-supplied) creates a ring with
`max(batch, 8)` entries, then loops: `getSqe` + `prepNop` × batch, one
`submitAndWait(batch)`, then `copyCqes(&cqes, 0)` until the batch is reaped. It prints
`enter_calls` and the time per op:

```terminal
$ ./quest run -- nop
100000 NOPs, batch 1: 100000 io_uring_enter calls, 409 ns/op
$ ./quest run -- nop --count 100000 --batch 32
100000 NOPs, batch 32: 3125 io_uring_enter calls, 101 ns/op
$ ./quest run -- nop --count 100000 --batch 256
100000 NOPs, batch 256: 391 io_uring_enter calls, 82 ns/op
```

The syscall counts must match exactly. Your times won't, but the 4–5× drop from batch 1
to batch 32 should be there. If batch 32 shows **more** than 3125 calls, something is
entering the kernel when it doesn't need to: most likely `copyCqes` calling
`submitAndWait` while CQEs are already ready.

---

## Stretch goal

1. **Measure an optimised build.** `./quest run` builds in Debug. Add `-O ReleaseFast`
   (or set `QUEST_OPTIMIZE=ReleaseFast`) to build the CLI optimised:

   ```terminal
   $ ./quest run -O ReleaseFast -- nop --count 100000 --batch 256
   building xray with -Doptimize=ReleaseFast
   100000 NOPs, batch 256: 391 io_uring_enter calls, 23 ns/op
   ```

   Fit `c + S/B` to your numbers. Did `S` change between Debug and ReleaseFast? (It
   shouldn't: it's kernel time.)
2. **Starve the CQ on purpose.** On `Ring.init(4, .{})`, submit 4 NOPs 100 times without
   reaping, then drain with `copyCqes`. Do all 400 come back? Watch
   `cqOverflowFlag()` and `*cq.overflow`. Then repeat with
   `Ring.init(4, .{ .cq_entries = 512 })` and confirm the flag never sets.
3. **One syscall per loop.** `xray nop` makes one `io_uring_enter` per batch, which both
   submits *and* waits. Write a variant that pipelines: publish batch k+1 *before* reaping
   batch k, so each `submitAndWait` submits new work and waits for old work. Does it beat
   plain batching for NOPs? (Hint: NOPs complete inline, so think about why it can't.)
   Keep the idea for stage 05, where completions really are asynchronous.
4. **Read the kernel's side of a full SQ.** Find `io_sqring_full()` in
   `io_uring/io_uring.h` and its caller, `io_uring_poll()` in `io_uring/io_uring.c`. What
   does it mean for an io_uring fd to be *writable* (`EPOLLOUT`) in `poll(2)`/`epoll`, and
   what's the readable (`EPOLLIN`) condition next to it?

---

## Further reading

- **Kernel source** (v6.5, https://github.com/torvalds/linux/tree/v6.5/io_uring):
  - `io_uring/io_uring.c`: `SYSCALL_DEFINE6(io_uring_enter, ...)` (where
    `IORING_ENTER_GETEVENTS` leads to `io_cqring_wait`, and `min_complete` is clamped to
    `cq_entries`), `io_cqring_wait` (`io_cqring_overflow_flush` before checking
    `min_events`; `-EBADR` on `IO_CHECK_CQ_DROPPED_BIT`), `__io_get_cqe` (the "force
    overflow" ordering rule), `io_cqring_event_overflow`, `__io_cqring_overflow_flush`,
    `io_account_cq_overflow`, `__io_submit_flush_completions`, `io_submit_sqes`.
  - `io_uring/io_uring.h`: `io_sqring_entries`, `io_sqring_full`, `io_commit_cqring`.
  - `include/uapi/linux/io_uring.h`: `IORING_ENTER_GETEVENTS`, `IORING_SQ_CQ_OVERFLOW`,
    `IORING_FEAT_NODROP`, `IORING_SETUP_CQSIZE`.
- **Man pages**: io_uring_enter(2) (`to_submit`, `min_complete`, `GETEVENTS`, and the
  `EBUSY` and `EBADR` entries), io_uring_setup(2) (`IORING_FEAT_NODROP`,
  `IORING_SETUP_CQSIZE`, `cq_entries`), io_uring(7). From liburing:
  io_uring_peek_batch_cqe(3), io_uring_cq_has_overflow(3), io_uring_sq_space_left(3),
  io_uring_cq_ready(3).
- **liburing**: `src/queue.c`, especially `cq_ring_needs_flush` and the
  `IORING_ENTER_GETEVENTS` handling in `_io_uring_get_cqe` / `io_uring_peek_batch_cqe`,
  which does the same "flush the backlog when empty" step as your `copyCqes`.
- **Zig std** (`/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux/IoUring.zig`):
  `copy_cqes`, `cq_ring_needs_flush`, `sq_ready`, `cq_ready`. Compare with your versions
  after you pass. Note that the std uses `.unordered` loads for `sq.flags` where this
  course uses `.acquire`, and think about whether that matters for a flag that only
  triggers a syscall.
- **Background**: Jens Axboe, *Efficient IO with io_uring* (kernel.dk/io_uring.pdf),
  the sections on the ring layout and on what happens when the CQ ring overflows (this
  paper predates NODROP, so it describes the old "drop and count" behaviour).
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 04 contract), `src/main.zig`
  (`cmdNop`), `tests/stage04.zig`.
