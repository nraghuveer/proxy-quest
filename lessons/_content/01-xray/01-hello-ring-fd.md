---
id: 01-xray/01
title: "Hello, ring fd"
slug: 01-hello-ring-fd
project: "X-Ray"
stage: 1
estimated_time: "45–60 min"
chips:
  - raw syscalls (-errno in usize)
  - io_uring_setup(2)
  - io_uring_params
  - IORING_FEAT_* flags
  - power-of-two rings
  - cq_entries = 2 × sq_entries
---

# Stage 01: Hello, ring fd

This is where the course drops below the standard library. No `std.os.linux.IoUring`, no
liburing, and no libc doing the errno bookkeeping for you. You'll make the
`io_uring_setup` system call yourself, decode its return value by hand, and read what
the kernel wrote back about the ring it just built.

By the end of the stage you'll have a file descriptor that *is* an io_uring instance, and
a one-command way to ask any Linux kernel what its io_uring can do:

```terminal
$ ./quest run -- params 8
io_uring: sq_entries=8 cq_entries=16 flags=0x0
features: SINGLE_MMAP NODROP SUBMIT_STABLE RW_CUR_POS CUR_PERSONALITY FAST_POLL POLL_32BITS SQPOLL_NONFIXED EXT_ARG NATIVE_WORKERS RSRC_TAGS CQE_SKIP LINKED_FILE REG_REG_RING
sq_off: head=0 tail=64 ring_mask=256 ring_entries=264 flags=276 dropped=272 array=576
cq_off: head=128 tail=192 ring_mask=260 ring_entries=268 overflow=284 cqes=320
```

Every number in that output means something, and by the end of Stage 02 you'll be able
to say what each one is for.

---

## Concept

### The whole API is three syscalls (and some shared memory)

io_uring has a famously small syscall surface:

| syscall | what it does | where we use it |
|---|---|---|
| `io_uring_setup(entries, *params)` | create a ring, return its fd, describe its layout | **this stage** |
| `io_uring_enter(fd, to_submit, min_complete, flags, sig)` | "I published work, go look", and/or "wait until N completions are ready" | wrapped this stage, used from Stage 03 |
| `io_uring_register(fd, opcode, arg, nr)` | register buffers, files, eventfds... | Project 4 |

Everything else (submitting work, collecting results) happens through **memory shared
between your process and the kernel**. `io_uring_setup` allocates that memory inside the
kernel and hands you an fd. Stage 02 `mmap`s it. This stage is about getting the fd and
learning the shape of what's behind it.

```diagram
  your process                                 kernel
 ┌────────────────────────────┐         ┌──────────────────────────────────┐
 │                            │ setup   │ struct io_ring_ctx               │
 │  var p: io_uring_params ───┼────────►│   ├─ rings  ──► struct io_rings  │
 │                            │◄────────┼─  │            (SQ + CQ ring)    │
 │  fd = 3                    │ fd, p   │   ├─ sq_sqes ─► SQE array        │
 │                            │         │   └─ ...                         │
 │  (Stage 02: mmap(fd, ...)) │         │ anon inode file "[io_uring]"     │
 └────────────────────────────┘         └──────────────────────────────────┘
```

### The raw syscall convention: -errno hiding in a usize

When you call `read(2)` through libc, you get `-1` back and the real error goes into the
thread-local `errno`. That's a **libc** convention. The kernel itself does something
simpler: it returns one machine word (in `x0` on arm64, `rax` on x86_64). On success
that word is the result: an fd, a byte count, an address. On failure it's the **negated
errno**, `-EINVAL` = `-22`.

`std.os.linux` hands you that word untouched, as a `usize`. So `-22` arrives as
`0xFFFF_FFFF_FFFF_FFEA`. You have to decide whether a given `usize` is a result or an
error, and the rule is **not** "the top bit is set". The kernel only ever returns errnos
in the range 1..4095 (`MAX_ERRNO` in `include/linux/err.h`), so the errors live in the
last 4095 values of the word:

```diagram
 usize value space (64-bit)

 0x0000_0000_0000_0000                           0xFFFF_FFFF_FFFF_F000  0xFFFF_FFFF_FFFF_FFFF
 │◄──────────────────────── success results ──────────────────────────►│◄── -4095 .. -1 ──►│
 │  fds, byte counts, ...      ... 0x8000_0000_0000_0000 ...  (-4096)  │   errors (errno)  │
 └─────────────────────────────────────────────────────────────────────┴───────────────────┘
                                   ▲                              ▲
                     "negative" as isize, still a result   still a result
```

Why so fussy? Because some syscalls legitimately return huge values. `mmap` returns an
address, and on 32-bit systems user addresses above `0x8000_0000` are routine. A
"negative means error" check would declare a perfectly good mapping a failure. The top
page of the address space is never handed out, which is what makes `-4095..-1`
unambiguous. musl's `__syscall_ret` does exactly this check (`r > -4096UL`), and so does
Zig's own `std.os.linux.errno(r)`:

```zig
// lib/std/os/linux.zig (Zig 0.16)
pub fn errno(r: usize) E {
    const signed_r: isize = @bitCast(r);
    const int = if (signed_r > -4096 and signed_r < 0) -signed_r else 0;
    return @enumFromInt(int);
}
```

You'll write your own version (`sys.errnoOf`) so you own the convention, because in
Stage 03 you'll meet it again in a new place: `cqe.res`, where every io_uring operation
reports its result the same way, just squeezed into an `i32`.

> [!NOTE]
> `linux.E` is a non-exhaustive `enum(u16)` (it ends with `_`). That means
> `@enumFromInt(n)` is safe for *any* errno value, and a `switch` over it needs an
> `else` arm. That `else` is exactly where `error.Unexpected` comes from.

### `io_uring_params`: one struct, two directions

`io_uring_setup` takes a pointer to a 120-byte `extern struct`. Some fields are inputs
you set, most are outputs the kernel fills in, and a few are both:

```diagram
 linux.io_uring_params  (120 bytes, extern struct)

 off  field            dir     meaning
 ───  ───────────────  ──────  ───────────────────────────────────────────────
   0  sq_entries       out     SQ size the kernel actually chose
   4  cq_entries       in/out  in: wanted CQ size (only with IORING_SETUP_CQSIZE)
                               out: CQ size the kernel chose
   8  flags            in      IORING_SETUP_* bits (CQSIZE, CLAMP, SQPOLL, ...)
  12  sq_thread_cpu    in      SQPOLL only (Project 5)
  16  sq_thread_idle   in      SQPOLL only
  20  features         out     IORING_FEAT_* bits: what this kernel supports
  24  wq_fd            in      IORING_SETUP_ATTACH_WQ only
  28  resv[3]          in      MUST be zero (else EINVAL)
  40  sq_off           out     io_sqring_offsets: where SQ fields live in the mmap
  80  cq_off           out     io_cqring_offsets: where CQ fields live in the mmap
 120  ─ end ─
```

The kernel copies the whole struct in, validates it, fills in the outputs and copies the
whole struct back out. Two consequences:

1. **The caller must zero it first.** The kernel rejects non-zero `resv` words and
   unknown `flags` bits with `EINVAL`. A `var p: Params = undefined;` is a bug that
   only bites in some builds.
2. **`setup` must not zero it.** If your wrapper "helpfully" does
   `params.* = std.mem.zeroes(...)`, you erase the caller's `flags` and `cq_entries`.
   Your wrapper is a pipe, not a policy.

`sq_off` and `cq_off` are the treasure map for Stage 02. Look at the `params` output
again: `sq_off.head=0`, `sq_off.tail=64`, `cq_off.head=128`, `cq_off.tail=192`. Those are
byte offsets into a region you'll `mmap`. Each counter sits on its own 64-byte cache
line. Hold that thought.

### What the kernel does with your request

Here's the sizing logic from `io_uring_create()` in `io_uring/io_uring.c`, paraphrased
for v6.5 (recent kernels moved it into a helper, `io_uring_fill_params()`, with the
same rules):

```c
// io_uring/io_uring.c: io_uring_create(), paraphrased (v6.5)
if (!entries)
        return -EINVAL;
if (entries > IORING_MAX_ENTRIES) {               /* 32768 */
        if (!(p->flags & IORING_SETUP_CLAMP))
                return -EINVAL;
        entries = IORING_MAX_ENTRIES;
}
p->sq_entries = roundup_pow_of_two(entries);
if (p->flags & IORING_SETUP_CQSIZE) {
        if (!p->cq_entries)
                return -EINVAL;
        if (p->cq_entries > IORING_MAX_CQ_ENTRIES) { /* 2 * 32768 */
                if (!(p->flags & IORING_SETUP_CLAMP))
                        return -EINVAL;
                p->cq_entries = IORING_MAX_CQ_ENTRIES;
        }
        p->cq_entries = roundup_pow_of_two(p->cq_entries);
        if (p->cq_entries < p->sq_entries)
                return -EINVAL;
} else {
        p->cq_entries = 2 * p->sq_entries;
}
```

So `entries` is a *request*, not an order:

| you ask for | flags | you get (sq / cq) |
|---|---|---|
| 0 | | `EINVAL` |
| 1 | | 1 / 2 |
| 5 | | 8 / 16 |
| 100 | | 128 / 256 |
| 4096 | | 4096 / 8192 |
| 32768 | | 32768 / 65536 |
| 32769 | | `EINVAL` |
| 32769 | `CLAMP` | 32768 / 65536 |
| 4, cq 64 | `CQSIZE` | 4 / 64 |
| 4, cq 2 | `CQSIZE` | `EINVAL` (CQ smaller than SQ) |

That's why the tests read `p.sq_entries` back instead of trusting the number they
passed in, and why your code from Stage 02 onward always uses the kernel's numbers.

#### Why powers of two?

A ring index is a counter that only ever goes up. You turn it into a slot with
`counter & mask`, where `mask = entries - 1`. That's one AND instead of a division, and
it works across the 2^32 wrap only because 2^32 is a multiple of `entries`. Here's an
8-slot ring whose consumer is at counter 10 and producer at counter 14:

```memstrip
slots: 8
used: 2-5
head: 2
tail: 6
```

`head = 10 & 7 = 2`, `tail = 14 & 7 = 6`, so slots 2..5 hold work (`14 - 10 = 4`
entries). The counters are never stored masked. Stage 03 builds all of that, but the
rounding you see in this stage is what makes it possible.

#### Why is the CQ twice the SQ?

An SQ slot is only busy for a moment: the kernel copies the SQE out during
`io_uring_enter`, and the slot is free again *before the I/O even starts*. A CQ slot
stays busy until **you** reap it. So you can easily have more operations in flight than
SQ slots. Submit 8, submit 8 more, and now 16 completions may land before you look. A
2x CQ gives that slack by default. Multishot operations (Project 3), where one SQE
produces many CQEs, are the reason `IORING_SETUP_CQSIZE` exists at all. If the CQ does
fill up, a kernel with `IORING_FEAT_NODROP` parks the extra completions on an overflow
list instead of dropping them. That's Stage 04.

### Feature flags: the kernel's résumé

`params.features` is how the kernel tells you what it can do. Every bit appeared in a
specific release, and real software checks them instead of parsing `uname -r`:

| bit | flag | since | what it buys you |
|---|---|---|---|
| 0 | `SINGLE_MMAP` | 5.4 | SQ and CQ rings share one mapping (Stage 02) |
| 1 | `NODROP` | 5.5 | CQEs are never silently lost on CQ overflow (Stage 04) |
| 2 | `SUBMIT_STABLE` | 5.5 | SQE data is consumed at submit time, so you may reuse it |
| 3 | `RW_CUR_POS` | 5.6 | `off = -1` means "use the file position" |
| 4 | `CUR_PERSONALITY` | 5.6 | requests run with the submitter's credentials |
| 5 | `FAST_POLL` | 5.7 | sockets that aren't ready use internal poll, not a thread (Stage 06) |
| 6 | `POLL_32BITS` | 5.9 | full 32-bit poll masks |
| 7 | `SQPOLL_NONFIXED` | 5.11 | SQPOLL works without registered files |
| 8 | `EXT_ARG` | 5.11 | `io_uring_enter` can take a timeout argument |
| 9 | `NATIVE_WORKERS` | 5.12 | async workers are real threads of your process |
| 10 | `RSRC_TAGS` | 5.13 | tagged resource registration |
| 11 | `CQE_SKIP` | 5.17 | `IOSQE_CQE_SKIP_SUCCESS` |
| 12 | `LINKED_FILE` | 5.17 | linked requests resolve files lazily |
| 13 | `REG_REG_RING` | 6.3 | you can register the ring fd itself |
| 14 | `RECVSEND_BUNDLE` | 6.10 | bundled multi-buffer recv/send |
| 15 | `MIN_TIMEOUT` | 6.12 | minimum wait timeouts |

`ring.feature_names` (pre-supplied) is this table in code. Zig 0.16's `std.os.linux`
stops at `IORING_FEAT_LINKED_FILE`, which is why the last three rows use raw `1 << n`
literals.

> [!INSIGHT]
> **Under the hood: `features` is a constant.** Your request doesn't negotiate these
> bits. Near the end of `io_uring_create()` the kernel ORs a fixed list,
> `p->features = IORING_FEAT_SINGLE_MMAP | IORING_FEAT_NODROP | ...`, and copies it out.
> The value says which kernel you're on, not what you asked for. On Docker Desktop's
> LinuxKit 6.5.11 kernel that's `0x3fff` (bits 0..13). Then the kernel fills `sq_off`
> and `cq_off` with plain `offsetof(struct io_rings, ...)` values, creates an anonymous-
> inode file called `[io_uring]` (that's why `/proc/self/fd/N` shows
> `anon_inode:[io_uring]`), and installs it as your fd with `O_CLOEXEC`. The ring isn't
> a device or a path. It's a kernel object with an fd for a handle, like an `epoll`
> instance.

### `io_uring_enter`, briefly

You'll also wrap the second syscall now, though it won't do real work until Stage 03:

```zig
// lib/std/os/linux.zig (Zig 0.16)
pub fn io_uring_enter(fd: i32, to_submit: u32, min_complete: u32, flags: u32, sig: ?*sigset_t) usize
```

It returns the number of SQEs the kernel consumed. With `to_submit = 0`,
`min_complete = 0` and no flags there's nothing to do, so it returns 0 straight away,
which makes it a fine smoke test. On a bad fd it fails with `EBADF`, which shows your
error mapping works on a second syscall too. We always pass `sig = null` (no temporary
signal mask).

---

## Goal

Implement the syscall layer and the first piece of `ring.zig`:

- `sys.errnoOf` and `sys.unwrap`: the raw return-value convention, done right at the
  `-4096` boundary.
- `sys.setup` and `sys.enter`: thin wrappers over `linux.io_uring_setup` and
  `linux.io_uring_enter`.
- `ring.writeParams`: a byte-exact, human-readable summary of an `io_uring_params`.

When you're done, `./quest test 01` shows 12 green checks (plus stage 00's 9), and
`./quest run -- params` prints what your kernel's io_uring looks like.

---

## Your task

Implement these in order. Each one starts as a `@panic("TODO(stage 01): ...")`. Replace
the whole body, including the `_ = x;` discards.

### 1. `errnoOf`: `projects/01-xray/src/sys.zig`

```zig
// src/sys.zig
pub fn errnoOf(rc: usize) u16
```

Return the positive errno if `rc` encodes one, otherwise 0.

- Reinterpret `rc` as `isize`. Values in **-4095..-1** give `1..4095`.
- Everything else gives 0, including `-4096` and `0x8000_0000_0000_0000`.

Tests: *errnoOf: success values decode to 0* (0, 3, 4096, -4096, 0x8000…0) and
*errnoOf: -errno values decode to the errno* (-1 → 1, -22 → 22, -4095 → 4095).

### 2. `unwrap`: `src/sys.zig`

```zig
// src/sys.zig
pub fn unwrap(rc: usize) Error!usize
```

Return `rc` unchanged on success. Otherwise map the errno to `sys.Error`:

| errno | error |
|---|---|
| `EINVAL` | `error.InvalidArgument` |
| `ENOMEM` | `error.OutOfMemory` |
| `EPERM`, `EACCES` | `error.PermissionDenied` |
| `EMFILE` | `error.ProcessFdQuotaExceeded` |
| `ENFILE` | `error.SystemFdQuotaExceeded` |
| `ENOSYS`, `EOPNOTSUPP` | `error.NotSupported` |
| `EBUSY` | `error.DeviceBusy` |
| `EAGAIN` | `error.WouldBlock` |
| `EINTR` | `error.Interrupted` |
| `EBADF` | `error.BadFileDescriptor` |
| `EFAULT` | `error.BadAddress` |
| anything else | `error.Unexpected` |

Test: *unwrap passes results through and maps errnos to errors* walks the whole table,
plus `ENOENT` and `EPIPE`, which must become `error.Unexpected`.

### 3. `setup`: `src/sys.zig`

```zig
// src/sys.zig
pub fn setup(entries: u32, params: *linux.io_uring_params) Error!fd_t
```

Call `linux.io_uring_setup(entries, params)`, unwrap it, return the fd as `fd_t` (`i32`).
Pass `params` straight through and **don't modify it**.

Tests:
- *setup(8) returns a ring fd and fills in params*: open fd, `sq_entries == 8`,
  `cq_entries == 16`, `features != 0`, `sq_off.array` and `cq_off.cqes` non-zero.
- *setup rounds entries up to a power of two*: 5→8, 1→1, 100→128, 4096→4096, each
  with `cq = 2 × sq`.
- *setup(0) fails with error.InvalidArgument*.
- *IORING_SETUP_CQSIZE picks the CQ size*: entries 4, `flags = CQSIZE`,
  `cq_entries = 64` gives sq 4 / cq 64. This one fails if you zero `params`.
- *the kernel has the features later stages rely on*: `SINGLE_MMAP`, `NODROP`,
  `FAST_POLL`, `EXT_ARG`. If this fails, your kernel is too old (you need 5.19+).

### 4. `enter`: `src/sys.zig`

```zig
// src/sys.zig
pub fn enter(fd: fd_t, to_submit: u32, min_complete: u32, flags: u32) Error!u32
```

Call `linux.io_uring_enter(fd, to_submit, min_complete, flags, null)`, unwrap it, return
the count as `u32`.

Test: *enter with nothing to do returns 0*: `enter(fd, 0, 0, 0) == 0` on a real ring,
and `enter(-1, 0, 0, 0)` fails with `error.BadFileDescriptor`.

### 5. `writeParams`: `projects/01-xray/src/ring.zig`

```zig
// src/ring.zig
pub fn writeParams(w: *Io.Writer, p: *const Params) Io.Writer.Error!void
```

Write exactly two lines:

```text
# output format of ring.writeParams
io_uring: sq_entries=<d> cq_entries=<d> flags=0x<lowercase hex, no padding>\n
features:[ NAME]...\n
```

- Names come from `ring.feature_names`, **in table order**, each preceded by one space.
- Set bits not in the table are appended **once**, together, as ` +0x<hex>`.
- If `features == 0`, the second line is `features: (none)\n`.
- **Don't flush.** The caller owns the writer (`main.zig` prints more lines after yours).

Tests:
- *writeParams prints the exact summary*: `SINGLE_MMAP|NODROP|EXT_ARG` gives
  `io_uring: sq_entries=8 cq_entries=16 flags=0x0\nfeatures: SINGLE_MMAP NODROP EXT_ARG\n`.
- *writeParams: flags in hex, no features, unknown bits*: `flags = CQSIZE|SUBMIT_ALL`
  gives `flags=0x88` and `features: (none)`. `SINGLE_MMAP | 1<<31` gives
  `features: SINGLE_MMAP +0x80000000`.
- *writeParams on a real ring*: the output contains `io_uring: sq_entries=8 cq_entries=16 `
  and ` SINGLE_MMAP NODROP`.

> [!GOTCHA]
> **The -4096 boundary.** The tempting one-liner `if (signed < 0) return @intCast(-signed);`
> passes every "is it an error?" test you'd think of, and then the first test that probes
> the boundary catches it:
>
> ```terminal
> ── stage 01 — Hello, ring fd ──
>   ✗ errnoOf: success values decode to 0
>       errnoOf(-4096 as usize): expected 0, got 4096
>       hint: only -4095..-1 are errors; -4096 and below are valid results (think: a high mmap address)
> ```
>
> The `0x8000_0000_0000_0000` case in the same test catches the other classic version,
> "negate first, then range-check" (`const e = -signed; if (e > 0 and e < 4096) ...`).
> That value is `minInt(isize)`, and negating it overflows, which is a safety-checked
> panic in Debug builds. Check the range on `signed` first and negate only inside it.

> [!GOTCHA]
> **Zeroing `params` inside `setup`.** `setup(8)` still works and so does the rounding
> test, so it looks fine. Then this:
>
> ```terminal
>   ✗ IORING_SETUP_CQSIZE picks the CQ size
>       cq_entries: expected 64, got 8
>       hint: keep the caller's flags and cq_entries; do not zero params inside setup
> ```
>
> You wiped the `IORING_SETUP_CQSIZE` flag, so the kernel fell back to
> `2 × sq_entries`. Zeroing is the *caller's* job: the tests do
> `std.mem.zeroes(linux.io_uring_params)`, and so will your `Ring.init` in Stage 02.

> [!GOTCHA]
> **Unknown bits, printed once.** Don't loop over all 32 bits printing `+0x...` for each
> one you don't recognise. Build a `known` mask from `feature_names` while you print, then
> print `features & ~known` once, if it's non-zero. And remember `{x}` gives you the hex
> digits, not the `0x`, which is literal text in your format string.

---

## Hints

### Hint 1 — Nudge: errnoOf

You have a `usize` and need to know whether, read as a signed number, it falls in a
small window just below zero. Zig has one builtin that reinterprets bits without
changing them.

### Hint 2 — Approach: errnoOf

`const signed: isize = @bitCast(rc);`. Then it's a range check with two bounds,
`-4096 < signed < 0`. Inside the range the errno is `-signed`, which fits a `u16` (the
largest is 4095), so `@intCast` is safe *there*. Outside it, return 0. Do the range check
before you negate anything.

### Hint 3 — Near-solution: errnoOf

```zig
// src/sys.zig
pub fn errnoOf(rc: usize) u16 {
    const signed: isize = @bitCast(rc);
    if (/* strictly between -4096 and 0 */) return @intCast(/* ? */);
    return 0;
}
```

### Hint 1 — Nudge: unwrap

Reuse `errnoOf`. Zero means "pass it through". For everything else you need to compare
an integer against named errno values, and `std.os.linux` already has an enum of them.

### Hint 2 — Approach: unwrap

Turn the errno into a `linux.E` with `@enumFromInt` and `switch` on it. Several errnos
can share an arm (`.PERM, .ACCES => ...`). Because `linux.E` is non-exhaustive, you need
an `else` arm anyway, and that's where `error.Unexpected` goes. Return the switch
expression directly.

### Hint 3 — Near-solution: unwrap

```zig
// src/sys.zig
pub fn unwrap(rc: usize) Error!usize {
    const e = errnoOf(rc);
    if (e == 0) return rc;
    return switch (@as(linux.E, @enumFromInt(e))) {
        .INVAL => error.InvalidArgument,
        .NOMEM => error.OutOfMemory,
        .PERM, .ACCES => error.PermissionDenied,
        // ... MFILE, NFILE, NOSYS/OPNOTSUPP, BUSY, AGAIN, INTR, BADF, FAULT
        else => error.Unexpected,
    };
}
```

### Hint 1 — Nudge: setup and enter

Both are one line of real work. The raw wrappers in `std.os.linux` already exist and
already return `usize`. Your job is the conversion on the way out.

### Hint 2 — Approach: setup and enter

Call `linux.io_uring_setup(entries, params)` (or
`linux.io_uring_enter(fd, to_submit, min_complete, flags, null)`), pass the result
through `try unwrap(...)`, and narrow it with `@intCast` to `fd_t` or `u32`. The narrowing
is safe: an fd fits an `i32`, and `enter` never returns more than `to_submit`.

### Hint 3 — Near-solution: setup and enter

```zig
// src/sys.zig
pub fn setup(entries: u32, params: *linux.io_uring_params) Error!fd_t {
    const rc = linux.io_uring_setup(/* pass both straight through */);
    return @intCast(try /* ? */);
}
```

`enter` is the same shape, with `null` as the last argument to `linux.io_uring_enter`.
If `enter(-1, ...)` gives you `error.Unexpected` instead of `error.BadFileDescriptor`,
the bug is in your `unwrap` table, not in `enter`.

### Hint 1 — Nudge: writeParams

The first line is a single `print`. The second is a loop over a table you were given.
What do you need to *remember* during that loop so you can work out the leftovers
afterwards?

### Hint 2 — Approach: writeParams

1. `try w.print("io_uring: sq_entries={d} cq_entries={d} flags=0x{x}\n", .{ ... });`
2. `try w.writeAll("features:");`
3. If `p.features == 0`, write `" (none)\n"` and return.
4. Walk `feature_names`. OR each `f.bit` into a `known: u32`, and if `p.features & f.bit`
   is set, print `" {s}"` with the name.
5. `const unknown = p.features & ~known;`. If it's non-zero, print `" +0x{x}"`.
6. Write the final `"\n"`. Don't call `flush`.

### Hint 3 — Near-solution: writeParams

```zig
// src/ring.zig
pub fn writeParams(w: *Io.Writer, p: *const Params) Io.Writer.Error!void {
    try w.print("io_uring: sq_entries={d} cq_entries={d} flags=0x{x}\n", .{ p.sq_entries, p.cq_entries, p.flags });
    try w.writeAll("features:");
    if (p.features == 0) { /* (none) line, return */ }
    var known: u32 = 0;
    for (feature_names) |f| {
        known |= f.bit;
        if (/* bit set */) try w.print(" {s}", .{f.name});
    }
    // leftover bits, once, as " +0x..."
    try w.writeAll("\n");
}
```

---

## Checkpoint

```terminal
$ ./quest test 01
```

**Before you start** (stage 00 done), the runner stops at your first stub:

```terminal
── stage 01 — Hello, ring fd ──
  ✗ errnoOf: success values decode to 0
      TODO(stage 01): sys.errnoOf: decode -errno from a raw syscall return value
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.


Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✗ stage 01 — Hello, ring fd

Stage 01 needs work. Fix it and run ./quest test 01 again.
```

**When everything works:**

```terminal
Proxy Quest · 01-xray · stages 00..01 · docker (aarch64-linux-musl)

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

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd

All stages up to 01 pass. Next: ./quest test 02
```

Now ask your kernel about itself. `xray params [entries]` (in `src/main.zig`) zeroes a
params struct, calls your `setup` and `writeParams`, and then prints the raw offsets.
This is Docker Desktop's LinuxKit 6.5.11 kernel on Apple Silicon:

```terminal
$ ./quest run -- params 8
io_uring: sq_entries=8 cq_entries=16 flags=0x0
features: SINGLE_MMAP NODROP SUBMIT_STABLE RW_CUR_POS CUR_PERSONALITY FAST_POLL POLL_32BITS SQPOLL_NONFIXED EXT_ARG NATIVE_WORKERS RSRC_TAGS CQE_SKIP LINKED_FILE REG_REG_RING
sq_off: head=0 tail=64 ring_mask=256 ring_entries=264 flags=276 dropped=272 array=576
cq_off: head=128 tail=192 ring_mask=260 ring_entries=268 overflow=284 cqes=320
$ ./quest run -- params 5
io_uring: sq_entries=8 cq_entries=16 flags=0x0
...
$ ./quest run -- params 32768
io_uring: sq_entries=32768 cq_entries=65536 flags=0x0
...
$ ./quest run -- params 0
error: InvalidArgument
```

(`params 0` also prints an error return trace that ends in your `unwrap` and `setup`. That's
`main` returning the error. Your errno decoding made it all the way to the top.)

Look at the offsets and notice two things for next time. The head and tail fields are
64 bytes apart. And `sq_off.array` **changes with the ring size** while every other
offset stays put: `array=576` for 8 entries, `448` for 4, `384` for 1, `131392` for 4096.
Stage 02 explains both.

---

## Stretch goal

Optional and untested. Keep `./quest test 01` green.

1. **Find the ceiling.** Run `./quest run -- params 32769` and get `InvalidArgument`.
   `main.zig` always passes `flags = 0`, so write a scratch test that sets
   `IORING_SETUP_CLAMP` and shows 32769 coming back as 32768 / 65536. Then try `CQSIZE`
   with `cq_entries` smaller than the SQ.
2. **Predict `sq_off.array`.** From the four values above, work out a formula for
   `array` in terms of `cq_entries`, the 16-byte CQE size and a 64-byte alignment. Check
   it with `params 1`, `params 100` and `params 4096`. (The answer is the first thing in
   Stage 02.)
3. **Meet your ring in `/proc`.** In a scratch program (run it with `./quest shell`),
   create a ring and print `readlink("/proc/self/fd/<fd>")`, which says
   `anon_inode:[io_uring]`. Then dump `/proc/self/fdinfo/<fd>`. On 6.x kernels the
   ring describes itself there (see `io_uring/fdinfo.c`): masks, heads, tails and
   pending entries. You'll recognise every field by Stage 03.
4. **Decode a foreign kernel.** If you have a real Linux box or a cloud VM, run
   `xray params` there and compare. A missing bit tells you which release introduced
   what, using the table above.

---

## Further reading

- **Man pages**: `io_uring_setup(2)` (every params field, every `IORING_SETUP_*` and
  `IORING_FEAT_*` flag, and the errors), `io_uring_enter(2)`, `io_uring(7)` (the big
  picture), `syscall(2)` (the per-architecture register convention table) and `errno(3)`.
  Online: https://man7.org/linux/man-pages/man2/io_uring_setup.2.html
- **Kernel source** (https://elixir.bootlin.com/linux/v6.5/source):
  - `io_uring/io_uring.c`: `SYSCALL_DEFINE2(io_uring_setup, ...)`, `io_uring_setup()`
    (copies params in, rejects non-zero `resv` and unknown flags), `io_uring_create()`
    (the sizing logic above, `p->features = ...`, and the `sq_off`/`cq_off` fill-in)
  - `include/uapi/linux/io_uring.h`: the ABI, including `struct io_uring_params`,
    `IORING_SETUP_*` and `IORING_FEAT_*`
  - `include/linux/err.h`: `MAX_ERRNO` (4095) and `IS_ERR_VALUE`
  - `io_uring/fdinfo.c`: what `/proc/self/fdinfo` shows for a ring
- **Jens Axboe, "Efficient IO with io_uring"** (https://kernel.dk/io_uring.pdf): the
  original design doc. Read sections 1–5 now.
- **Zig std** (`/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux.zig`):
  `io_uring_setup`, `io_uring_enter`, `errno`, `E`, `io_uring_params`,
  `io_sqring_offsets`, `io_cqring_offsets`, `IORING_SETUP_*`, `IORING_FEAT_*`.
- **musl** `src/internal/syscall_ret.c`: the whole libc errno convention in five lines.
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 01 contract),
  `projects/01-xray/tests/stage01.zig`, and `cmdParams` in `projects/01-xray/src/main.zig`.
