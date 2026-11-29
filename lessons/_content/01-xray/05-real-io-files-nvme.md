---
stage: 01-xray/05
title: "Real I/O: files & NVMe"
slug: 05-real-io-files-nvme
estimated_time: ~75 min
lead: "Your ring has only ever run NOPs. Now it reads and writes real files, at explicit offsets, through the page cache and around it with O_DIRECT. Then you'll measure what queue depth does to latency and throughput."
chips:
  - IORING_OP_READ / WRITE
  - short I/O
  - O_DIRECT alignment
  - page cache vs direct
  - queue depth & Little's law
  - NVMe queue pairs
---

## Concept

So far every SQE you published was a NOP. The kernel took it, did nothing, and
posted a CQE. That proved the plumbing works: shared memory, the release/acquire
dance, free-running counters, batching. Now the plumbing carries water.

A READ SQE is `pread(2)` in a 64-byte envelope:

```diagram
 io_uring_sqe (64 bytes)              pread(fd, buf, len, off)
 ┌───────────┬────────────────────┐
 │ opcode    │ IORING_OP.READ     │
 │ fd        │ file descriptor    │ ◄── fd
 │ addr      │ @intFromPtr(buf)   │ ◄── buf
 │ len       │ buf.len            │ ◄── len
 │ off       │ file offset        │ ◄── off   (explicit: there is no file position)
 │ rw_flags  │ 0  (RWF_* flags)   │
 │ user_data │ your cookie        │
 │ ...rest   │ zero               │
 └───────────┴────────────────────┘
        CQE: res = bytes transferred (may be < len!), 0 = EOF, -errno = error
```

Three things in that box will bite you:

1. **`off` is explicit.** There's no "current file position" the ring
   advances for you. If you want sequential reads, *you* compute the next
   offset. (Passing `off = -1` asks the kernel to use and update the file
   position, the way `read(2)` does, but with 50 reads in flight that's
   meaningless, so we never do it.)
2. **`res` can be short.** A READ of 1 MiB may return 300 KiB. A READ at EOF
   returns 0. A WRITE can be short too. Every byte-moving op behaves this way,
   and so does every byte-moving syscall. You resume from where it stopped.
3. **Errors come back as data.** A READ on a bad fd doesn't fail the
   `io_uring_enter` call: it succeeds, and the CQE says `res = -9` (EBADF).
   You still own that CQE and must consume it.

### Where does a READ actually go?

This is the part worth slowing down for. When you call `io_uring_enter`, the
kernel walks your SQ and *issues* each SQE right there, in your thread's context
(`io_submit_sqes` → `io_issue_sqe` in `io_uring/io_uring.c`). The first attempt
is always **non-blocking**: io_uring sets `IOCB_NOWAIT` on the kiocb and calls
the file's `->read_iter`. What happens next depends on the file:

```diagram
 your thread: io_uring_enter(to_submit=N, min_complete=1, GETEVENTS)
   │
   ▼
 io_issue_sqe(req, IO_URING_F_NONBLOCK)          io_uring/io_uring.c
   │
   ▼
 io_read() ── file->f_op->read_iter(kiocb{IOCB_NOWAIT})   io_uring/rw.c
   │
   ├─ buffered (no O_DIRECT) ──► VFS ──► filemap_read()             mm/filemap.c
   │      │
   │      ├─ page cache HIT ──► copy_to_user ──► res = n
   │      │                       CQE posted *inline*, before enter returns
   │      │
   │      └─ MISS ──► kick off readahead, arm a page-wait callback
   │                  (io_rw_should_retry): when the page is read, task_work
   │                  re-runs the read in YOUR thread. No extra thread.
   │                  (needs FMODE_BUF_RASYNC: ext4, xfs, btrfs, block devs)
   │
   ├─ O_DIRECT ──► iomap_dio_rw() ──► bio ──► submit_bio()      fs/iomap/direct-io.c
   │                  returns -EIOCBQUEUED: "it's in flight, I'll call you"
   │                                │
   │                                ▼
   │                    blk-mq: per-CPU sw queue ──► hw queue (hctx)   block/blk-mq.c
   │                                │
   │                                ▼
   │                    nvme_queue_rq(): 64-byte command into the        drivers/nvme/host/pci.c
   │                    NVMe SQ, write the SQ tail doorbell
   │                                │
   │                                ▼
   │                    ┌──────── NVMe SSD ────────┐
   │                    │ fetch cmd, DMA the data  │
   │                    │ straight into YOUR buffer│
   │                    │ post 16-byte CQE, IRQ    │
   │                    └──────────┬───────────────┘
   │                               ▼
   │                    nvme_irq ─► blk_mq_complete_request ─► bio end_io
   │                    ─► kiocb->ki_complete = io_complete_rw ─► task_work
   │                    ─► CQE lands in YOUR CQ ring
   │
   └─ anything that answers -EAGAIN to the NOWAIT attempt
      (fs can't do non-blocking, needs a lock, dirty pages to flush first...)
          │
          ▼
      io_queue_async() ─► regular files aren't pollable ─► io_queue_iowq()
          ─► an io-wq worker thread ("iou-wrk-<pid>") redoes the read BLOCKING
```

Three execution modes, one SQE format: **inline** (page-cache hit), **async via
the device's interrupt** (O_DIRECT and async buffered reads), and **punted to a
worker thread** (io-wq), which is the fallback when the non-blocking attempt
can't make progress. The CQE looks identical in all three. The latency does not.

> [!INSIGHT]
> **We caught the kernel punting.** While writing this lesson we read a 512 MiB
> file at queue depth 32 inside the course's Docker container and listed the
> process's threads (`cat /proc/$PID/task/*/comm`):
>
> - `/tmp` (overlayfs, the container's root): **32 × `iou-wrk-…` + 1 × `xray`**,
>   buffered *and* O_DIRECT. On this 6.5 LinuxKit kernel, overlayfs doesn't let
>   the non-blocking attempt through, so every READ goes to io-wq. One worker
>   per in-flight read.
> - A plain ext4 Docker volume (`-v somevol:/data`; `./quest shell` mounts one
>   at `/data` for you), right after `dd`:
>   O_DIRECT still showed 32 workers. The file's pages were still *dirty* in the
>   page cache. A direct read has to flush them first
>   (`kiocb_write_and_wait()` in `mm/filemap.c`), and under `IOCB_NOWAIT` that
>   means "return -EAGAIN", so the read is punted.
> - Same ext4 volume after `sync`: **just `xray`**, for both modes. Buffered
>   reads completed inline (1.5 µs p50 at qd 1, versus 25 µs on overlayfs) and
>   direct reads went to the disk and came back through the interrupt path.
>
> Same code, same SQEs. The *file* decides the execution path. When an
> io_uring program is mysteriously slow, look for `iou-wrk` threads first.

### Page cache vs O_DIRECT

Buffered I/O goes through the **page cache**: the kernel keeps file data in
4 KiB pages, reads land there first and get copied into your buffer, and writes
are copied in and flushed later. It's a fantastic default: repeated reads are
memory-speed, small writes coalesce, and there are no alignment rules.

`O_DIRECT` says "skip the cache, DMA between the device and *my* buffer." You
give up the cache's help and get predictability: no double copy, no memory
pressure from a huge cache, and every read really goes to the device (which is
exactly what you want when you're building your own cache, as in Project 4).
The price is **alignment**. The device moves whole logical blocks via DMA, so:

```diagram
 O_DIRECT rules (logical block size of the device: 512 B here, often 4 KiB on NVMe;
                 4096 is safe everywhere, so the course uses direct_alignment = 4096)

   user buffer address  % 4096 == 0
   length               % 4096 == 0
   file offset          % 4096 == 0

 heap: ...─┬────────────────────────────┬────────────────────────────┬─...
           │ page 0x7f00_0000_3000      │ page 0x7f00_0000_4000      │
           └────────────────────────────┴────────────────────────────┘
           ▲ allocAligned(gpa, 8192).ptr                  OK  -> res = 4096
            ▲ buf[1..4097]  (ptr % 4096 == 1)             BAD -> res = -EINVAL
```

A buffer from `gpa.alloc(u8, n)` is only aligned to `@alignOf(u8)` = 1. It
might happen to be page-aligned (big allocations often are), which is the worst
kind of bug: works on your machine, EINVALs in production. So you'll allocate
with the alignment *in the type*: `[]align(4096) u8`.

> [!GOTCHA]
> `--bs 1000 --direct` doesn't crash or return garbage. The reads just fail:
>
> ```terminal
> /work # xray readbench /tmp/f --qd 8 --bs 1000 --direct
> xray: O_DIRECT read of /tmp/f failed with EINVAL: every read's offset and length (--bs 1000) must be a multiple of the device's logical block size (512 B or 4 KiB; --bs 4096 is always safe)
> ```
>
> (`readBlocks` returned `error.InvalidArgument`; the pre-supplied CLI turns that
> into the message above.) A 1000-byte length at offsets 1000,
> 2000, ... isn't a multiple of the 512-byte logical block, so the kernel
> refuses the READ with `-EINVAL`, and `readBlocks` hands you the error.
> `--bs 512` works on this VM's virtual disk (it reports a 512-byte block in
> `/sys/block/vda/queue/logical_block_size`), but many NVMe drives are
> formatted with 4 KiB blocks. Since Linux 6.1, `statx(2)` with `STATX_DIOALIGN`
> reports the real requirements (`stx_dio_mem_align`, `stx_dio_offset_align`).

### Queue depth: the whole point

Here is the readbench tool you'll unlock at the end of this stage, reading an
8 MiB file in 4 KiB blocks. These are real numbers from Docker Desktop on an
Apple-silicon Mac, on the plain ext4 volume (after `sync`, so nothing was
punted):

```terminal
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 83.83ms total, p50 39.8us p99 62.9us (O_DIRECT)
2048 blocks of 4096B, qd 8 (max in flight 8), 256 enters, 12.82ms total, p50 46.9us p99 79.0us (O_DIRECT)
2048 blocks of 4096B, qd 32 (max in flight 32), 64 enters, 5.45ms total, p50 74.1us p99 164.3us (O_DIRECT)
```

Read it slowly:

- **Total time fell 15×** (83.8 ms → 5.5 ms): 24k IOPS → 376k IOPS.
- **Each read got slower.** p50 went from 40 µs to 74 µs. With 32 reads in
  flight, your read waits behind the others in the queue.
- **Syscalls fell 32×.** 2048 enters → 64. That's stage 04's batching, now
  doing real work.

This is **Little's law**: *throughput = in-flight / latency*. At qd 1 you get
1 / 40 µs = 25k IOPS, no matter how fast the device is internally. A modern
NVMe SSD has dozens of flash dies working in parallel. It *needs* many
commands in flight to keep them all busy. You only get its throughput by
accepting a bit more latency per op.

```diagram
 qd 1:   ──[R0]──────[R1]──────[R2]──────[R3]──────►  time      device mostly idle
 qd 4:   ──[R0]──[R4]──[R8]──
           [R1]──[R5]──[R9]──                                   device busy, each op
           [R2]──[R6]──[R10]─                                   waits a bit longer
           [R3]──[R7]──[R11]─────────────────────────►  time
```

### NVMe: the same idea, in hardware

Here's the part that makes io_uring click. An NVMe controller talks to the host
through **submission/completion queue pairs in host memory**:

```diagram
          io_uring (kernel ⇄ you)                 NVMe (host ⇄ device)
   ┌───────────────────────────────────┐   ┌──────────────────────────────────────┐
   │ SQ: ring of 64-byte SQEs          │   │ SQ: ring of 64-byte commands         │
   │     you write, bump sq.tail       │   │     driver writes, rings SQ doorbell │
   │ CQ: ring of 16-byte CQEs          │   │ CQ: ring of 16-byte completions      │
   │     kernel writes, bumps cq.tail  │   │     device writes, flips phase bit,  │
   │     you consume, bump cq.head     │   │     raises an MSI-X interrupt        │
   │ user_data: your cookie            │   │ command id: driver's cookie (tag)    │
   │ io_uring_enter = "doorbell"       │   │ MMIO doorbell register               │
   └───────────────────────────────────┘   └──────────────────────────────────────┘
```

The sizes are no coincidence: 64-byte submissions, 16-byte completions, a
cookie that comes back untouched, completions that may arrive **out of order**.
io_uring borrowed the shape of the hardware interface and turned it into a
syscall interface.

And the hardware goes further. NVMe allows up to 65,535 I/O queue pairs, and
Linux's NVMe driver typically creates **one pair per CPU**, each with its own
interrupt vector pinned to that CPU. blk-mq maps each CPU's software queue to
its hardware queue (`block/blk-mq-cpumap.c`), so a read submitted on CPU 3
goes into queue 3, and its completion interrupt fires on CPU 3. No locks are
shared across cores, and no cache lines bounce between them. Check yours:

```terminal
$ ls /sys/block/nvme0n1/mq/          # real Linux + NVMe: one dir per hw queue
0  1  2  3  4  5  6  7  ...
$ ls /sys/block/vda/mq/              # Docker Desktop's virtual disk
0
```

Our VM's `vda` has a single hardware queue shared by 8 CPUs. So, once more:
**these numbers come from a VM on a Mac, not from NVMe.** Rerun readbench on a
real Linux box with an NVMe drive. Expect qd-1 O_DIRECT latencies of 10–80 µs
(depending on the drive) and a much steeper throughput curve as qd climbs.

```memstrip
label: NVMe I/O SQ for CPU 3 · 8 slots · driver is producer, controller is consumer
slots: 8
used: 2-5
head: 2
tail: 6
```

> [!NOTE]
> In the qd-32 run above, every `submitAndWait(1)` came back with *all 32*
> reads done (64 enters for 2048 blocks). The virtual disk completed the batch
> together. On real NVMe, completions trickle in, and you'll see more enters
> than `blocks / qd`: you wake on the first CQE, reap what's there, refill,
> and go again. Your loop has to handle both.

## Goal

Teach your ring real file I/O. By the end you'll have:

- `prepRead` / `prepWrite` SQE helpers with explicit offsets,
- `writeAllAt` / `readAt`, which survive short transfers and EOF,
- `openDirect` and `allocAligned` for O_DIRECT,
- `readBlocks`, a queue-depth-controlled block reader that records per-op
  latency, which powers `xray readbench`.

## Your task

Implement, in this order:

1. **`ops.prepRead`** in `src/ops.zig`
   ```zig
   // src/ops.zig
   pub fn prepRead(sqe: *Sqe, fd: linux.fd_t, buf: []u8, offset: u64, user_data: u64) void
   ```
   Zero the whole SQE, then `opcode = .READ`, `fd`, `addr = @intFromPtr(buf.ptr)`,
   `len = buf.len`, `off = offset`, `user_data`. *Tests:* every field is checked
   on an SQE pre-filled with `0xAA` (`flags`, `rw_flags`, `splice_fd_in` must be 0).

2. **`ops.prepWrite`** in `src/ops.zig`
   ```zig
   // src/ops.zig
   pub fn prepWrite(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, offset: u64, user_data: u64) void
   ```
   Same as READ with `opcode = .WRITE`. *Tests:* `buf[10..20]` must give
   `addr == &buf[10]` and `len == 10`.

3. **`fileio.allocAligned`** in `src/fileio.zig`
   ```zig
   // src/fileio.zig
   pub fn allocAligned(gpa: Allocator, len: usize) Allocator.Error![]align(direct_alignment) u8
   ```
   Returns `len` bytes aligned to 4096. Freed with plain `gpa.free(buf)`.
   *Tests:* 4096, 8192 and 65536 bytes, all `ptr % 4096 == 0`, exact `len`, no leaks.

4. **`fileio.openDirect`** in `src/fileio.zig`
   ```zig
   // src/fileio.zig
   pub fn openDirect(path: [*:0]const u8) Error!sys.fd_t
   ```
   `open(path, O_RDONLY | O_DIRECT | O_CLOEXEC)`. Map EINVAL (filesystem
   refuses O_DIRECT) to `error.DirectIoUnsupported`. Other errors pass through.
   *Tests:* the two O_DIRECT tests skip (rather than fail) on
   `DirectIoUnsupported`. In Docker Desktop they run, and pass.

5. **`fileio.writeAllAt`** in `src/fileio.zig`
   ```zig
   // src/fileio.zig
   pub fn writeAllAt(ring: *Ring, fd: sys.fd_t, data: []const u8, offset: u64) Error!void
   ```
   One WRITE at a time until all of `data` is written. On a short write,
   advance **both** the slice and the file offset. `res == 0` →
   `error.WriteZero`. `res < 0` → the decoded error. Consume every CQE.
   *Tests:* a 1 MiB round trip checked with plain `pread`; `"hello"`@0 +
   `"world"`@4096 gives a 4101-byte file with a zero hole.

6. **`fileio.readAt`** in `src/fileio.zig`
   ```zig
   // src/fileio.zig
   pub fn readAt(ring: *Ring, fd: sys.fd_t, buf: []u8, offset: u64) Error!usize
   ```
   READ until `buf` is full or EOF (`res == 0`), resuming short reads. Returns
   the byte count. *Tests:* a 10000-byte file read into 16 KiB gives 10000;
   from offset 9000 gives 1000; past EOF gives 0; fd 9999 gives
   `error.BadFileDescriptor` **and** `ring.peekCqe() == null` afterwards.

7. **`fileio.readBlocks`** in `src/fileio.zig`
   ```zig
   // src/fileio.zig
   pub fn readBlocks(ring: *Ring, fd: sys.fd_t, buf: []u8, block_size: u32, queue_depth: u32, latencies_ns: []u64) Error!BlockReadResult
   ```
   Read `buf.len / block_size` blocks. Block `i` is at file offset
   `i * block_size` and lands in `buf[i * block_size..][0..block_size]`, with
   `user_data = i`. Keep up to `queue_depth` READs in flight, with
   `queue_depth` clamped to `[1, ring.sq.entries]`. Each loop iteration: queue up
   to qd, **one** `submitAndWait(1)`, reap everything ready.
   `latencies_ns[i]` = submit-to-reap time in ns. Return
   `.{ .bytes, .max_inflight, .enter_calls }` (`enter_calls` is the
   `ring.enter_calls` delta).
   Edge cases the tests check:
   - 64 × 4 KiB at qd 1 and qd 8: the data is correct, `max_inflight == qd`,
     every latency is in (0, 5 s), qd 1 needs ≥ 64 enters and qd 8 needs < 64;
   - qd 64 on a 4-entry ring: `max_inflight == 4`;
   - a file of 3 blocks + 100 bytes read as 4 blocks: `error.ShortRead`;
   - on any error, stop queueing but **drain every in-flight READ** before
     returning the first error.

> [!GOTCHA]
> **Consume the CQE before you `try`.** The tempting line
> `const n = try ring_mod.cqeResult(cqe);` returns early on `-EBADF`. That
> leaves the CQE in the ring, and the next caller reaps *your* stale error.
> The bad-fd test checks `ring.peekCqe() == null` for this reason. Decode into
> a local error union, call `ring.cqeSeen(cqe)`, *then* `try`.

> [!GOTCHA]
> **Don't return from `readBlocks` while reads are in flight.** The kernel (or
> the SSD's DMA engine!) still holds the address of `buf`. If you return early,
> the caller frees `buf`, and a few microseconds later the device writes 4 KiB
> into memory that now belongs to someone else. Rust and Zig can't save you
> here: the borrow lives in the kernel. Stop queueing, drain, *then* return.

## Hints

### Hint 1 — Nudge: prepRead / prepWrite

You already wrote `prepNop`. If you factored out a little "zero everything, set
opcode/fd/user_data" helper back then, these are three extra lines each. If you
didn't, now's the time: you'll write seven more prep functions in stages 06–08.

### Hint 2 — Approach: prepRead / prepWrite

`sqe.* = std.mem.zeroes(Sqe)` wipes all 64 bytes. Then set `opcode`, `fd`,
`user_data`, and the three data fields: `addr` is a `u64`, so convert the
pointer with `@intFromPtr(buf.ptr)`. `len` is a `u32`, so `@intCast(buf.len)`.
`off` is the offset as-is.

### Hint 3 — Near-solution: prepRead / prepWrite

```zig
// src/ops.zig
fn reset(sqe: *Sqe, op: linux.IORING_OP, fd: linux.fd_t, user_data: u64) void {
    sqe.* = std.mem.zeroes(Sqe);
    sqe.opcode = op;
    sqe.fd = fd;
    sqe.user_data = user_data;
}

pub fn prepRead(sqe: *Sqe, fd: linux.fd_t, buf: []u8, offset: u64, user_data: u64) void {
    reset(sqe, .READ, fd, user_data);
    sqe.addr = @intFromPtr(buf.ptr);
    // len and off: one line each
}
```

### Hint 1 — Nudge: allocAligned

Zig 0.16's `Allocator` has `alignedAlloc(T, alignment, n)`. The alignment
parameter is a `std.mem.Alignment` (an enum of log2 values), not a plain
integer. Look for a decl that builds one from a byte count.

### Hint 1 — Nudge: openDirect

`linux.open` takes its flags as a packed struct `linux.O`, not an integer.
That matters here: `O_DIRECT` is `0o40000` on x86_64 but `0o200000` on
aarch64 (where `0o40000` is `O_DIRECTORY`!). Use the named field and let the
std pick the right bit for your target.

### Hint 2 — Approach: openDirect

`linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECT = true, .CLOEXEC = true }, 0)`
returns a raw `usize`. Run it through `sys.unwrap`. Catch the error, turn
`error.InvalidArgument` into `error.DirectIoUnsupported`, and return
everything else unchanged. `@intCast` the success value to `sys.fd_t`.

### Hint 3 — Near-solution: openDirect

```zig
// src/fileio.zig
pub fn openDirect(path: [*:0]const u8) Error!sys.fd_t {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECT = true, .CLOEXEC = true }, 0);
    const fd = sys.unwrap(rc) catch |err| switch (err) {
        error.InvalidArgument => return error.DirectIoUnsupported,
        else => return err,
    };
    return @intCast(fd);
}
```

### Hint 1 — Nudge: writeAllAt

Keep one counter, `done`. Everything is derived from it: the remaining slice
is `data[done..]` and the file offset is `offset + done`. The loop runs
`while (done < data.len)`.

### Hint 2 — Approach: writeAllAt

Per iteration: `getSqeAuto()`, `prepWrite(sqe, fd, data[done..], offset + done, 0)`,
then `waitCqe()`. Since you submit one op and wait for it, the next CQE is
yours. Then decode:

1. `const res = ring_mod.cqeResult(cqe);`: an error union, not tried yet,
2. `ring.cqeSeen(cqe);`: the slot goes back to the kernel,
3. `const n = try res;`, `if (n == 0) return error.WriteZero;`, `done += n`.

### Hint 3 — Near-solution: writeAllAt

```zig
// src/fileio.zig
pub fn writeAllAt(ring: *Ring, fd: sys.fd_t, data: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < data.len) {
        const sqe = try ring.getSqeAuto();
        ops.prepWrite(sqe, fd, data[done..], offset + done, 0);
        const cqe = try ring.waitCqe();
        const res = ring_mod.cqeResult(cqe);
        ring.cqeSeen(cqe);
        // unwrap res; 0 means WriteZero; otherwise advance done
    }
}
```

### Hint 1 — Nudge: readAt

`readAt` is `writeAllAt`'s mirror image with one difference: `res == 0` is
not an error. It means "end of file", so stop and return what you have.

### Hint 2 — Approach: readAt

Same loop and the same "decode, cqeSeen, then try" order. On `n == 0`, `break`.
Return `done`. Reading at an offset past EOF gives 0 on the very first READ,
so `readAt` returns 0. That's correct.

### Hint 3 — Near-solution: readAt

```zig
// src/fileio.zig
    var done: usize = 0;
    while (done < buf.len) {
        const sqe = try ring.getSqeAuto();
        ops.prepRead(sqe, fd, buf[done..], offset + done, 0);
        const cqe = try ring.waitCqe();
        const res = ring_mod.cqeResult(cqe);
        ring.cqeSeen(cqe);
        const n = try res;
        if (n == 0) break; // EOF
        done += n;
    }
    return done;
```

### Hint 1 — Nudge: readBlocks

You need four counters: `next` (the next block to queue), `inflight`,
`completed`, and `max_inflight`. Plus `first_err: ?Error = null`. The loop is
"refill, one enter, drain", and it ends when `completed == nblocks`, or
earlier if there's an error and nothing is left in flight.

### Hint 2 — Approach: readBlocks

- `const qd = std.math.clamp(queue_depth, 1, ring.sq.entries);` and
  remember `ring.enter_calls` at the start.
- **Refill:** while there's no error, `inflight < qd` and `next < nblocks`:
  `ring.getSqe() orelse break`, then `prepRead` block `next` into
  `buf[off..][0..block_size]` with `user_data = next`, and bump `inflight`.
  After the refill, write one `sys.nowNs()` timestamp into
  `latencies_ns[batch_start..next]` (the stub's tip: the slot holds the start
  time until the CQE turns it into a duration). Update `max_inflight`.
- **One enter:** `_ = try ring.submitAndWait(1);`
- **Drain:** `while (ring.peekCqe()) |cqe|`: read `user_data` and `res`,
  `cqeSeen`, `inflight -= 1`, `completed += 1`. An error, or
  `n < block_size`, sets `first_err` (if unset) and `continue`s. Otherwise
  `latencies_ns[idx] = now - latencies_ns[idx]`.
- At the top of the loop: `if (first_err != null and inflight == 0) break;`.

Why `getSqe` and not `getSqeAuto` here? `getSqeAuto` would submit behind your
back and break the "one enter per iteration" accounting the qd tests check.
Since qd ≤ `sq.entries`, a free slot is always there anyway.

### Hint 3 — Near-solution: readBlocks

```zig
// src/fileio.zig
    const nblocks: u32 = @intCast(buf.len / block_size);
    const qd = std.math.clamp(queue_depth, 1, ring.sq.entries);
    const calls_before = ring.enter_calls;
    var next: u32 = 0;
    var completed: u32 = 0;
    var inflight: u32 = 0;
    var max_inflight: u32 = 0;
    var first_err: ?Error = null;

    while (completed < nblocks) {
        if (first_err != null and inflight == 0) break;

        const batch_start = next;
        while (first_err == null and inflight < qd and next < nblocks) : (next += 1) {
            const sqe = ring.getSqe() orelse break;
            const off = @as(usize, next) * block_size;
            // prepRead block `next` into buf[off..][0..block_size], user_data = next
            inflight += 1;
        }
        if (next != batch_start) {
            // stamp latencies_ns[batch_start..next] with sys.nowNs(); update max_inflight
        }

        _ = try ring.submitAndWait(1);

        while (ring.peekCqe()) |cqe| {
            const idx: u32 = @intCast(cqe.user_data);
            const res = ring_mod.cqeResult(cqe);
            ring.cqeSeen(cqe);
            inflight -= 1;
            completed += 1;
            // error -> remember first_err, continue
            // n < block_size -> first_err = error.ShortRead, continue
            // else latencies_ns[idx] = sys.nowNs() - latencies_ns[idx]
        }
    }
    if (first_err) |err| return err;
    return .{ .bytes = buf.len, .max_inflight = max_inflight, .enter_calls = ring.enter_calls - calls_before };
```

> [!NOTE]
> Why `@as(usize, next) * block_size`? `next` and `block_size` are both `u32`,
> so their product is a `u32` too, and that overflows at 4 GiB. In a Debug
> build that's a panic. In ReleaseFast it silently wraps, and you read the
> wrong part of the file. Widen first.

## Checkpoint

Run the tests:

```terminal
$ ./quest test 05
Proxy Quest · 01-xray · stages 00..05 · docker (aarch64-linux-musl)

building test binaries...

── stage 00 — Zig 0.16 catch-up ──
  ✓ writeBanner prints the exact banner line
  ...
── stage 05 — Real I/O: files & NVMe ──
  ✓ prepRead / prepWrite fill the right fields
  ✓ writeAllAt + readAt round-trip 1 MiB
  ✓ writeAllAt honours the offset
  ✓ readAt stops at EOF and reads from an offset
  ✓ a READ on a bad fd reports EBADF through the CQE
  ✓ readBlocks at queue depth 1 and 8
  ✓ readBlocks: queue depth is clamped to the ring size
  ✓ readBlocks reports a short read
  ✓ allocAligned returns 4096-aligned memory
  ✓ O_DIRECT: an aligned read bypasses the page cache
  ✓ O_DIRECT: a misaligned buffer gets EINVAL

  11 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✓ stage 04 — Batching & pressure
  ✓ stage 05 — Real I/O: files & NVMe

All stages up to 05 pass. Next: ./quest test 06
```

Before you start, the stubs stop at the first one:

```terminal
── stage 05 — Real I/O: files & NVMe ──
  ✗ prepRead / prepWrite fill the right fields
      TODO(stage 05): ops.prepRead: READ with addr/len/off
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.
```

And here's what the batching check says if you submit after every SQE
instead of once per refill:

```terminal
  ✗ readBlocks at queue depth 1 and 8
      qd=8 made 76 io_uring_enter calls for 64 blocks: submit each batch with ONE enter
```

On Linux, the two O_DIRECT tests show up as `- O_DIRECT: ... (skipped)` if
`/tmp` is tmpfs on a kernel older than 6.6. That's fine: the skip message says why.

Now play. `./quest shell` drops you into the container with `xray` on `$PATH`:

```terminal
$ ./quest shell
/work # dd if=/dev/urandom of=/tmp/f bs=1M count=8 && sync
/work # for q in 1 8 32; do xray readbench /tmp/f --qd $q; done
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 50.30ms total, p50 25.5us p99 49.8us
2048 blocks of 4096B, qd 8 (max in flight 8), 309 enters, 15.69ms total, p50 36.0us p99 91.0us
2048 blocks of 4096B, qd 32 (max in flight 32), 135 enters, 29.77ms total, p50 96.7us p99 12.56ms
/work # for q in 1 8 32; do xray readbench /tmp/f --qd $q --direct; done
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 116.45ms total, p50 52.7us p99 121.8us (O_DIRECT)
2048 blocks of 4096B, qd 8 (max in flight 8), 275 enters, 47.13ms total, p50 120.1us p99 859.2us (O_DIRECT)
2048 blocks of 4096B, qd 32 (max in flight 32), 94 enters, 12.23ms total, p50 181.0us p99 411.5us (O_DIRECT)
```

Those `/tmp` numbers are noisy, and the buffered qd-32 run got *slower* than
qd 8 (look at that 12.56 ms p99). Now you know why: on overlayfs every read
goes through an io-wq thread, so you're measuring thread wakeups, not storage.
For the cleaner run from the Concept section, put the file on `/data`
instead. `./quest shell` (and `./quest run`) mount a named Docker volume there,
`proxy-quest-data`, which is a plain ext4 directory on the VM's disk and keeps
its files between runs:

```terminal
$ ./quest shell
/work # dd if=/dev/urandom of=/data/f bs=1M count=8 && sync
/work # for q in 1 8 32; do xray readbench /data/f --qd $q; done
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 3.27ms total, p50 1.5us p99 4.2us
2048 blocks of 4096B, qd 8 (max in flight 8), 256 enters, 2.30ms total, p50 7.8us p99 15.7us
2048 blocks of 4096B, qd 32 (max in flight 32), 64 enters, 1.87ms total, p50 24.7us p99 40.1us
```

Page-cache hits complete *inline*: 1.5 µs per read at qd 1, and exactly
`2048 / qd` enters. (At qd 32 the "latency" is just the time for one enter
to copy 32 pages. Every read in the batch finishes inside the same syscall.)
Compare that with O_DIRECT on the same volume (39.8 µs at qd 1, shown in the
Concept section). That gap is the price of going to the device on every read.
Your numbers will differ from run to run. For less Debug overhead in the
page-cache case, start the shell with `./quest shell -O ReleaseFast`.

> [!NOTE]
> All of these numbers come from a Linux VM on a Mac, whose "disk" is a
> virtio device backed by a file on the Mac's SSD. They show the *shape*:
> fewer enters, higher per-op latency, much higher throughput. They don't show
> what NVMe can do. If you have a Linux box with an NVMe drive, run
> `./quest run -- readbench /path/on/nvme/file --qd 1 --direct` and then
> `--qd 32`. On Linux, `./quest` runs natively, no Docker.

## Stretch goal

Pick one (or all, it's your evening):

1. **Find the knee.** Script readbench for `qd` in 1, 2, 4, ..., 64 and
   `--bs` in 4 KiB, 16 KiB, 64 KiB with `--direct`. Plot IOPS and p99 against
   qd. Where does throughput stop rising while latency keeps climbing? On
   real NVMe, compare against the drive's spec sheet.
2. **Spot the workers yourself.** While a big `readbench` runs, run
   `cat /proc/$(pidof xray)/task/*/comm | sort | uniq -c`. Try `/tmp`, a
   synced volume, and an unsynced one. Then try capping the pool with
   `IORING_REGISTER_IOWQ_MAX_WORKERS` (`io_uring_register(2)`): what happens
   to throughput on overlayfs?
3. **Writes too.** Add a `writeBlocks` twin and an O_DIRECT write path. What
   happens to `dd`'s dirty pages and to your direct-read timings if you skip
   the `sync`?
4. **Ask the kernel for the alignment.** Call `statx` with `STATX_DIOALIGN`
   and print `stx_dio_mem_align` / `stx_dio_offset_align` for `/tmp`, `/data`
   and an NVMe file.

## Further reading

- **Man pages:** `io_uring_enter(2)` (the `IORING_OP_READ` / `IORING_OP_WRITE`
  entries and the SQE field table), `io_uring_prep_read(3)`, `open(2)` (the
  "O_DIRECT" section in NOTES, on alignment), `statx(2)` (`STATX_DIOALIGN`),
  `pread(2)`.
- **io_uring, the issue path:** `io_uring/io_uring.c` (`io_submit_sqes`,
  `io_issue_sqe`, `io_queue_async`, `io_queue_iowq`); `io_uring/rw.c`
  (`io_read`, `__io_read`, `io_rw_should_retry`, `io_complete_rw`);
  `io_uring/io-wq.c` (the worker pool, the threads named `iou-wrk-<pid>`).
- **Page cache & direct I/O:** `mm/filemap.c` (`filemap_read`,
  `kiocb_write_and_wait`), `fs/iomap/direct-io.c` (`iomap_dio_rw`, and the
  `IOCB_NOWAIT` checks), `fs/ext4/file.c` (`ext4_file_read_iter`,
  `ext4_dio_read_iter`).
- **Block layer:** `block/blk-mq.c` (`blk_mq_submit_bio`),
  `block/blk-mq-cpumap.c` (CPU → hardware queue mapping), the kernel doc
  `Documentation/block/blk-mq.rst`.
- **NVMe:** `drivers/nvme/host/pci.c` (`nvme_queue_rq`, `nvme_irq`,
  `nvme_setup_io_queues`); the *NVM Express Base Specification*, "Queuing
  Model" chapter (submission/completion queues, doorbells, phase tag).
- **Design:** Jens Axboe, *Efficient IO with io_uring* (kernel.dk/io_uring.pdf).
  The "why" behind the ring, from its author.
