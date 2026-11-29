# Project 1: X-Ray, stage contract

This is the API contract between the code harness and the lessons. For each
stage it lists what the learner implements (exact signatures), which tests
check it, the expected behaviour, the gotchas the tests catch, and numbers or
outputs a lesson can show.

- Workspace: `projects/01-xray/` (stubs). Reference solution:
  `.reference/01-xray/` (spoilers).
- Run: `./quest test NN` from the repo root. It builds `tests/stage00..NN` for
  `<arch>-linux-musl`, runs them in order (in Docker on macOS, natively on
  Linux) and stops at the first failing stage.
- Each stage has one test binary. A stub panics with
  `TODO(stage NN): <file>.<fn>: <what to do>`. The custom runner
  (`tests/runner.zig`) prints that message and stops that stage's binary, so
  the learner sees the first unimplemented function and nothing else.
- Assertion failures print a short explanation and a `hint:` under the failing
  test's name. A test that hangs is killed by a per-test watchdog, which prints
  a hint (`TIMEOUT: still running after Ns.`). `./quest` also adds a 120 s
  per-stage timeout (`QUEST_TIMEOUT`); a stage that hits it prints
  `✗ stage NN timed out after 120s`. (Containers run with `docker run --init`
  so the test binary is not PID 1. PID 1 ignores SIGTERM, which is why that
  timeout used to never fire in Docker.)
- Memory leaks are checked: every test uses `std.testing.allocator`, and a
  leak fails the test.
- `QUEST_TRACE=1 ./quest test NN` also prints error return traces.

## Module layout (`src/`)

| file          | stages | learner implements? |
|---------------|--------|---------------------|
| `catchup.zig` | 00     | yes |
| `sys.zig`     | 01, 02 | yes (`close`, `nowNs`, `sleepNs` are pre-supplied) |
| `ring.zig`    | 01–04  | yes (types, `feature_names`, `Observer` are pre-supplied) |
| `ops.zig`     | 03–08  | yes |
| `fileio.zig`  | 05     | yes |
| `echo.zig`    | 06     | yes (types pre-supplied) |
| `proxy.zig`   | 07, 08 | yes (types and `Session.pipe/src/dst` pre-supplied) |
| `xray.zig`    | 08     | yes (`Stats.init/deinit` pre-supplied) |
| `net.zig`     | –      | no: socket plumbing (`Address.parse`, `listenTcp`, `localPort`, `socketTcp`) |
| `tui.zig`     | –      | no: ANSI constants, `bar`, `fmtDuration`, `fmtBytes` |
| `main.zig`    | –      | no: the `xray` CLI (one subcommand per stage) |
| `root.zig`    | –      | no: re-exports everything as module `xray` |

Rules the harness enforces or relies on:

- No `std.os.linux.IoUring`. ABI definitions from `std.os.linux`
  (`io_uring_setup/enter`, `io_uring_params`, `io_uring_sqe`, `io_uring_cqe`,
  `IORING_*`) are fine. The `prep_*` methods on `io_uring_sqe` should not be
  used; the learner writes `ops.zig`.
- Types used throughout: `Sqe = linux.io_uring_sqe`,
  `Cqe = linux.io_uring_cqe`, `Params = linux.io_uring_params`,
  `sys.fd_t = linux.fd_t`, `sys.Region = []align(std.heap.page_size_min) u8`.

CLI (`main.zig`, pre-supplied), runnable with `./quest run -- <args>`:

```
xray hello [words...]                               stage 00
xray params [entries]                               stage 01
xray nop [--count N] [--batch B]                    stage 03/04
xray readbench FILE [--qd N] [--bs N] [--direct]    stage 05
xray echo --listen ADDR                             stage 06
xray proxy --listen ADDR --upstream ADDR [--xray] [--sessions N]   stage 07/08
```

ADDR is `a.b.c.d:port`, `localhost:port` or `:port`. Hostnames are not
resolved. `./quest run` publishes every `--listen` port. `./quest shell` opens
a shell in the container with `xray` on `$PATH` and ports 8080 and 9000
published (override with `QUEST_PORTS`). It always passes `-i` and adds `-t`
only when stdin is a terminal, so `echo 'xray params' | ./quest shell` works.

`./quest run` and `./quest shell` (Docker mode) also mount a named Docker
volume, `proxy-quest-data` (override with `QUEST_VOLUME`), at **`/data`**. It
lives on the VM's ext4 disk, not on the container's overlayfs root, so
`readbench` there (especially `--direct`) measures storage rather than io-wq
punting (see stage 05), and files there survive between runs.

Both accept `-O MODE` (or `QUEST_OPTIMIZE=MODE`) to build the CLI with
`-Doptimize=MODE`: `Debug` (default), `ReleaseSafe`, `ReleaseFast`,
`ReleaseSmall`. Use `./quest run -O ReleaseFast -- nop ...` or
`./quest shell -O ReleaseFast` for benchmark numbers that aren't dominated by
Debug overhead. Test binaries are always Debug. (Each build is copied to
`.quest-cache/bin/<checksum>/` before it is mounted, because Docker Desktop's
file sharing can briefly serve a stale `zig-out/bin` right after a rebuild.)

---

## Stage 00: Zig 0.16 catch-up

**Implement** (`src/catchup.zig`):

```zig
pub fn writeBanner(w: *std.Io.Writer, project: []const u8, stage: u8, title: []const u8) std.Io.Writer.Error!void
pub fn writeReport(w: *std.Io.Writer, lines: []const []const u8) std.Io.Writer.Error!void
pub const ParsePortsError = error{InvalidPort} || std.mem.Allocator.Error;
pub fn parsePorts(gpa: std.mem.Allocator, csv: []const u8) ParsePortsError![]u16
```

**Behaviour**
- `writeBanner` writes exactly `== Proxy Quest :: <project> :: stage <NN> :: <title> ==\n`,
  with NN zero-padded to 2 digits (`{d:0>2}`). It does not flush.
- `writeReport` writes `"<n>. <line>\n"` for each line (n from 1), then
  `"-- <count> items --\n"`, then **flushes**.
- `parsePorts` splits on `,`, trims spaces and tabs, skips empty items, and
  parses decimal ports in 1..65535. Anything else is `error.InvalidPort`. It
  returns a caller-owned slice built with an unmanaged `std.ArrayList(u16)`
  (`.empty`, `append(gpa, x)`, `toOwnedSlice(gpa)`, `errdefer list.deinit(gpa)`).

**Tests** (`tests/stage00.zig`)
| test | checks |
|---|---|
| writeBanner prints the exact banner line | `(w, "X-Ray", 3, "First light: NOP")` gives `== Proxy Quest :: X-Ray :: stage 03 :: First light: NOP ==\n` |
| writeBanner does not pad two-digit stages further | stage 12 gives `stage 12` |
| writeReport numbers lines and flushes them to the sink | 64-byte buffered writer: without `flush()` the sink receives **nothing** |
| writeReport with a tiny buffer still delivers every byte | 8-byte buffer, output larger than the buffer |
| writeReport with no lines | output is just `-- 0 items --\n` |
| parsePorts parses a clean list | `"8080,9000,9001"` |
| parsePorts trims whitespace and skips empty items | `" 8080 ,, 9000,\t9001 ,"` gives {8080, 9000, 9001} |
| parsePorts of an empty string is an empty slice | `""` gives `len == 0` (still freeable) |
| parsePorts rejects bad ports without leaking | `"80,abc"`, `"0"`, `"70000"`, `"80,-1"`, `"8080,9000,x"` all give `error.InvalidPort`; a missing `errdefer` shows up as a leak |

**Gotchas caught**: forgetting `flush()`; missing `errdefer` (leak);
returning `list.items` instead of `toOwnedSlice` (the test allocator panics with
"Invalid free" and the binary exits 139; `quest` prints a stage-00-specific hint).

**Show in the lesson**: `./quest run -- hello a b c` prints
```
== Proxy Quest :: X-Ray :: stage 00 :: Zig 0.16 catch-up ==
1. a
2. b
3. c
-- 3 items --
```
`main.zig` shows juicy main: `pub fn main(init: std.process.Init) !void`,
`init.arena.allocator()`, `init.minimal.args.toSlice(arena)`, `init.gpa`, and
`Io.File.Writer.init(.stdout(), init.io, &buf)` with `.interface` and
`flush()`. `build.zig` shows `root_module = b.createModule(...)`, a custom
`test_runner`, and the `-Dupto` / `tests` / `test-NN` steps.

---

## Stage 01: Hello, ring fd

**Implement**
```zig
// src/sys.zig
pub fn errnoOf(rc: usize) u16
pub fn unwrap(rc: usize) sys.Error!usize
pub fn setup(entries: u32, params: *linux.io_uring_params) sys.Error!sys.fd_t
pub fn enter(fd: sys.fd_t, to_submit: u32, min_complete: u32, flags: u32) sys.Error!u32
// src/ring.zig
pub fn writeParams(w: *std.Io.Writer, p: *const Params) std.Io.Writer.Error!void
```
`sys.Error = error{ InvalidArgument, OutOfMemory, PermissionDenied, ProcessFdQuotaExceeded, SystemFdQuotaExceeded, NotSupported, DeviceBusy, WouldBlock, Interrupted, BadFileDescriptor, BadAddress, Unexpected }`
with the mapping EINVAL→InvalidArgument, ENOMEM→OutOfMemory,
EPERM/EACCES→PermissionDenied, EMFILE→ProcessFdQuotaExceeded,
ENFILE→SystemFdQuotaExceeded, ENOSYS/EOPNOTSUPP→NotSupported,
EBUSY→DeviceBusy, EAGAIN→WouldBlock, EINTR→Interrupted,
EBADF→BadFileDescriptor, EFAULT→BadAddress, anything else→Unexpected.

**Behaviour**
- `errnoOf`: bit-cast to `isize`. Values in -4095..-1 give the positive
  errno; anything else (including -4096 and 0x8000_0000_0000_0000) gives 0.
- `setup` passes the caller's params through (it must **not** zero them, so
  CQSIZE works) and returns the fd.
- `writeParams` output (exact):
  ```
  io_uring: sq_entries=<d> cq_entries=<d> flags=0x<lowercase hex>\n
  features:[ NAME]...\n
  ```
  Names come from `ring.feature_names` in table order, each with a leading
  space. Bits not in the table are appended once as ` +0x<hex>`. With
  features == 0 the line is `features: (none)\n`. It does not flush.

**Tests** (`tests/stage01.zig`)
| test | checks |
|---|---|
| errnoOf: success values decode to 0 | 0, 3, 4096, -4096, 0x8000…0 |
| errnoOf: -errno values decode to the errno | -1→1, -22→22, -4095→4095 |
| unwrap passes results through and maps errnos to errors | the full mapping table above; ENOENT/EPIPE → Unexpected |
| setup(8) returns a ring fd and fills in params | sq 8, cq 16, features ≠ 0, offsets filled |
| setup rounds entries up to a power of two | 5→8, 1→1, 100→128, 4096→4096 (cq = 2×sq) |
| setup(0) fails with error.InvalidArgument | |
| IORING_SETUP_CQSIZE picks the CQ size | entries 4 + CQSIZE 64 gives cq 64 |
| the kernel has the features later stages rely on | SINGLE_MMAP, NODROP, FAST_POLL, EXT_ARG |
| writeParams prints the exact summary | SINGLE_MMAP\|NODROP\|EXT_ARG gives `features: SINGLE_MMAP NODROP EXT_ARG` |
| writeParams: flags in hex, no features, unknown bits | `flags=0x88`, `features: (none)`, `features: SINGLE_MMAP +0x80000000` |
| writeParams on a real ring | contains `io_uring: sq_entries=8 cq_entries=16 ` and ` SINGLE_MMAP NODROP` |
| enter with nothing to do returns 0 | `enter(fd,0,0,0) == 0`; `enter(-1,…)` gives `error.BadFileDescriptor` |

**Gotchas caught**: treating every "negative" usize as an error (-4096
boundary); zeroing params inside setup; not decoding errno into the right
error.

**Show in the lesson** (Docker Desktop, LinuxKit 6.5.11, aarch64):
`./quest run -- params 8`
```
io_uring: sq_entries=8 cq_entries=16 flags=0x0
features: SINGLE_MMAP NODROP SUBMIT_STABLE RW_CUR_POS CUR_PERSONALITY FAST_POLL POLL_32BITS SQPOLL_NONFIXED EXT_ARG NATIVE_WORKERS RSRC_TAGS CQE_SKIP LINKED_FILE REG_REG_RING
sq_off: head=0 tail=64 ring_mask=256 ring_entries=264 flags=276 dropped=272 array=576
cq_off: head=128 tail=192 ring_mask=260 ring_entries=268 overflow=284 cqes=320
```
(features = 0x3fff on that kernel. head and tail are on separate cache lines.
With 4 entries, `array=448`.)

---

## Stage 02: Mapping the rings

**Implement**
```zig
// src/sys.zig
pub fn mmapShared(fd: sys.fd_t, len: usize, offset: u64) sys.Error!sys.Region   // PROT_READ|WRITE, MAP_SHARED|MAP_POPULATE
pub fn munmap(region: sys.Region) void
// src/ring.zig
pub fn sqRingSize(p: *const Params) usize   // sq_off.array + sq_entries * @sizeOf(u32)
pub fn cqRingSize(p: *const Params) usize   // cq_off.cqes + cq_entries * @sizeOf(Cqe)
pub const InitOptions = struct { flags: u32 = 0, cq_entries: u32 = 0 };
pub fn Ring.init(entries: u32, opts: InitOptions) sys.Error!Ring
pub fn Ring.deinit(self: *Ring) void
```
`Ring` fields (pre-declared): `fd, params, sq: SubmissionQueue, cq: CompletionQueue, sq_region, cq_region, sqe_region, enter_calls: u64 = 0, observer: ?Observer = null`.
`SubmissionQueue { head: *u32, tail: *u32, mask: u32, entries: u32, flags: *u32, dropped: *u32, array: []u32, sqes: []Sqe, sqe_tail: u32 = 0, sqe_head: u32 = 0 }`.
`CompletionQueue { head: *u32, tail: *u32, mask: u32, entries: u32, overflow: *u32, cqes: []Cqe }`.

**Behaviour**
- `opts.cq_entries != 0` sets `IORING_SETUP_CQSIZE` and `params.cq_entries`.
- With `IORING_FEAT_SINGLE_MMAP`, map once at `IORING_OFF_SQ_RING` with size
  `max(sqRingSize, cqRingSize)` and set `cq_region = sq_region` (same slice).
  Otherwise map the CQ at `IORING_OFF_CQ_RING`. SQEs:
  `sq_entries * @sizeOf(Sqe)` at `IORING_OFF_SQES`.
- Every pointer is `region.ptr + offset` from `sq_off`/`cq_off`. `mask` and
  `entries` are read once from the ring.
- `sq.array` is filled with the identity mapping (`array[i] = i`) so later
  stages publish by bumping the tail only.
- `errdefer` cleanup on failure. `deinit` unmaps the CQ region only if
  `cq_region.ptr != sq_region.ptr`, then closes the fd.

**Tests** (`tests/stage02.zig`)
| test | checks |
|---|---|
| sqRingSize / cqRingSize follow the offsets | formulae against real params |
| mmapShared maps a ring region | len kept, page-aligned, `*ring_entries == 8` visible through the map |
| Ring.init(8) maps the rings | sq entries 8 / mask 7, cq 16 / 15, slice lengths, params kept, fd open |
| head and tail start at zero | shared and local counters |
| every pointer lands at its offset inside the mapped regions | each pointer == base + offset; arrays inside their regions |
| SINGLE_MMAP: the CQ ring shares the SQ mapping | `cq_region.ptr == sq_region.ptr`, len ≥ max(sizes) |
| the SQ index array starts as the identity mapping | 16 entries |
| init honours cq_entries | `init(4, .{ .cq_entries = 32 })` gives cq 32 / mask 31 |
| init propagates setup errors | `init(0)` gives `error.InvalidArgument` |
| deinit closes the ring fd | `fcntl(F_GETFD)` fails afterwards |
| many rings can be created and destroyed | 200 × init(64)/deinit (catches leaked fds) |
| the kernel sees what you write through the mappings (MAP_SHARED) | hand-writes a NOP into `sqes[0]` (user_data `0x5eedcafe`) and stores `*sq.tail = 1`; the kernel's `SqTail` in `/proc/self/fdinfo/<fd>` must be 1; then a raw `io_uring_enter(fd, 1, 0, 0)` must consume 1 SQE, `*cq.tail` must read 1 and `cqes[0].user_data` must be `0x5eedcafe` (catches MAP_PRIVATE on any of the three regions). If fdinfo has no `SqTail` line it relies on the enter check alone |
| init + deinit leave no mappings behind | number of `io_uring` lines in `/proc/self/maps` grows on init and is back to the old value after deinit (catches a deinit that only closes the fd); skips if `/proc/self/maps` is unreadable |
| deinit unmaps every region exactly once | a forked child runs init(8), installs a seccomp filter that traps `munmap(addr, ...)` for the `sq_region` / `sqe_region` (/ separate `cq_region`) addresses and counts the hits in a SIGSYS handler (the trapped munmap is skipped), then runs deinit: each region must be unmapped exactly once (catches double-unmapping the aliased SINGLE_MMAP region and leaked mappings). Skips if seccomp is unavailable |

Failure messages of the new tests (exact text, `<fd>`/counts vary):
```
  ✗ the kernel sees what you write through the mappings (MAP_SHARED)
      you stored 1 into *ring.sq.tail, but the kernel still reads SqTail = 0 (from /proc/self/fdinfo/3)
      hint: map the rings with MAP_SHARED. With MAP_PRIVATE your first write copies the page, so the kernel never sees your writes and stage 03's NOPs never run
```
(without the fdinfo line: `the kernel consumed 0 SQEs after you stored sq tail = 1`,
`hint: map the SQ ring with MAP_SHARED (MAP_PRIVATE gives you a private copy the kernel never sees)`;
`the NOP completed, but *ring.cq.tail reads N, not 1` for a private CQ ring;
`cqes[0].user_data: expected 1592642302, got 0` for a private SQE array.)
```
  ✗ init + deinit leave no mappings behind
      2 io_uring mapping(s) still in /proc/self/maps after deinit (416 before init, 418 while the ring was up)
      hint: deinit must munmap sqe_region, sq_region and (when it is a separate mapping) cq_region, not just close the fd. A mapping keeps the ring's memory alive even after the fd is closed
  ✗ deinit unmaps every region exactly once
      deinit never unmapped sq_region (the address shared by the SQ and CQ rings), so that mapping leaks
      hint: sys.munmap(self.sq_region) in deinit
```
(The "before init" count includes the mappings leaked by the earlier tests.)
```
  ✗ deinit unmaps every region exactly once
      deinit unmapped the SQ/CQ ring mapping twice
      hint: with IORING_FEAT_SINGLE_MMAP, cq_region IS sq_region (same pointer). Unmap the CQ region only if cq_region.ptr != sq_region.ptr. A second munmap of that address silently unmaps whatever got mapped there in between (in a real program, another thread's memory)
```
Other messages from that test: `deinit unmapped sqe_region never (expected once)`
plus `hint: the SQE array is its own mapping (IORING_OFF_SQES); deinit must sys.munmap(self.sqe_region)`,
and, without SINGLE_MMAP, `deinit unmapped cq_region <never|twice> (expected once): ...`.

**Gotchas caught**: MAP_PRIVATE (the kernel never sees your writes; caught
here by the MAP_SHARED test instead of surfacing in stage 03), wrong offsets,
mapping only the SQ ring's own size under SINGLE_MMAP, double-unmapping the
aliased region, a deinit that leaks mappings, leaking fds.

---

## Stage 03: First light, NOP

**Implement**
```zig
// src/ring.zig
pub inline fn ringUsed(head: u32, tail: u32) u32            // tail -% head
pub fn cqeResult(cqe: *const Cqe) sys.Error!u32             // sign-extend res, reuse sys.unwrap
pub fn Ring.getSqe(self: *Ring) ?*Sqe
pub fn Ring.flushSq(self: *Ring) u32
pub fn Ring.submit(self: *Ring) sys.Error!u32               // submitAndWait(0)
pub fn Ring.submitAndWait(self: *Ring, wait_nr: u32) sys.Error!u32
pub fn Ring.peekCqe(self: *Ring) ?*Cqe
pub fn Ring.cqeSeen(self: *Ring, cqe: *Cqe) void
pub fn Ring.cqAdvance(self: *Ring, n: u32) void
pub fn Ring.waitCqe(self: *Ring) sys.Error!*Cqe
// src/ops.zig
pub fn prepNop(sqe: *Sqe, user_data: u64) void              // zero all, opcode NOP, fd -1
```
`Observer` (pre-supplied):
`struct { ctx: *anyopaque, on_submit: *const fn (*anyopaque, *const Sqe, now_ns: u64) void, on_complete: *const fn (*anyopaque, *const Cqe, now_ns: u64) void }`.

**Behaviour / memory ordering**
- `getSqe`: `head = @atomicLoad(u32, sq.head, .acquire)`. If
  `sqe_tail -% head >= entries` return null. Otherwise return
  `&sqes[sqe_tail & mask]` and bump `sqe_tail`. It **does not publish**.
- `flushSq`: if `sqe_tail != sqe_head`, call `observer.on_submit` for each SQE
  in `sqe_head..sqe_tail` (when the observer is set), set
  `sqe_head = sqe_tail`, then `@atomicStore(u32, sq.tail, sqe_tail, .release)`.
  Returns `sqe_tail -% acquire(sq.head)`, the value to use as `to_submit`.
- `submitAndWait(n)`: flush; if nothing to submit, `n == 0` and no overflow
  flag, return 0 **without a syscall**. Otherwise
  `io_uring_enter(fd, to_submit, n, GETEVENTS if n > 0 or overflow flag set)`,
  retry on EINTR, and `enter_calls += 1` per syscall.
- `peekCqe`: `tail = @atomicLoad(u32, cq.tail, .acquire)`, compare with our
  own head, return `&cqes[head & mask]`.
- `cqeSeen`: call `observer.on_complete` if set, then `cqAdvance(1)`.
  `cqAdvance`: `@atomicStore(u32, cq.head, head +% n, .release)`.
- `waitCqe`: loop { peek; else `submitAndWait(1)` }.
- Head and tail are free-running u32s. Store them unmasked; mask only to index.

**Tests** (`tests/stage03.zig`)
| test | checks |
|---|---|
| ringUsed is wrap-safe | (0xFFFF_FFFE, 2) → 4, (0xFFFF_FFFF, 0) → 1 |
| cqeResult decodes res | 5→5, 0→0, -22→InvalidArgument, -9→BadFileDescriptor |
| prepNop overwrites every field of a dirty SQE | SQE pre-filled with 0xAA: every field checked |
| getSqe hands out consecutive slots without publishing them | `&sqes[0]`, `&sqes[1]`, `sqe_tail == 2`, shared tail still 0 |
| flushSq publishes the tail | returns 2, shared tail 2, `sqe_head` 2, a second flush still returns 2 |
| first light: a NOP comes back with its user_data | user_data 0xdeadbeef round-trips, res 0, cq head 1 |
| peekCqe is null on an empty CQ | |
| waitCqe submits pending SQEs itself | un-submitted NOP + waitCqe returns |
| submitAndWait(n) returns with n completions ready | 3 NOPs in order |
| 1000 NOPs through a 4-entry ring (free-running counters) | shared sq tail == 1000, sq head == 1000, cq head == 1000 |
| cqAdvance(n) moves the head by n | |
| flushSq and cqeSeen report to ring.observer | on_submit only at flush, only for new SQEs; on_complete in cqeSeen |

**Gotchas caught**: publishing in getSqe, storing a masked tail (the
1000-NOP test fails with `shared sq tail: expected 1000, got 0`), not zeroing
reused SQEs, non-wrapping subtraction, forgetting to advance the CQ head,
i32 `res` not sign-extended.
Not testable (a lesson topic): the release/acquire orderings. x86 is TSO and
the bug rarely shows on arm64 either. The reference uses release on SQ tail
and CQ head stores, and acquire on SQ head, CQ tail and SQ flags loads.

---

## Stage 04: Batching & pressure

**Implement** (`src/ring.zig`)
```zig
pub fn Ring.sqSpaceLeft(self: *Ring) u32          // entries - sqPending()
pub fn Ring.sqPending(self: *Ring) u32            // sqe_tail -% acquire(sq.head)
pub fn Ring.cqReady(self: *Ring) u32              // acquire(cq.tail) -% cq.head
pub fn Ring.cqOverflowFlag(self: *Ring) bool      // acquire(sq.flags) & IORING_SQ_CQ_OVERFLOW
pub fn Ring.getSqeAuto(self: *Ring) (sys.Error || error{SubmissionQueueFull})!*Sqe
pub fn Ring.copyCqes(self: *Ring, out: []Cqe, wait_nr: u32) sys.Error!u32
```
**Behaviour**
- `getSqeAuto`: `getSqe`, else `submit()` once and retry. If it is still full,
  return `error.SubmissionQueueFull`.
- `copyCqes`: if `cqReady() < wait_nr`, or nothing is ready but the overflow
  flag is set, call `submitAndWait(wait_nr)` first (that enter carries
  GETEVENTS, which flushes the kernel's overflow backlog). Then copy
  `min(ready, out.len)` CQEs from `(head + i) & mask`, call
  `observer.on_complete` for each, and `cqAdvance(n)` once.

**Tests** (`tests/stage04.zig`)
| test | checks |
|---|---|
| getSqe returns null when the SQ is full | 9th of 8 is null; sqSpaceLeft 0 → 8 after submit; sqPending 8 → 0 |
| a batch of 8 NOPs costs one io_uring_enter | `enter_calls` delta 1, `cqReady() == 8` |
| submit with nothing to do makes no syscall | delta 0 |
| copyCqes reaps a whole batch in order | user_data 100..107, cq head 8 |
| copyCqes handles CQ wrap-around and small output buffers | 40 NOPs on a 4-entry ring, out buffer of 3, strictly ordered |
| copyCqes(out, wait_nr) waits for wait_nr completions | unsubmitted SQEs + wait_nr 4 |
| getSqeAuto submits when the SQ is full | 6 on a 4-ring: exactly 1 enter during the 6 calls |
| batching: 64 NOPs one-by-one vs in batches of 8 | exactly 64 vs 8 enters |
| CQ overflow: with NODROP nothing is lost | 4-ring (8 CQEs), 12 NOPs unreaped: cqReady 8, overflow flag set, `*cq.overflow == 0`; draining recovers all 12 in order; flag clears |

**Gotchas caught**: overwriting unsubmitted SQEs, syscalls when idle,
wrap-around in batch copy, the overflow backlog that only comes back with
GETEVENTS (`CQEs recovered: expected 12, got 8`).

**Show in the lesson** (`./quest run -- nop ...`, Debug build, Docker Desktop on Apple silicon):
```
100000 NOPs, batch 1: 100000 io_uring_enter calls, 465 ns/op
100000 NOPs, batch 32: 3125 io_uring_enter calls, 98 ns/op
100000 NOPs, batch 64: 1563 io_uring_enter calls, 91 ns/op
```
The enter counts are exact (`ceil(count / batch)`: 100000 / 64 gives 1563;
`--count 50000 --batch 64` gives 782). The ns/op numbers vary from run to run
by 10–30 %, so lessons should present them as an example. With
`./quest run -O ReleaseFast -- nop ...` the same runs gave 393 / 30 / 29 ns/op:
batching gains far more once Debug overhead is gone.

---

## Stage 05: Real I/O, files & NVMe

**Implement**
```zig
// src/ops.zig
pub fn prepRead(sqe: *Sqe, fd: linux.fd_t, buf: []u8, offset: u64, user_data: u64) void
pub fn prepWrite(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, offset: u64, user_data: u64) void
// src/fileio.zig
pub const Error = sys.Error || error{ SubmissionQueueFull, ShortRead, WriteZero, DirectIoUnsupported };
pub const direct_alignment = 4096;
pub fn allocAligned(gpa: Allocator, len: usize) Allocator.Error![]align(direct_alignment) u8
pub fn openDirect(path: [*:0]const u8) Error!sys.fd_t      // O_RDONLY|O_DIRECT|O_CLOEXEC; EINVAL -> DirectIoUnsupported
pub fn writeAllAt(ring: *Ring, fd: sys.fd_t, data: []const u8, offset: u64) Error!void
pub fn readAt(ring: *Ring, fd: sys.fd_t, buf: []u8, offset: u64) Error!usize
pub const BlockReadResult = struct { bytes: usize, max_inflight: u32, enter_calls: u64 };
pub fn readBlocks(ring: *Ring, fd: sys.fd_t, buf: []u8, block_size: u32, queue_depth: u32, latencies_ns: []u64) Error!BlockReadResult
```
**Behaviour**
- READ/WRITE: `addr = @intFromPtr(buf.ptr)`, `len`, `off = file offset`.
- `writeAllAt` / `readAt`: one op at a time; resume short transfers by
  advancing both the slice and the offset. `res == 0` means WriteZero for
  writes and EOF for reads. Errors come from `ring.cqeResult`, and the CQE
  must still be consumed.
- `readBlocks`: block i at offset `i*block_size` goes into
  `buf[i*block_size..]` with `user_data = i`. `queue_depth` is clamped to
  `[1, ring.sq.entries]`. Each iteration: queue up to qd, **one**
  `submitAndWait(1)`, reap everything ready. `latencies_ns[i]` is
  submit-to-reap time. A short block gives `error.ShortRead`. On error, stop
  queueing but drain the in-flight reads before returning (the kernel may
  still be writing into `buf`).
- `allocAligned`: `gpa.alignedAlloc(u8, .fromByteUnits(4096), len)`.

**Tests** (`tests/stage05.zig`; temp files are `/tmp/xray-test-<pid>-<name>`)
| test | checks |
|---|---|
| prepRead / prepWrite fill the right fields | all fields on a dirty SQE |
| writeAllAt + readAt round-trip 1 MiB | content verified with plain pread |
| writeAllAt honours the offset | "hello"@0 + "world"@4096 gives size 4101 with a zero hole |
| readAt stops at EOF and reads from an offset | 10000-byte file: 10000, 1000 from offset 9000, 0 past EOF |
| a READ on a bad fd reports EBADF through the CQE | `error.BadFileDescriptor`, CQ empty afterwards |
| readBlocks at queue depth 1 and 8 | 64×4 KiB; data correct; `max_inflight == qd`; latencies in (0, 5 s); qd=1 needs ≥ 64 enters, qd=8 needs < 64 |
| readBlocks: queue depth is clamped to the ring size | qd 64 on a 4-ring gives max_inflight 4 |
| readBlocks reports a short read | 3 blocks + 100 bytes gives `error.ShortRead` |
| allocAligned returns 4096-aligned memory | |
| O_DIRECT: an aligned read bypasses the page cache | **skips** if `openDirect` returns DirectIoUnsupported or reads give EINVAL |
| O_DIRECT: a misaligned buffer gets EINVAL | buffer at +1 byte gives `error.InvalidArgument`; **skips** if the fs silently accepts it |

**Gotchas caught**: not resuming short I/O, ignoring offsets, leaving
error CQEs unconsumed, one enter per op instead of per batch, unaligned
O_DIRECT buffers.

**Environment**: in Docker Desktop's LinuxKit VM, `/tmp` is overlayfs on
ext4, and **O_DIRECT works** (both O_DIRECT tests pass, nothing skips). On
tmpfs < 6.6 they skip with a message.

**Show in the lesson** (`xray readbench` on an 8 MiB file in the container's `/tmp`, Docker Desktop on Apple silicon; exact p50/p99 from sorted latencies; varies run to run):
```
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 59.47ms total, p50 27.9us p99 47.2us
2048 blocks of 4096B, qd 32 (max in flight 32), 121 enters, 5.66ms total, p50 67.0us p99 221.8us
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 246.04ms total, p50 117.3us p99 174.5us (O_DIRECT)
2048 blocks of 4096B, qd 32 (max in flight 32), 75 enters, 11.82ms total, p50 179.0us p99 242.6us (O_DIRECT)
```
The lesson point: deeper queues cut syscalls and total time by about 10×
(page cache) or 20× (O_DIRECT), but each op's latency goes *up*
(queueing). O_DIRECT pays the device cost on every read: the same
mechanism NVMe queues exploit. The VM's virtual disk is not an NVMe drive,
so real hardware numbers differ a lot. All of these numbers vary from run to
run. To create a test file:
`./quest shell`, then `dd if=/dev/urandom of=/data/f bs=1M count=8 && sync`,
then `xray readbench /data/f --qd 32 --direct`. Use `/data` (the ext4 volume
`./quest` mounts) rather than `/tmp` (overlayfs, where every read is punted to
an io-wq worker), and `sync` after `dd` (dirty pages force O_DIRECT reads to
flush first, which punts them too). The same file on `/data` (Debug build;
`-O ReleaseFast` lowers the page-cache numbers further):
```
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 5.67ms total, p50 1.5us p99 9.6us
2048 blocks of 4096B, qd 32 (max in flight 32), 64 enters, 4.28ms total, p50 59.1us p99 112.4us
2048 blocks of 4096B, qd 1 (max in flight 1), 2048 enters, 75.74ms total, p50 38.4us p99 71.6us (O_DIRECT)
2048 blocks of 4096B, qd 32 (max in flight 32), 64 enters, 5.43ms total, p50 74.7us p99 150.3us (O_DIRECT)
```

`readbench` errors (pre-supplied `main.zig`) print one line on stderr and exit
1, with no error trace:
```
xray: O_DIRECT read of /data/f failed with EINVAL: every read's offset and length (--bs 1000) must be a multiple of the device's logical block size (512 B or 4 KiB; --bs 4096 is always safe)
xray: /data/small is 100 bytes, smaller than one 4096-byte block. Make a bigger file, e.g. dd if=/dev/urandom of=/data/f bs=1M count=8 && sync
xray: cannot open /data/nope: NOENT
xray: /tmp/f: this filesystem does not support O_DIRECT (in ./quest shell, use a file under /data)
xray: --bs must be at least 1
xray: --qd needs a value
```
(`--bs 512 --direct` works on Docker Desktop's virtual disk, whose logical
block is 512 B. Unknown arguments print `xray: unexpected argument: X` plus
the usage and exit 2.)

---

## Stage 06: Echo on the ring

**Implement**
```zig
// src/ops.zig
pub fn prepAccept(sqe: *Sqe, listen_fd: linux.fd_t, addr: ?*linux.sockaddr, addrlen: ?*linux.socklen_t, flags: u32, user_data: u64) void
pub fn prepRecv(sqe: *Sqe, fd: linux.fd_t, buf: []u8, flags: u32, user_data: u64) void
pub fn prepSend(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, flags: u32, user_data: u64) void
pub fn prepClose(sqe: *Sqe, fd: linux.fd_t, user_data: u64) void
// src/echo.zig
pub const Op = enum(u8) { accept = 1, recv = 2, send = 3, close = 4, _ };
pub fn encode(op: Op, conn: u32) u64                 // (conn << 8) | op
pub const Decoded = struct { op: Op, conn: u32 };
pub fn decode(user_data: u64) Decoded
pub const Options = struct { max_conns: u32 = 64, buf_size: u32 = 16 * 1024 };
pub const RunLimits = struct { max_connections: ?u64 = null };
pub const Error = sys.Error || Allocator.Error || error{ SubmissionQueueFull, AcceptFailed };
pub fn EchoServer.init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, opts: Options) Error!EchoServer
pub fn EchoServer.deinit(self: *EchoServer) void
pub fn EchoServer.run(self: *EchoServer, limits: RunLimits) Error!void
pub fn EchoServer.handle(self: *EchoServer, cqe: Cqe) Error!void
```
`EchoServer` fields (pre-declared): `gpa, ring, listen_fd, conns: []Conn, bufs: []u8, free_slots: std.ArrayList(u32), accepted, closed, rejected, active, bytes_echoed, short_sends`.
`Conn { fd, state: enum{free, reading, writing, closing}, buf, len, sent }`.

**Behaviour**: SQE field map: ACCEPT `addr` = sockaddr ptr, `off` = **pointer**
to socklen, `rw_flags` = accept4 flags. RECV/SEND `addr`/`len`, `rw_flags` =
MSG flags. CLOSE `fd`. `run` arms one ACCEPT (`SOCK.CLOEXEC`), then loops
`submitAndWait(1)` and drains CQEs (copy the CQE, `cqeSeen`, then `handle`)
until `closed == max_connections`. The state machine is documented on
`handle`. Every SEND carries `MSG.NOSIGNAL`.

**Tests** (`tests/stage06.zig`). The server runs on the test thread, and the
clients are blocking sockets on threads with 5 s timeouts. Every
server-driving test also attaches a **SendChecker observer** that fails if
any published SEND SQE lacks `MSG.NOSIGNAL`.
| test | checks |
|---|---|
| user_data encoding | `encode(.send, 7) == 0x0703`, `encode(.close, 0xFFFF_FFFF) == 0xFF_FFFF_FF04`, round trip |
| prepAccept / prepRecv / prepSend / prepClose fields | incl. ACCEPT `off` is the addrlen *pointer*, null → 0 |
| echo one message | `"hello, ring!"`; accepted 1, closed 1, active 0, bytes_echoed 12 |
| echo 200 messages on one connection | sizes 1..97 |
| 8 concurrent clients | 8 × 50 msgs; accepted 8, closed 8 |
| 256 KiB payload survives short reads and writes | `buf_size = 4096`; exact bytes; bytes_echoed == 262144 |
| clients that leave without a word, or with a reset | EOF and ECONNRESET both lead to CLOSE |
| connection slots are reused | `max_conns = 2`, 6 sequential clients, 0 rejected, 2 free at end |

**Reference note (not tested)**: on `-EMFILE`/`-ENFILE` the pending
connection stays in the listen backlog, so an ACCEPT re-armed right away
fails again at once and the loop spins a core (measured: about 540,000
`io_uring_enter` calls in 300 ms). The reference echo server and proxy
instead arm a 10 ms TIMEOUT (user_data `encode(.accept, 0xFFFF_FFFF)`) and
re-arm ACCEPT when it fires (about 50 enters in 300 ms). The learner contract is
unchanged ("ignore ENFILE/EMFILE"); this is a good lesson aside or stretch goal.

**Gotchas caught**: not re-arming ACCEPT (watchdog timeout hint), leaking
slots, mixing up connections in user_data, a missing MSG_NOSIGNAL, treating
RECV errors differently from EOF. *Not forced by tests:* short SENDs. io_uring
SEND on blocking loopback sockets practically never completes short, so the
lesson should explain why the `sent < len` path is still required (non-blocking
sockets, small SO_SNDBUF, real networks).

---

## Stage 07: The first reverse proxy

**Implement**
```zig
// src/ops.zig
pub fn prepConnect(sqe: *Sqe, fd: linux.fd_t, addr: *const linux.sockaddr, addrlen: linux.socklen_t, user_data: u64) void   // off = addrlen VALUE
pub fn prepShutdown(sqe: *Sqe, fd: linux.fd_t, how: u32, user_data: u64) void                                              // len = how
// src/proxy.zig
pub const Op = enum(u8) { accept = 1, connect, recv_client, send_upstream, recv_upstream, send_client,
                          shutdown_upstream, shutdown_client, close_client, close_upstream, tick, _ };   // values 1..11
pub fn encode(op: Op, session: u32) u64              // (session << 8) | op
pub fn decode(user_data: u64) Decoded                // Decoded = struct { op: Op, session: u32 }
pub const Options = struct { max_sessions: u32 = 64, buf_size: u32 = 16 * 1024 };
pub const RunLimits = struct { max_sessions: ?u64 = null, tick_ns: u64 = 0, on_tick: ?TickFn = null, tick_ctx: ?*anyopaque = null };
pub const TickFn = *const fn (ctx: ?*anyopaque, proxy: *Proxy) void;
pub fn Proxy.init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, upstream: net.Address, opts: Options) Error!Proxy
pub fn Proxy.deinit(self: *Proxy) void
pub fn Proxy.run(self: *Proxy, limits: RunLimits) Error!void
pub fn Proxy.handle(self: *Proxy, cqe: Cqe, limits: RunLimits) Error!void
```
Pre-declared: `Session { client_fd, upstream_fd, state: {free, connecting, streaming, closing}, c2u: Pipe, u2c: Pipe, inflight: u8, closes_pending: u8, close_issued: bool }` with helpers `pipe(dir)`, `src(dir)`, `dst(dir)`. `Pipe { buf, len, sent, state: {receiving, sending, shutting_down, done} }`.
`Proxy` counters: `accepted, completed, active, rejected, upstream_failures, half_closes, bytes_c2u, bytes_u2c, ticks`. The `upstream: linux.sockaddr.in` and `tick_ts` fields are pointed to by SQEs, so a Proxy must not move while running.

**Behaviour** (full detail on `Proxy.handle`): ACCEPT, then create the
upstream socket (`net.socketTcp()`, synchronous), then CONNECT. On success,
RECV on both pipes. Each pipe does RECV → SEND (resuming short sends) → RECV.
EOF (res 0) triggers `SHUTDOWN(SHUT_WR)` of the destination. Both pipes done,
or any error, triggers teardown: state = .closing, synchronous
`shutdown(SHUT_RDWR)` on both fds (wakes pending RECVs), wait until
`inflight == 0`, CLOSE both through the ring, and free the slot when both
CLOSEs complete (`completed += 1`). `run` returns once
`completed == max_sessions`.

**Tests** (`tests/stage07.zig`). The proxy runs on the test thread; the
upstream is `harness.Upstream` (thread per connection: `echo`, `upper`,
`reverse_on_eof`, `flood`). All end-of-test checks (`expectClean`) verify
`completed`, `active == 0`, every session `.free`, all slots back on the free
list, and the SendChecker (`MSG.NOSIGNAL` on every SEND).
| test | checks |
|---|---|
| user_data encoding and CONNECT / SHUTDOWN fields | `encode(.send_client, 5) == 0x0506`; CONNECT `off == @sizeOf(sockaddr.in)` (value, not pointer); SHUTDOWN `len == how` |
| bytes flow client -> upstream -> client | `"hello proxy"` → `"HELLO PROXY"`; bytes_c2u = bytes_u2c = 11 |
| half-close is forwarded in both directions | client sends 100 KiB + SHUT_WR; upstream replies reversed after EOF; half_closes == 2 |
| 1 MiB each way with backpressure | buf_size 8192, echo upstream, concurrent send/recv |
| 4 concurrent sessions | 4 × 20 messages, no cross-talk |
| upstream refuses: the client gets EOF and the session is cleaned up | dead port; client sees EOF/RST; upstream_failures == 1 |
| a client reset mid-stream does not kill the proxy (no SIGPIPE) | flood upstream; client 1 RSTs, client 2 FINs, proxy finishes 2 sessions |

Not forwarding half-close shows up in the half-close test before the 10 s
watchdog, because the client's socket timeout is 5 s. Both client-side
failures now carry a hint:
```
  ✗ half-close is forwarded in both directions
      reply length: expected 102400, got 0
      hint: the upstream replies only after it sees EOF, so a short or empty reply usually means the half-close was not forwarded. When RECV from the client returns 0, do not end the session: SHUTDOWN(SHUT_WR) the upstream fd (half_closes += 1) and keep the upstream -> client pipe running until the upstream's own EOF, then forward that one the same way
```
```
  ✗ half-close is forwarded in both directions
      client: reading the reply failed: Timeout
      hint: the upstream answers only after it sees EOF, and the client gives up after 5 s. When RECV from the client returns 0, do not end the session: SHUTDOWN(SHUT_WR) the upstream fd (half_closes += 1) and keep the upstream -> client pipe running until the upstream's own EOF, then forward that one the same way
      TIMEOUT: still running after 10s.
      half-close hung: when RECV from the client returns 0, SHUTDOWN(SHUT_WR) the upstream (and vice versa); the upstream only answers after it sees EOF
```
(The first comes from tearing the session down on the client's EOF, the
second from never forwarding it.) `harness.Upstream.stop()` shuts its
listener down, which fails the upstream's blocking accept with EINVAL. That
is expected and no longer printed (it used to add
`harness: accept failed: INVAL` under every failing proxy test). A real
upstream accept failure prints `harness: upstream accept failed: <errno>`.

**Gotchas caught**: CONNECT addrlen as a pointer, not propagating
half-close (the hints above, then the watchdog),
freeing a session with ops still in flight, never waking the other pipe's
RECV on teardown, SIGPIPE. The runner also installs a SIGPIPE handler that
prints an explanation instead of the process dying silently.

**Show in the lesson**:
`./quest shell`, then `xray echo --listen :9000 &` and
`xray proxy --listen :8080 --upstream 127.0.0.1:9000 --xray`, then from the
Mac `nc localhost 8080`.

---

## Stage 08: X-Ray vision

**Implement**
```zig
// src/ops.zig
pub fn prepTimeout(sqe: *Sqe, ts: *const linux.kernel_timespec, count: u32, flags: u32, user_data: u64) void  // fd -1, addr=ts, len=1, off=count, rw_flags=flags
// src/xray.zig
pub fn Histogram.bucketOf(v: u64) u7          // 0 → 0, else 64 - @clz(v)
pub fn Histogram.bucketLower(b: u7) u64       // 0 → 0, else 1 << (b-1)
pub fn Histogram.bucketUpper(b: u7) u64       // 0 → 0, 64 → maxInt(u64), else (1 << b) - 1
pub fn Histogram.record(self: *Histogram, v: u64) void
pub fn Histogram.percentile(self: *const Histogram, p: f64) u64
pub fn Histogram.mean(self: *const Histogram) u64
pub fn Histogram.merge(self: *Histogram, other: *const Histogram) void
pub fn Stats.onSubmit(self: *Stats, sqe: *const Sqe, now_ns: u64) void
pub fn Stats.onComplete(self: *Stats, cqe: *const Cqe, now_ns: u64) void
pub fn Stats.histogram(self: *const Stats, op: linux.IORING_OP) *const Histogram
pub fn Stats.observer(self: *Stats) ring.Observer
pub fn sample(ring: *const Ring) RingSample
pub fn renderFrame(w: *std.Io.Writer, stats: *const Stats, s: RingSample, info: FrameInfo) std.Io.Writer.Error!void
// src/proxy.zig: the `tick` op inside run/handle (arm when limits.tick_ns > 0,
// on completion: ticks += 1, call on_tick(tick_ctx, proxy), re-arm)
```
`Histogram { buckets: [65]u64, count, sum, min = maxInt, max }` (bucket b ≥ 1
holds [2^(b-1), 2^b − 1]).
`Stats { gpa, ops: [64]Histogram, pending: AutoHashMapUnmanaged(u64, Pending{op, t0}), inflight, max_inflight, submitted, completed, errors, untracked }`.
`RingSample { sq_pending, sq_entries, cq_ready, cq_entries, cq_overflow_flag, cq_overflow, sq_dropped }`.
`FrameInfo { title = "", uptime_ns = 0, sessions_active = 0, sessions_total = 0, bytes_in = 0, bytes_out = 0 }`.

**Behaviour**
- `percentile(p)`: `rank = clamp(ceil(p/100 * count), 1, count)`. Walk the
  buckets accumulating counts and return `@min(bucketUpper(b), max)` for the
  first bucket where the running total ≥ rank. Empty → 0.
- `onSubmit`: submitted++, inflight++, max_inflight, and
  `pending.put(user_data, {opcode, now})` (opcode ≥ 64 or OOM → untracked++).
  `onComplete`: completed++, `inflight -|= 1`, errors++ if res < 0, then
  `fetchRemove(user_data)` and record `now - t0` in `ops[opcode]`
  (missing → untracked++).
- `sample`: atomic acquire loads only. `sq_pending = tail - head` of the
  **shared** SQ (unflushed SQEs don't count), `cq_ready = cq tail - cq head`.
- `renderFrame` layout. Every line ends with `tui.clear_eol ++ "\n"`:
  ```
  1  tui.home ++ tui.clear ++ tui.bold ++ " X-RAY " ++ tui.reset ++ " {title}  up {fmtDuration(uptime)}"
  2  " SQ " ++ bar(sq_pending, sq_entries, 20) ++ " {p}/{e}   CQ " ++ bar(cq_ready, cq_entries, 20) ++ " {r}/{e}   overflow {yes|no}"
  3  " inflight {d} (max {d})  submitted {d}  completed {d}  errors {d}"
  4  " sessions {active} active / {total} total  bytes {fmtBytes(in)} in / {fmtBytes(out)} out"
  5  ""
  6  tui.bold ++ " {s:<14}{s:>10}{s:>10}{s:>10}{s:>10}" (op count p50 p99 max) ++ tui.reset
  7+ " {s:<14}{d:>10}{s:>10}{s:>10}{s:>10}" per opcode with count > 0, opcode order:
     name (std.enums.tagName or "OP_<n>"), count, fmtDuration(p50), fmtDuration(p99), fmtDuration(max)
  ```
  "overflow yes" when `cq_overflow_flag or cq_overflow > 0`. No flush.

**Tests** (`tests/stage08.zig`)
| test | checks |
|---|---|
| bucketOf / bucketLower / bucketUpper | 0→0, 1→1, 3→2, 1000→10, 1024→11, 1e6→20, max→64; upper(64) = maxInt |
| record tracks count, sum, min, max, mean | {10,20,30,0,40}: mean 20 |
| percentiles are bucket upper bounds, clamped to max | 1000×1000ns + 10×1ms: p50 = p99 = **1023**, p99.9 = p100 = **1000000**, p0 = 1023, empty = 0 |
| merge adds two histograms | |
| prepTimeout fields, and a TIMEOUT fires with -ETIME | 10 ms timeout: res == -62 (ETIME), elapsed ≥ 9 ms |
| Stats observes every NOP (cqeSeen and copyCqes) | inflight 10 → 0, NOP count 15 across both reap paths, pending empty |
| Stats: errors and unknown completions | errors++, latency 500 for t0 = 1000 / now = 1500, untracked++, no underflow |
| sample reads ring occupancy without syscalls | 3 unflushed → 0; flushed → 3; submitted → cq_ready 3; enter_calls unchanged |
| sample sees a CQ overflow | flag visible; drain gives 12 |
| renderFrame draws the documented layout | exact pieces below |
| renderFrame shows an overflow | `] 8/8   overflow yes` |
| a proxied session, seen through the X-ray | real proxy + Stats: CONNECT 1, RECV ≥ 2, SEND ≥ 2, SHUTDOWN 2, CLOSE 2, inflight 1 (the re-armed ACCEPT), untracked 0, max_inflight ≥ 3; the frame contains ` CONNECT `, ` SHUTDOWN ` |
| the tick TIMEOUT fires while the proxy is idle | tick 20 ms, client idles 200 ms: ticks ≥ 4 and `on_tick` calls == ticks |

Exact strings the renderFrame test expects (stats: NOP 1000×800 ns; RECV
4×50 µs + 1×2 ms; inflight 5, max 9, submitted 1010, completed 1005,
errors 1; sample 3/64, 1/128; info title "test", uptime 1.5 s, sessions 2/17,
bytes 1536 in / 512 out):
```
" X-RAY \x1b[0m test  up 1.50s\x1b[K\n"
"] 3/64   CQ ["
"] 1/128   overflow no\x1b[K\n"
" inflight 5 (max 9)  submitted 1010  completed 1005  errors 1\x1b[K\n"
" sessions 2 active / 17 total  bytes 1.5KiB in / 512B out\x1b[K\n"
"\x1b[1m op                 count       p50       p99       max\x1b[0m\x1b[K\n"
" NOP                 1000     800ns     800ns     800ns\x1b[K\n"
" RECV                   5    65.5us    2.00ms    2.00ms\x1b[K\n"
```
The frame has 8 lines, no ACCEPT row, and NOP comes before RECV.

**Gotchas caught**: `1 << 64` overflow, percentile rank off-by-one, not
clamping to max, copyCqes skipping the observer, inflight underflow,
`sample` reading local counters instead of shared ones, missing `clear_eol`,
not re-arming the TIMEOUT.

**Show in the lesson** (`xray proxy --xray`, one frame, abridged; real output has colors):
```
 X-RAY  0.0.0.0:8080 -> 127.0.0.1:9000  up 252.58ms
 SQ [····················] 0/256   CQ [····················] 0/512   overflow no
 inflight 1 (max 2)  submitted 2  completed 1  errors 1
 sessions 0 active / 0 total  bytes 0B in / 0B out

 op                 count       p50       p99       max
 TIMEOUT                1  252.43ms  252.43ms  252.43ms
```
(TIMEOUT completions are counted in `errors` because res = -ETIME. That
makes a good "read your own numbers" discussion point.)

---

## Environment notes (for lesson authors)

- Verified on Docker Desktop 24.0.7, LinuxKit kernel 6.5.11 (aarch64),
  image `alpine:3.20`, with `--security-opt seccomp=unconfined`. On this
  Docker version the default seccomp profile also allows io_uring, but newer
  Docker releases block it (`./quest doctor` reports which applies).
  `./quest` always passes `seccomp=unconfined`.
- Test binaries are static `aarch64-linux-musl` (or `x86_64-linux-musl` on
  Intel hosts) Debug builds. The container needs nothing but `timeout`
  (busybox). Every container runs with `--init` (docker-init as PID 1), so
  `timeout` and Ctrl-C can actually stop the program.
- Docker Desktop's VM has no container memory limit by default (here 8 GB and
  8 CPUs for the whole VM). A full `./quest test 08` of the reference takes about
  4 s of test time, far below the 120 s per-stage timeout.
- `./quest run` / `./quest shell` mount the named volume `proxy-quest-data` at
  `/data`: ext4 (`/dev/vda1`), O_DIRECT-capable, persistent. The test binaries
  don't use it (stage 05 tests use `/tmp`).
- Kernel features used: SINGLE_MMAP, NODROP, FAST_POLL, EXT_ARG (checked in
  stage 01). Ops used: NOP, READ, WRITE, ACCEPT, RECV, SEND, CLOSE,
  CONNECT, SHUTDOWN (5.11), TIMEOUT. Deliberately not used in Project 1:
  SQPOLL, IOPOLL, registered buffers/files, multishot, buffer rings,
  SEND_ZC, ASYNC_CANCEL, LINK_TIMEOUT, SOCKET op (those are Projects 2–5).
- O_DIRECT works on the container's `/tmp` (overlayfs on ext4) under
  Docker Desktop. Its tests skip gracefully on filesystems without it.
