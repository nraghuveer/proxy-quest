---
id: 01-xray/08
title: "X-Ray vision"
slug: 08-xray-vision
project: "X-Ray"
stage: 8
estimated_time: "2.5–3 h"
chips:
  - log2 histograms
  - percentiles from buckets
  - observer hooks
  - syscall-free ring sampling
  - TIMEOUT as a ticker
  - ANSI TUI
---

# Stage 08: X-Ray vision

You have a working proxy on a ring you built from scratch. Right now it's a black box,
though: bytes go in, bytes come out, and in between there's a shared memory region full
of counters you can't see. In this last stage you give the project its name. You'll make
every SQE and CQE leave a trace, fold those traces into per-opcode latency histograms,
read the ring's occupancy straight out of shared memory without a single syscall, and
draw all of it live in the terminal while real traffic flows.

At the end you'll look at your own numbers and they'll tell you true things about your
code and about the kernel. You'll see an op that hops to a worker thread, an op that
mostly measures how long a human takes to type, and an "error" counter that's mostly
not errors.

---

## Concept

### Where the measurements come from

Back in stage 03 you wired a `ring.Observer` into two places, and they've been quietly
waiting for this stage ever since:

```diagram
   your code                       Ring                          kernel
 ─────────────                ──────────────                ─────────────
 getSqe() + prep*  ─────────▶ local sqe_tail++
                              (invisible to the kernel)

 submitAndWait()   ─────────▶ flushSq():
                                for each new SQE:
                                  observer.on_submit(sqe, t0)   ◀── t0 = nowNs()
                                store-release sq.tail
                              io_uring_enter ─────────────────▶ consume SQEs, run ops
                                                                ...
                                                                post CQE, bump cq.tail
 peekCqe() / copyCqes() ◀──── load-acquire cq.tail
 cqeSeen(cqe)      ─────────▶ observer.on_complete(cqe, t1)     ◀── t1 = nowNs()
                              store-release cq.head

 latency(op) = t1 − t0  =  [wait until enter] + [kernel time] + [CQE waiting to be reaped]
```

So the latency we measure is **publish to reap**. That's the latency *your application*
experiences, and it includes the time a finished CQE sat in the CQ while your loop was
busy with something else. Here that's what we want. (In stage 05 `readBlocks` you
measured the same thing by hand.)

`nowNs()` is `clock_gettime(CLOCK_MONOTONIC)`. Zig's `std.os.linux.clock_gettime` calls
it through the **vDSO** (`lib/std/os/linux.zig`, `vdso_clock_gettime`), a kernel-provided
function mapped into your process, so a timestamp costs a few tens of nanoseconds and no
syscall. Instrumentation that made syscalls would distort what it measures.

`Stats` is the observer. On submit it remembers `(opcode, t0)` keyed by `user_data`, and
on complete it looks that up, removes it, and records `t1 - t0` in that opcode's
histogram:

```diagram
 Stats
 ┌──────────────────────────────────────────────────────────────────────────┐
 │ pending: AutoHashMapUnmanaged(u64 user_data → { op, t0 })                 │
 │   0x0000000000000001 → { ACCEPT,  1_204_551_002 }    encode(.accept, 0)   │
 │   0x0000000000000003 → { RECV,    1_204_561_870 }    encode(.recv_client,0)│
 │   0x0000000000000005 → { RECV,    1_204_561_901 }    encode(.recv_upstream,0)│
 │                                                                          │
 │ ops: [64]Histogram      indexed by @intFromEnum(opcode)                  │
 │   [0] NOP  [11] TIMEOUT  [13] ACCEPT  [16] CONNECT  [19] CLOSE           │
 │   [26] SEND  [27] RECV  [34] SHUTDOWN   ...                              │
 │                                                                          │
 │ inflight, max_inflight, submitted, completed, errors, untracked          │
 └──────────────────────────────────────────────────────────────────────────┘
```

> [!GOTCHA]
> **`user_data` must be unique among in-flight ops.** `pending` is keyed by `user_data`.
> If two ops in flight at the same time share one, the second `put` overwrites the first,
> and its completion lands as `untracked`. Your proxy's encoding is safe: each pipe has
> exactly one op in flight, and ACCEPT and the tick use different op codes. That's one
> more reason the stage 07 design pays off. The `proxied session` test checks
> `untracked == 0`.

### Log-bucket histograms: constant memory, O(1) record

You can't keep every latency sample (a busy proxy produces millions a second), and a
mean hides everything interesting. A **log2 histogram** keeps one counter per power of
two:

```diagram
 bucket b      range of values (ns)              width       example
 ────────────────────────────────────────────────────────────────────────────
   0           0                                  1
   1           1                                  1
   2           2 ..          3                    2
   3           4 ..          7                    4
   4           8 ..         15                    8          10 ns
   ...
  10         512 ..      1,023                  512          1 µs NOP
  11       1,024 ..      2,047                1,024
  ...
  16      32,768 ..     65,535               32,768          50 µs RECV
  ...
  20     524,288 ..  1,048,575              524,288          1 ms
  21   1,048,576 ..  2,097,151            1,048,576          2 ms
  ...
  28  134,217,728 .. 268,435,455        134,217,728          250 ms tick
  ...
  64  2^63 .. 2^64 − 1                                       (the end of u64)

  bucketOf(v)    = 64 − @clz(v)          (number of significant bits; 0 → 0)
  bucketLower(b) = b == 0 ? 0 : 1 << (b − 1)
  bucketUpper(b) = b == 0 ? 0 : b == 64 ? maxInt(u64) : (1 << b) − 1
```

That's 65 buckets × 8 bytes = 520 bytes per opcode, the same size at 10 samples or 10
billion. Recording is one `@clz` (a single `CLZ` instruction on arm64, `LZCNT` on x86),
one increment, and a few min/max updates. The price is **resolution**: you only know a
value to within a factor of 2. That's fine for latencies, where "is it 50 µs or 5 ms?"
is the question that matters. (HdrHistogram adds linear sub-buckets inside each power of
two to get, say, 1% precision. Same idea, finer grid.)

> [!GOTCHA]
> **`1 << 64` doesn't exist.** For `b == 64`, `(1 << b) - 1` would need a 7-bit shift on
> a `u64`. Zig's shift amount for `u64` is a `u6` (0..63), so `@intCast` of 64 to `u6`
> is a safety-checked panic in Debug (and undefined behaviour in ReleaseFast). Special-case the last bucket and return
> `std.math.maxInt(u64)`. The test checks `bucketUpper(64)` with the hint `1 << 64
> overflows a u64`.

### Percentiles from buckets

To get the p-th percentile, find the **rank** (which sample, in sorted order) and walk
the buckets until you've passed that many samples:

```diagram
 rank = clamp( ceil(p / 100 × count), 1, count )

 Example from the tests: 1000 samples of 1000 ns + 10 samples of 1 ms  (count = 1010)

 bucket:     ...  9 │   10   │ 11 ... 19 │   20   │ 21 ...
 count:           0 │  1000  │   0 ...0  │   10   │  0
 running:         0 │  1000  │ 1000      │  1010  │
                    ▲        ▲           ▲
 p50  : rank  505 ──┘ lands in b10 → upper 1023                  → 1023
 p99  : rank 1000 ───────────┘ still b10 (1000 ≥ 1000)            → 1023
 p99.9: rank 1009 ──────────────────────────┘ b20 → upper 1,048,575
                                    clamped to max = 1,000,000    → 1000000
 p0   : rank = ceil(0) = 0 → clamped to 1 → b10                   → 1023
```

Return `@min(bucketUpper(b), max)`. The upper bound is a guarantee ("p50 is at most
1023 ns"), and clamping to the true max stops the answer from being *worse* than any
sample you actually saw. In the TUI that's why a histogram with all-identical samples
shows the same number in all three columns.

> [!INSIGHT]
> **Under the hood: why every p50 in your TUI looks like 2^k − 1.** Look at the real
> frame further down: `65.5us`, `131.1us`, `262.1us`, `8.2us`. Those are 65,535, 131,071,
> 262,143 and 8,191 ns, the upper bounds of buckets 16, 17, 18 and 13. Only `max` (and
> any percentile clamped to it) shows a "real" value. Once you've seen this you can't
> unsee it in other people's dashboards either. Any tool that buckets by powers of two
> (bpftrace's `hist()`, BCC's `biolatency`) has the same staircase.

### Sampling the ring with zero syscalls

The SQ and CQ heads and tails live in memory you mapped in stage 02 and share with the
kernel. To find out how full the rings are, you just **read** them. No `io_uring_enter`,
no `/proc`, no syscall at all:

```memstrip
slots: 8
used: 2-5
head: 2
tail: 6
```

*The shared SQ ring, as `sample` sees it.* The kernel has consumed up to `head = 2`,
and you've published up to `tail = 6`, so slots 2–5 are **published but not yet
consumed**: `sq_pending = tail -% head = 4`. Any SQEs you've filled with `getSqe` but
not yet flushed sit past `tail` in your *local* `sqe_tail`, and the kernel can't see
them. `sample` must not count them either. The test checks that three un-flushed NOPs
give `sq_pending == 0`.

The CQ works the same way with the roles swapped: the kernel bumps `cq.tail` and you
bump `cq.head`, so `cq_ready = tail -% head`.

```diagram
 RingSample field     source (all @atomicLoad(.acquire) of shared memory)
 ──────────────────────────────────────────────────────────────────────────
 sq_pending           ringUsed(*sq.head, *sq.tail)     ← shared tail, not sqe_tail
 sq_entries           sq.entries                        (read once at init)
 cq_ready             ringUsed(*cq.head, *cq.tail)
 cq_entries           cq.entries
 cq_overflow_flag     *sq.flags & IORING_SQ_CQ_OVERFLOW != 0
 cq_overflow          *cq.overflow                      (CQEs the kernel dropped)
 sq_dropped           *sq.dropped                       (invalid SQEs skipped)
```

Why `.acquire`? Another agent (the kernel) writes these words. Acquire loads give you a
value at least as new as the last release store the kernel made, and they stop the
compiler from caching or reordering the reads. You don't need a consistent snapshot of
all seven, just honest individual reads. The test also checks that `ring.enter_calls`
doesn't change across a `sample`.

> [!NOTE]
> **Why your live SQ bar is almost always empty.** Without SQPOLL, the kernel consumes
> SQEs *inside* `io_uring_enter`: by the time `submitAndWait` returns, `sq.head` has
> caught up with `sq.tail`. The tick handler runs between enters, so it nearly always
> sees `0/256`. The bar isn't broken. It's telling you the submission model is
> synchronous. In Project 5 you'll turn on **SQPOLL**, where a kernel thread consumes the
> SQ on its own schedule, and that bar comes alive. The CQ bar fills when completions
> arrive faster than your loop reaps them.

The kernel exposes the same numbers from its side. Find the ring fd of a running
`xray` and read its `fdinfo`. Here's the echo server in the container, with its one
ACCEPT armed:

```terminal
/ # cat /proc/8/fdinfo/4
pos:	0
flags:	02000002
mnt_id:	15
ino:	105160
SqMask:	0xff
SqHead:	1
SqTail:	1
CachedSqHead:	1
CqMask:	0x1ff
CqHead:	0
CqTail:	0
CachedCqTail:	0
```

That's the same words you're loading, printed by `io_uring/fdinfo.c`. But that's a
`read(2)` on a procfs file, which is exactly the syscall `sample` avoids.

### A ticker made of io_uring: the TIMEOUT op

The proxy's loop spends most of its life blocked in `submitAndWait(1)`. If nothing
happens, nothing completes, and nothing gets a chance to redraw the screen. You could
start a thread, but then the thread would read `Stats` while the loop writes it, and
you'd need locks. Instead, let the ring wake itself up: **`IORING_OP_TIMEOUT`** is an op
whose only job is to complete later.

| field      | value                                                         |
|------------|---------------------------------------------------------------|
| `opcode`   | `.TIMEOUT`                                                    |
| `fd`       | `-1`                                                          |
| `addr`     | pointer to a `linux.kernel_timespec { sec: i64, nsec: i64 }`  |
| `len`      | `1` (the number of timespecs; the kernel rejects anything else with `-EINVAL`) |
| `off`      | `count`: complete early, with `res = 0`, after this many other CQEs (0 = pure timer) |
| `rw_flags` | `IORING_TIMEOUT_*` (0 = relative time, `ABS`, `BOOTTIME`, ...) |

A pure timer completes with **`res = -ETIME`** (`-62`). That's "the time ran out", which
for a ticker means success. The proxy's `tick` op re-arms the TIMEOUT on every
completion, so one is always pending:

```diagram
 t = 0      250ms       500ms       750ms
 ─┬──────────┬───────────┬───────────┬──────▶
  │ arm      │ CQE       │ CQE       │ CQE        res = -ETIME each time
  │ TIMEOUT  │ ticks++   │ ticks++   │ ticks++
  │          │ on_tick() │ on_tick() │ on_tick()  → renderFrame + flush
  │          │ re-arm ───┘ re-arm ───┘ re-arm
```

`self.tick_ts` is a field of `Proxy` because the SQE holds a *pointer* to it. The kernel
copies the timespec when it prepares the request (`io_timeout_prep` → `get_timespec64`),
but the simple, always-correct rule is the one from stage 07: memory an SQE points at
stays put until that op is done.

> [!NOTE]
> **Other ways to wake up periodically.** `io_uring_enter` can take a timeout directly
> via `IORING_ENTER_EXT_ARG` (the `EXT_ARG` feature bit you checked in stage 01). Linux
> 6.4 added `IORING_TIMEOUT_MULTISHOT`, a TIMEOUT that keeps firing without re-arming.
> It's in the kernel's uapi header but not yet in Zig 0.16's `std.os.linux`. We use the
> plain re-armed TIMEOUT because it works everywhere, and because Project 2 builds
> timeouts, *linked* timeouts and cancellation on exactly this op.

### Drawing the frame

`renderFrame` writes one full screen of ANSI text into a `std.Io.Writer`. It doesn't
flush; the caller (`onTick` in `src/main.zig`) does. Here's the layout:

```diagram
 line  content
 ┌───┬─────────────────────────────────────────────────────────────────────────────┐
 │ 1 │ ⟨home⟩⟨clear⟩⟨bold⟩ X-RAY ⟨reset⟩ {title}  up {fmtDuration(uptime)}⟨K⟩       │
 │ 2 │  SQ [████······] {p}/{e}   CQ [██········] {r}/{e}   overflow {yes|no}⟨K⟩   │
 │ 3 │  inflight {d} (max {d})  submitted {d}  completed {d}  errors {d}⟨K⟩        │
 │ 4 │  sessions {a} active / {t} total  bytes {fmtBytes} in / {fmtBytes} out⟨K⟩   │
 │ 5 │ ⟨K⟩                                                                          │
 │ 6 │ ⟨bold⟩ op            count       p50       p99       max⟨reset⟩⟨K⟩          │
 │ 7+│  {name:<14}{count:>10}{p50:>10}{p99:>10}{max:>10}⟨K⟩   one per opcode with  │
 │   │                                                         count > 0, in order │
 └───┴─────────────────────────────────────────────────────────────────────────────┘
  ⟨home⟩ = tui.home "\x1b[H"   ⟨clear⟩ = tui.clear "\x1b[2J"   ⟨K⟩ = tui.clear_eol "\x1b[K"
  every line ends ⟨K⟩ "\n"; bars are tui.bar(w, used, total, 20)
```

`tui.clear_eol` before each newline erases whatever an older, longer frame left on that
row. With `clear` at the top it's belt-and-braces, but it's what lets you drop the
full-screen clear later for flicker-free redraws (that's a stretch goal).
`std.enums.tagName(linux.IORING_OP, op)` gives the opcode's name (`IORING_OP` is a
non-exhaustive enum, so `@enumFromInt(i)` for any `i < 64` is legal), and if it returns
`null` you print `OP_<n>` instead.

> [!GOTCHA]
> **`fmtDuration` returns a slice into the buffer you pass it.** If you format p50, p99
> and max with the *same* `[32]u8` buffer inside one `print`, all three arguments point at
> the same bytes, and you print the last value three times. Use one buffer per argument.

---

## Goal

Instrument the ring and watch it live:

- `Histogram`: log2 buckets, `record`, `percentile`, `mean`, `merge`.
- `Stats`: an `Observer` that timestamps every SQE at publish and every CQE at reap, and
  keeps per-opcode histograms plus in-flight, submitted, completed, error and untracked
  counts.
- `sample`: SQ and CQ occupancy and overflow state from shared memory, with no syscalls.
- `renderFrame`: the TUI frame, byte for byte.
- `ops.prepTimeout`, and the proxy's `tick` op, which keeps a TIMEOUT armed and calls
  `on_tick` each time it fires.

When it all passes, `xray proxy --xray` shows your proxy's insides at four frames a
second. And Project 1 is done.

---

## Your task

Files: `src/ops.zig`, `src/xray.zig`, `src/proxy.zig`. `Stats.init`/`deinit`, the types
(`Histogram` fields, `Stats` fields, `Stats.Pending`, `RingSample`, `FrameInfo`,
`max_ops = 64`) and all of `src/tui.zig` are pre-supplied.

1. **`ops.prepTimeout`** (`src/ops.zig`)
   ```zig
   // src/ops.zig
   pub fn prepTimeout(sqe: *Sqe, ts: *const linux.kernel_timespec, count: u32, flags: u32, user_data: u64) void
   ```
   Zero, then: opcode `.TIMEOUT`, `fd = -1`, `addr = @intFromPtr(ts)`, `len = 1`,
   `off = count`, `rw_flags = flags`, `user_data`. The test checks every field on a
   `0xAA`-filled SQE, then runs a real 10 ms timeout: `res == -62` (`-ETIME`), elapsed
   ≥ 9 ms.

2. **`Histogram.bucketOf` / `bucketLower` / `bucketUpper`** (`src/xray.zig`)
   ```zig
   // src/xray.zig
   pub fn bucketOf(v: u64) u7          // 0 → 0, else 64 - @clz(v)
   pub fn bucketLower(b: u7) u64       // 0 → 0, else 1 << (b-1)
   pub fn bucketUpper(b: u7) u64       // 0 → 0, 64 → maxInt(u64), else (1 << b) - 1
   ```
   Checked: 0→0, 1→1, 2→2, 3→2, 4→3, 1000→10, 1023→10, 1024→11, 1e6→20, max→64;
   `bucketLower(11) == 1024`; `bucketUpper(10) == 1023`; `bucketUpper(64) == maxInt(u64)`.

3. **`Histogram.record` / `mean` / `merge`**
   ```zig
   // src/xray.zig
   pub fn record(self: *Histogram, v: u64) void
   pub fn mean(self: *const Histogram) u64
   pub fn merge(self: *Histogram, other: *const Histogram) void
   ```
   `record` bumps the bucket and updates `count`, `sum` (wrapping `+%=`), `min` and
   `max`. `mean` is `sum / count`, or 0 when empty. `merge` adds bucket by bucket, adds
   `count` and `sum`, and takes min of mins and max of maxes. Checked: {10,20,30,0,40}
   gives count 5, sum 100, min 0, max 40, mean 20, `buckets[0] == 1`, `buckets[4] == 1`.

4. **`Histogram.percentile`**
   ```zig
   // src/xray.zig
   pub fn percentile(self: *const Histogram, p: f64) u64
   ```
   Empty → 0. Otherwise `rank = clamp(ceil(p/100 * count), 1, count)`, walk the buckets
   accumulating counts, and return `@min(bucketUpper(b), max)` for the first bucket where
   the running total ≥ rank. Checked with the worked example above: p50 = p99 = 1023,
   p99.9 = p100 = 1000000, p0 = 1023.

5. **`Stats.onSubmit` / `onComplete` / `histogram` / `observer`**
   ```zig
   // src/xray.zig
   pub fn onSubmit(self: *Stats, sqe: *const Sqe, now_ns: u64) void
   pub fn onComplete(self: *Stats, cqe: *const Cqe, now_ns: u64) void
   pub fn histogram(self: *const Stats, op: linux.IORING_OP) *const Histogram
   pub fn observer(self: *Stats) ring.Observer
   ```
   - `onSubmit`: `submitted += 1`, `inflight += 1`, update `max_inflight`. If
     `@intFromEnum(sqe.opcode) >= max_ops`, do `untracked += 1` and return. Otherwise
     `pending.put(gpa, user_data, .{ .op, .t0 = now_ns })`, and on OOM do
     `untracked += 1`. (Don't crash an observer over a stats entry.)
   - `onComplete`: `completed += 1`, `inflight -|= 1` (saturating), and
     `errors += 1` if `res < 0`. Then `fetchRemove(user_data)`: if it's missing,
     `untracked += 1`; otherwise record `now_ns - t0` (use `-|` to be safe) in
     `ops[@intFromEnum(op)]`.
   - `histogram(op)`: `&self.ops[@intFromEnum(op)]`.
   - `observer()`: an `Observer{ .ctx = self, .on_submit = ..., .on_complete = ... }`
     whose two functions cast `ctx` back to `*Stats` and forward.
   - Checked: 10 NOPs via `cqeSeen` and 5 via `copyCqes` give NOP count 15, `inflight`
     10 → 0, `max_inflight` 10, an empty `pending`, `untracked` 0. A READ with
     `t0 = 1000` completed at 1500 with `res = -9` gives `errors` 1 and latency 500. A
     stray CQE gives `untracked` 1 and `inflight` stays at 0.

6. **`xray.sample`**
   ```zig
   // src/xray.zig
   pub fn sample(ring: *const Ring) RingSample
   ```
   Only `@atomicLoad(u32, ptr, .acquire)` on the shared words, as in the table above. No
   syscalls. Checked: 3 unflushed NOPs → `sq_pending == 0`; after `flushSq` → 3; after
   `submitAndWait(3)` → `sq_pending == 0`, `cq_ready == 3`; after `cqAdvance(3)` → 0.
   `enter_calls` is unchanged. An overflowed 4-entry ring shows `cq_ready == 8` and the
   flag set.

7. **`xray.renderFrame`**
   ```zig
   // src/xray.zig
   pub fn renderFrame(w: *std.Io.Writer, stats: *const Stats, s: RingSample, info: FrameInfo) std.Io.Writer.Error!void
   ```
   Exactly the layout above. The test builds a frame (NOP 1000×800 ns; RECV 4×50 µs +
   1×2 ms; inflight 5, max 9, submitted 1010, completed 1005, errors 1; sample 3/64 and
   1/128; title `test`, uptime 1.5 s, sessions 2/17, bytes 1536/512) and expects these
   exact pieces:
   ```text
   // expected substrings (tests/stage08.zig)
   " X-RAY \x1b[0m test  up 1.50s\x1b[K\n"
   "] 3/64   CQ ["
   "] 1/128   overflow no\x1b[K\n"
   " inflight 5 (max 9)  submitted 1010  completed 1005  errors 1\x1b[K\n"
   " sessions 2 active / 17 total  bytes 1.5KiB in / 512B out\x1b[K\n"
   "\x1b[1m op                 count       p50       p99       max\x1b[0m\x1b[K\n"
   " NOP                 1000     800ns     800ns     800ns\x1b[K\n"
   " RECV                   5    65.5us    2.00ms    2.00ms\x1b[K\n"
   ```
   The frame must start with `home ++ clear`, have exactly 8 lines, each ending in
   `clear_eol`, no ACCEPT row (count 0), and NOP before RECV. With `cq_overflow_flag`
   set it shows `] 8/8   overflow yes`.

8. **The `tick` op** (`src/proxy.zig`, in `run` and `handle`)
   - In `run`: if `limits.tick_ns > 0`, set
     `self.tick_ts = .{ .sec = tick_ns / ns_per_s, .nsec = tick_ns % ns_per_s }` and arm
     a TIMEOUT with `user_data = encode(.tick, 0)`.
   - In `handle`, on `.tick`: `ticks += 1`, call `limits.on_tick(limits.tick_ctx, self)`
     if it's set, and re-arm if `tick_ns > 0`. It isn't a session op, so `inflight` is
     untouched.
   - Checked: a 20 ms tick while a client idles 200 ms gives `ticks >= 4`, with
     `on_tick` called exactly `ticks` times.

The integration test, `a proxied session, seen through the X-ray`, runs your stage 07
proxy with `Stats` attached and expects: ACCEPT ≥ 1, CONNECT 1, RECV ≥ 2, SEND ≥ 2,
SHUTDOWN 2, CLOSE 2, `inflight == 1` afterwards (only the re-armed ACCEPT),
`untracked == 0`, `max_inflight ≥ 3`, and a frame containing ` CONNECT ` and
` SHUTDOWN `.

---

## Hints

Try each function on your own first. Each tier gives away more than the last.

### Hint 1 — Nudge: bucketOf / bucketUpper

"How many bits does it take to write `v`?" is the bucket number. Zig has a builtin that
counts the zero bits *above* the highest set bit. What is `@clz(0)` for a `u64`?

### Hint 2 — Approach: bucketOf / bucketUpper

`@clz(v)` on a `u64` returns a `u7` in 0..64, and `@clz(0) == 64`, so `64 - @clz(v)`
already maps 0 to bucket 0 with no special case. For the bounds, build the `1` as a
`u64` (`@as(u64, 1)`) and `@intCast` the shift amount to the `u6` the shift expects.
That cast is exactly where `b == 64` would trap, so return `maxInt(u64)` before you get
there.

### Hint 3 — Near-solution: bucketOf / bucketUpper

```zig
// src/xray.zig (inside Histogram)
pub fn bucketOf(v: u64) u7 {
    return @intCast(64 - @as(u7, @clz(v)));
}
pub fn bucketUpper(b: u7) u64 {
    if (b == 0) return 0;
    if (b == 64) return /* ? */;
    return (@as(u64, 1) << @intCast(b)) - 1;
}
// bucketLower: same shape, shift by (b - 1), no special case needed for 64
```

### Hint 1 — Nudge: percentile

There are three steps: compute a rank, walk a running total, clamp the answer. Each one
has an off-by-one waiting for you, and the test has a case for each.

### Hint 2 — Approach: percentile

- `const exact = p / 100.0 * @as(f64, @floatFromInt(self.count));`
- `var rank: u64 = @intFromFloat(@ceil(exact));` then
  `rank = std.math.clamp(rank, 1, self.count);`. The `1` handles p0, and `count`
  handles float fuzz at p100.
- `for (self.buckets, 0..) |n, b|`: `acc += n`, and `if (acc >= rank)` return
  `@min(bucketUpper(@intCast(b)), self.max)`.
- After the loop, `return self.max` (unreachable in practice, but the function needs a
  value).

### Hint 3 — Near-solution: percentile

```zig
// src/xray.zig (inside Histogram)
pub fn percentile(self: *const Histogram, p: f64) u64 {
    if (self.count == 0) return 0;
    const exact = p / 100.0 * @as(f64, @floatFromInt(self.count));
    var rank: u64 = @intFromFloat(@ceil(exact));
    rank = std.math.clamp(rank, /* lo */, /* hi */);
    var acc: u64 = 0;
    for (self.buckets, 0..) |n, b| {
        acc += n;
        if (acc >= rank) return /* bucket upper bound, clamped */;
    }
    return self.max;
}
```

### Hint 1 — Nudge: Stats.onSubmit / onComplete

The tricky parts aren't the counters. They're the two "can't happen" cases: an opcode
too big for the array, and a completion nobody submitted. An observer must never panic,
so count them and move on.

### Hint 2 — Approach: Stats.onSubmit / onComplete

- `pending` is unmanaged, so pass the allocator: `self.pending.put(self.gpa, key, value)`,
  wrapped in `catch { self.untracked += 1; }`.
- `self.inflight -|= 1` is Zig's saturating subtraction. A stray CQE can't wrap it to
  4 billion.
- `self.pending.fetchRemove(cqe.user_data)` returns `?KV`. Use
  `orelse { untracked += 1; return; }`, then `kv.value.op` and `kv.value.t0`.
- Count `errors` **before** the lookup. A stray CQE with `res < 0` is still an error.

### Hint 3 — Near-solution: Stats.onSubmit / onComplete

```zig
// src/xray.zig (inside Stats)
pub fn onComplete(self: *Stats, cqe: *const Cqe, now_ns: u64) void {
    self.completed += 1;
    self.inflight -|= 1;
    if (cqe.res < 0) self.errors += 1;
    const kv = self.pending.fetchRemove(cqe.user_data) orelse {
        self.untracked += 1;
        return;
    };
    self.ops[@intFromEnum(kv.value.op)].record(/* now − t0, saturating */);
}
```

### Hint 1 — Nudge: Stats.observer

`Observer` is a hand-rolled interface: a type-erased `ctx` pointer plus two function
pointers, the same shape as `std.mem.Allocator` and `std.Io`. You need two tiny
"thunk" functions with exactly the `Observer` signatures.

### Hint 2 — Approach: Stats.observer

Write `fn submitThunk(ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void` and a matching
`completeThunk`. Inside, recover the real type with
`const self: *Stats = @ptrCast(@alignCast(ctx));` and forward. `observer()` returns
`.{ .ctx = self, .on_submit = submitThunk, .on_complete = completeThunk }`. Because `ctx`
is a pointer to *this* `Stats`, the `Stats` must not move after you attach it
(`ring.observer = stats.observer();`), the same rule as the Proxy.

### Hint 3 — Near-solution: Stats.observer

```zig
// src/xray.zig (inside Stats)
pub fn observer(self: *Stats) ring_mod.Observer {
    return .{ .ctx = self, .on_submit = submitThunk, .on_complete = completeThunk };
}
fn submitThunk(ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void {
    const self: *Stats = @ptrCast(@alignCast(ctx));
    self.onSubmit(sqe, now_ns);
}
// completeThunk: same, with *const Cqe and onComplete
```

### Hint 1 — Nudge: sample

Every pointer you need is already in `ring.sq` and `ring.cq` from stage 02, and you
wrote the wrap-safe subtraction in stage 03. Which SQ tail does the kernel see?

### Hint 2 — Approach: sample

Load `sq.head`, `sq.tail`, `cq.head`, `cq.tail`, `sq.flags`, `cq.overflow`, `sq.dropped`,
each with `@atomicLoad(u32, ptr, .acquire)`. Use `ring_mod.ringUsed(head, tail)` for
both occupancies. Never use `ring.sq.sqe_tail`: that's your private counter, and it
makes the `sq_pending before flush` check fail.

### Hint 3 — Near-solution: sample

```zig
// src/xray.zig
pub fn sample(ring: *const Ring) RingSample {
    const sq_head = @atomicLoad(u32, ring.sq.head, .acquire);
    const sq_tail = @atomicLoad(u32, ring.sq.tail, .acquire);
    // cq_head, cq_tail likewise
    return .{
        .sq_pending = ring_mod.ringUsed(sq_head, sq_tail),
        .sq_entries = ring.sq.entries,
        // .cq_ready, .cq_entries
        .cq_overflow_flag = @atomicLoad(u32, ring.sq.flags, .acquire) & linux.IORING_SQ_CQ_OVERFLOW != 0,
        // .cq_overflow, .sq_dropped
    };
}
```

### Hint 1 — Nudge: renderFrame

This is formatting and nothing else. Build `const eol = tui.clear_eol ++ "\n";` once at
comptime and glue it onto every format string. When a line fails the test, the output
shows the escapes as `\x1b[...`, so compare it with the expected string character by
character.

### Hint 2 — Approach: renderFrame

- Line 1: `writeAll(tui.home ++ tui.clear ++ tui.bold ++ " X-RAY " ++ tui.reset)`, then
  `print(" {s}  up {s}" ++ eol, ...)` with `tui.fmtDuration(&buf, uptime)`.
- Line 2: `" SQ "`, `tui.bar(w, sq_pending, sq_entries, 20)`, `" {d}/{d}   CQ "`, the
  second bar, then `" {d}/{d}   overflow {s}" ++ eol`.
- Lines 3–5: one `print` each (line 5 is just `eol`).
- Line 6: `print(tui.bold ++ " {s:<14}{s:>10}{s:>10}{s:>10}{s:>10}" ++ tui.reset ++ eol,
  .{ "op", "count", "p50", "p99", "max" })`.
- Rows: `for (&stats.ops, 0..) |*h, i|`, skip `count == 0`, name via
  `std.enums.tagName(linux.IORING_OP, @enumFromInt(i)) orelse <"OP_{d}" into a small buffer>`.
  Use **separate** buffers for each `fmtDuration` in the same `print`.

### Hint 3 — Near-solution: renderFrame

```zig
// src/xray.zig (the per-opcode rows)
for (&stats.ops, 0..) |*h, i| {
    if (h.count == 0) continue;
    const op: linux.IORING_OP = @enumFromInt(i);
    var nb: [16]u8 = undefined;
    const name = std.enums.tagName(linux.IORING_OP, op) orelse
        (std.fmt.bufPrint(&nb, "OP_{d}", .{i}) catch "?");
    var b_p50: [32]u8 = undefined;
    var b_p99: [32]u8 = undefined;
    var b_max: [32]u8 = undefined;
    try w.print(" {s:<14}{d:>10}{s:>10}{s:>10}{s:>10}" ++ eol, .{
        name, h.count,
        tui.fmtDuration(&b_p50, h.percentile(50)),
        /* p99 */, /* max */
    });
}
```

### Hint 1 — Nudge: the tick op

Three places: set the timespec and arm the timer in `run`, react to it in `handle`, and
write an `armTick()` helper that both of them call. Which test fails if you forget to
re-arm?

### Hint 2 — Approach: the tick op

`kernel_timespec` fields are `i64`, so `@intCast` the quotient and remainder of
`tick_ns` by `std.time.ns_per_s`. `armTick()` is `getSqeAuto` +
`ops.prepTimeout(sqe, &self.tick_ts, 0, 0, encode(.tick, 0))`. In `handle`, put
`.tick` next to `.accept` in the top-level switch, before the session-op code, so it
never touches `inflight` or indexes `sessions`.

### Hint 3 — Near-solution: the tick op

```zig
// src/proxy.zig (handle's top-level switch)
.tick => {
    self.ticks += 1;
    if (limits.on_tick) |f| f(limits.tick_ctx, self);
    if (limits.tick_ns > 0) try self.armTick();
    return;
},
```

---

## Checkpoint

The full run, the last one of Project 1 (stages 00–06 trimmed):

```terminal
$ ./quest test 08
Proxy Quest · 01-xray · stages 00..08 · docker (aarch64-linux-musl)

building test binaries...

   ⋮  (stages 00–06)

── stage 07 — The first reverse proxy ──
  ✓ user_data encoding and CONNECT / SHUTDOWN fields
  ✓ bytes flow client -> upstream -> client
  ✓ half-close is forwarded in both directions
  ✓ 1 MiB each way with backpressure
  ✓ 4 concurrent sessions
  ✓ upstream refuses: the client gets EOF and the session is cleaned up
  ✓ a client reset mid-stream does not kill the proxy (no SIGPIPE)

  7 passed, 0 skipped, 0 failed

── stage 08 — X-Ray vision ──
  ✓ bucketOf / bucketLower / bucketUpper
  ✓ record tracks count, sum, min, max, mean
  ✓ percentiles are bucket upper bounds, clamped to max
  ✓ merge adds two histograms
  ✓ prepTimeout fields, and a TIMEOUT fires with -ETIME
  ✓ Stats observes every NOP (cqeSeen and copyCqes)
  ✓ Stats: errors and unknown completions
  ✓ sample reads ring occupancy without syscalls
  ✓ sample sees a CQ overflow
  ✓ renderFrame draws the documented layout
  ✓ renderFrame shows an overflow
  ✓ a proxied session, seen through the X-ray
  ✓ the tick TIMEOUT fires while the proxy is idle

  13 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✓ stage 04 — Batching & pressure
  ✓ stage 05 — Real I/O: files & NVMe
  ✓ stage 06 — Echo on the ring
  ✓ stage 07 — The first reverse proxy
  ✓ stage 08 — X-Ray vision

All stages pass. X-Ray complete! Try: ./quest run -- proxy --listen :8080 --upstream 127.0.0.1:9000 --xray
```

Before you start:

```terminal
── stage 08 — X-Ray vision ──
  ✗ bucketOf / bucketLower / bucketUpper
      TODO(stage 08): Histogram.bucketOf: 64 - @clz(v)
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.
```

And here's a real mistake: forgetting the `@min(…, max)` clamp in `percentile`. It
fails two tests. The renderFrame failure is the more instructive one, because the NOP
row reads `1.0us` (the bucket bound 1023 ns) instead of `800ns`:

```terminal
  ✗ percentiles are bucket upper bounds, clamped to max
      p99.9: expected 1000000, got 1048575
      hint: rank 1009 lands in bucket 20 = [524288, 1048575]; clamp to max = 1000000
   ⋮
  ✗ renderFrame draws the documented layout
      NOP row: expected output to contain " NOP                 1000     800ns     800ns     800ns\x1b[K\n"
        output was: "… NOP                 1000     1.0us     1.0us     800ns\x1b[K\n RECV                   5    65.5us    2.10ms    2.00ms\x1b[K\n"
      hint: percentile() is clamped to max, so all three are 800ns
```

### Watch it live

Start the echo server and the proxy with `--xray` in one container. Every 250 ms the tick
fires and the frame redraws:

```terminal
$ ./quest shell
/work # xray echo --listen :9000 &
/work # xray proxy --listen :8080 --upstream 127.0.0.1:9000 --xray
```

Then send it some traffic: `nc` from the container, `curl --http0.9 http://localhost:8080/`
from the Mac, and finally a bulk transfer,
`(head -c 50000000 /dev/zero; sleep 3) | nc 127.0.0.1 8080 > /dev/null`. Here's a real
frame captured mid-transfer (colors stripped; the bars are green `█` on dim `·`):

```terminal
 X-RAY  0.0.0.0:8080 -> 127.0.0.1:9000  up 41.02s
 SQ [····················] 0/256   CQ [····················] 0/512   overflow no
 inflight 3 (max 4)  submitted 18379  completed 18376  errors 163
 sessions 1 active / 8 total  bytes 47.68MiB in / 47.68MiB out

 op                 count       p50       p99       max
 TIMEOUT              162  265.31ms  265.31ms  265.31ms
 ACCEPT                 8     1.07s    20.66s    20.66s
 CONNECT                8   131.1us   388.4us   388.4us
 CLOSE                 14    16.4us    30.2us    30.2us
 SEND                9078     8.2us   131.1us   831.0us
 RECV                9092    65.5us   262.1us     3.01s
 SHUTDOWN              14   262.1us   676.0us   676.0us
```

### Reading your own numbers

This is the "X-ray" part. Each line says something true:

- **`errors 163`, but nothing is broken.** 162 of them are the TIMEOUT ticks, which
  complete with `-ETIME` because that's how a timer says "time's up". `errors` counts
  `res < 0`, and `res < 0` doesn't always mean failure. The one left over is a *real*
  negative result, and this frame can't tell you which op it came from. (See stretch
  goal 1.)
- **`TIMEOUT 265.31ms` in all three columns.** 250 ms lands in bucket 28, whose upper
  bound is 268.4 ms. Every percentile clamps to the observed max, 265.31 ms: 250 ms of
  timer, plus the time the CQE waited while the loop was busy pumping 47 MiB. That
  includes the time spent rendering the *previous* frame. Your instrument shows up in
  its own measurements.
- **`ACCEPT p99 20.66s`, `RECV max 3.01s`.** For network ops, latency is mostly *waiting
  for the other side*. An ACCEPT's latency is the gap between clients, and that RECV is
  curl sitting idle for 3 s before it gave up. In stage 05 a READ's latency measured the
  device. Here a RECV's latency measures the *peer*. It's the same instrument measuring
  a different physical quantity.
- **`SHUTDOWN 262.1us` vs `CLOSE 16.4us`.** Both are tiny syscalls, so why is SHUTDOWN
  ~16× slower? `io_shutdown_prep` (`io_uring/net.c`) sets `REQ_F_FORCE_ASYNC`: SHUTDOWN
  is never attempted inline but handed to an **io-wq worker thread**, and you're seeing
  the cost of that thread hop and wake-up. CLOSE on a socket runs inline during
  `io_uring_enter`. The kernel's design is right there in your histogram.
- **`SEND 8.2us` p50 vs `RECV 65.5us` p50 during the bulk transfer.** A SEND completes
  as soon as the bytes are copied into the socket's send buffer. A RECV waits for bytes
  to *arrive*.
- **`inflight 3 (max 4)`.** That's the ACCEPT plus one op per pipe of the live session.
  The TIMEOUT that triggered this frame has just been reaped and isn't re-armed until
  after `on_tick` returns, so it isn't counted. Idle, the frame shows `inflight 1`: the
  ACCEPT and nothing else.
- **`SQ 0/256` while 9000+ ops flow.** That's the note from the Concept section: without
  SQPOLL, the kernel drains the SQ inside every `io_uring_enter`.

---

### You built X-Ray

Take a moment. Nine stages ago you had an empty `main` and a vague idea that io_uring is
"some rings". Since then you've built:

| stage | you built | and learned |
|---|---|---|
| 00 | a juicy-main CLI with `std.Io.Writer` | buffers + `flush()` are the same idea as SQ + `enter` |
| 01 | `io_uring_setup` by hand | `-errno` in a `usize`, feature bits, power-of-two sizing |
| 02 | three `mmap`s and a pointer map | the shared-memory ABI, `SINGLE_MMAP`, the SQ index array |
| 03 | the first NOP round trip | release/acquire, free-running `u32` heads and tails |
| 04 | batching and overflow recovery | fewer syscalls per op, `NODROP` and the overflow backlog |
| 05 | READ/WRITE and O_DIRECT | queue depth vs latency, the shape of NVMe queues |
| 06 | an echo server as a state machine | `user_data` encoding, the connection lifecycle |
| 07 | a reverse proxy | half-close, backpressure, teardown with ops in flight |
| 08 | a live ring visualizer | log histograms, syscall-free sampling, reading your numbers |

No `liburing`, no `std.os.linux.IoUring`, no event-loop library. Just the syscall
numbers, the struct layouts, and your own code. Most people who use io_uring never look
this far down. You can now read `io_uring/*.c` and recognise what's going on.

### Next: Project 2, Gremlin

Your proxy has one flaw that you've already met: it trusts everyone to finish. An
upstream that accepts and then never answers holds a session forever. A client that
sends half a request and goes quiet does the same. `teardown` wakes its ops with a
socket-level `shutdown()` because, so far, you have no way to cancel *one request*.

**Gremlin** turns your proxy into a **chaos proxy**: it injects latency, stalls,
truncations and resets into traffic on purpose, so you can watch how clients behave when
the network misbehaves. To build it you'll take the TIMEOUT op you just used much
further:

- **Timeouts with teeth.** `IORING_OP_TIMEOUT` with a completion `count`, absolute
  deadlines, and `TIMEOUT_REMOVE` to update or cancel them.
- **Linked timeouts.** `IOSQE_IO_LINK` + `IORING_OP_LINK_TIMEOUT`: "this RECV, but give
  up after 2 s", enforced by the kernel and attached to one specific request.
- **Cancellation.** `IORING_OP_ASYNC_CANCEL` by `user_data`, which replaces the
  `shutdown(SHUT_RDWR)` hammer in your teardown with a precise tool, along with the
  `-ECANCELED` / `-EALREADY` / `-ENOENT` cases it brings.

And X-Ray comes along. Gremlin's chaos shows up live in the TUI you just wrote: TIMEOUT
counts climbing, `-ECANCELED` piling into `errors`, RECV tails stretching out. See you
there.

---

## Stretch goal

1. **Per-opcode error counts.** Add `errors_by_op: [max_ops]u64` to `Stats` (you'll need
   the opcode from `pending` *before* you count) and an `err` column to the TUI. Then
   work out what that one non-TIMEOUT error in the frame above was. Bonus: don't count
   `-ETIME` on TIMEOUT as an error at all.
2. **Flicker-free redraw.** Drop `tui.clear` from line 1 (keep `home`), print
   `tui.hide_cursor` once at startup and `tui.show_cursor` on exit. Because every line
   ends with `clear_eol`, the frame still redraws cleanly. Add `\x1b[J` (clear to end of
   screen) at the end to erase rows that vanished. (`renderFrame`'s test expects
   `home ++ clear`, so do this behind a flag.)
3. **Finer buckets.** Implement an HdrHistogram-style variant: split each power-of-two
   bucket into 8 linear sub-buckets, indexed by the three bits just below the leading
   one. Compare p50 for the RECV row. How much memory does it cost per opcode?
4. **Cross-check against the kernel.** While `xray proxy --xray` runs, read
   `/proc/$(pidof xray)/fdinfo/<ring fd>` in a loop and compare `SqHead`/`SqTail`/
   `CqHead`/`CqTail` with your `sample`. Then explain why `CachedSqHead` exists.
5. **No allocation in the observer.** `pending.put` can allocate on the hot path. Call
   `ensureTotalCapacity(gpa, sq_entries + cq_entries)` when the observer is attached and
   switch to `putAssumeCapacity`. Is that bound actually safe? (Think about how many ops
   can be in flight with `NODROP`.)

---

## Further reading

- **Man pages**
  - `io_uring_enter(2)`: `IORING_OP_TIMEOUT` (timespec in `addr`, `off` as completion
    count, `IORING_TIMEOUT_ABS`, the `-ETIME` result), and `IORING_ENTER_EXT_ARG`
  - `io_uring_prep_timeout(3)`, `io_uring_prep_timeout_remove(3)`,
    `io_uring_prep_link_timeout(3)`, `io_uring_prep_cancel(3)`: a preview of Project 2
  - `clock_gettime(2)` and `vdso(7)`: why your timestamps cost no syscall
  - `proc(5)`: `/proc/[pid]/fdinfo/`
  - `console_codes(4)`: the ANSI/ECMA-48 sequences behind `tui.zig` (`CSI H`, `CSI 2J`,
    `CSI K`, SGR `CSI 0/1/2/3x m`, `CSI ?25l/h`)
- **Kernel source**
  - `io_uring/timeout.c`: `io_timeout_prep` / `__io_timeout_prep` (`len != 1` →
    `-EINVAL`, `get_timespec64` copy), `io_timeout_fn` (posts `-ETIME`), the
    `IORING_TIMEOUT_MULTISHOT` handling (6.4+)
  - `io_uring/fdinfo.c`: `io_uring_show_fdinfo`, the kernel's own view of
    `SqHead`/`SqTail`/`CqHead`/`CqTail`
  - `io_uring/net.c`: `io_shutdown_prep` and `REQ_F_FORCE_ASYNC` (the SHUTDOWN row in
    your TUI)
  - `io_uring/io-wq.c`: the worker pool that force-async requests run on
  - `include/uapi/linux/io_uring.h`: `IORING_SQ_CQ_OVERFLOW`, `IORING_TIMEOUT_*`
- **Zig standard library** (`/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/`)
  - `os/linux.zig`: `IORING_OP` (non-exhaustive, so `@enumFromInt` is safe),
    `kernel_timespec`, `IORING_TIMEOUT_*`, `clock_gettime` and its vDSO fast path
  - `enums.zig`: `tagName`, the safe `@tagName` for non-exhaustive enums
  - `hash_map.zig`: the unmanaged `put(allocator, …)`, `fetchRemove`,
    `ensureTotalCapacity`, `putAssumeCapacity`
- **Background**
  - Gil Tene, *How NOT to Measure Latency* (talk), on percentiles, coordinated omission,
    and why the mean lies
  - HdrHistogram, http://hdrhistogram.org/: log buckets with linear sub-buckets
  - Brendan Gregg, *BPF Performance Tools*, ch. 2 and 9: log2 latency histograms
    (`biolatency`, bpftrace `hist()`) in practice
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 08 contract and the exact frame
  strings), `projects/01-xray/src/tui.zig` (`bar`, `fmtDuration`, `fmtBytes`),
  `projects/01-xray/src/main.zig` (`cmdProxy`, `onTick`, `TuiCtx`: how `--xray` wires
  `Stats`, `sample` and `renderFrame` together).
