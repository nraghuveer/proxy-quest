# Proxy Quest — Curriculum

A codecrafters-style, guided path to learning **Zig 0.16**, **io_uring internals**, and
**io_uring + modern NVMe**, by building a fun reverse proxy in 5 projects.

| # | Project | Theme |
|---|---------|-------|
| 1 | **X-Ray** | Build io_uring from raw syscalls; first TCP reverse proxy; live ring visualizer |
| 2 | Gremlin | Chaos proxy: timeouts, linked timeouts, cancellation |
| 3 | Black Box | Record & replay traffic to NVMe: multishot, buffer rings, linked fsync |
| 4 | Hoarder | O_DIRECT NVMe cache, registered buffers, fixed files, SEND_ZC, IOPOLL |
| 5 | No-FS CDN | Raw NVMe namespace via URING_CMD passthrough, SQE128/CQE32, SQPOLL |

## Ground rules (all projects)

- Toolchain: **Zig 0.16.0** (learner knew Zig ~0.14; teach the deltas: `std.process.Init`
  "juicy main", `std.Io` interface, new `std.Io.Writer`/`Reader` with explicit buffers +
  `flush()`, unmanaged `std.ArrayList` (`.empty`, pass allocator per call), `root_module`
  in build.zig).
- Host is macOS (arm64). Code is cross-compiled to `aarch64-linux-musl` and tests run in
  Docker (`--security-opt seccomp=unconfined`, since Docker's default seccomp blocks
  io_uring). On a real Linux box tests run natively.
- Learner writes the code. Repo ships **stubs** (`@panic("TODO stage N")` or
  `return error.Unimplemented`) + **checkpoint tests**. `./quest test <stage>` runs that
  stage's tests plus all earlier ones (regression), codecrafters-style.
- Project 1 deliberately does NOT use `std.os.linux.IoUring` (we build our own).
  Raw syscall numbers/struct layouts from `std.os.linux` (`io_uring_setup`,
  `io_uring_enter`, `io_uring_params`, `io_uring_sqe`, `io_uring_cqe`, `IORING_OFF_*`)
  ARE allowed: we re-implement the ring logic, not the ABI definitions.

## Project 1 — X-Ray: stages

| Stage | Title | Learner builds | Key concepts |
|-------|-------|----------------|--------------|
| 00 | Zig 0.16 catch-up | tiny CLI using juicy main + Io writer | std.process.Init, std.Io, Writer/flush, unmanaged ArrayList, build.zig root_module, cross-compiling, Docker runner |
| 01 | Hello, ring fd | `io_uring_setup` by hand; read back params | syscall return convention (-errno in usize), io_uring_params, features flags, power-of-2 sizing, cq_entries = 2×sq |
| 02 | Mapping the rings | mmap SQ ring, CQ ring, SQE array; resolve head/tail/mask/array pointers | shared memory layout, sq_off/cq_off offsets, IORING_FEAT_SINGLE_MMAP, the SQ indirection array, munmap/cleanup |
| 03 | First light: NOP | get SQE, prep NOP, publish tail, io_uring_enter, reap CQE | memory ordering (release on SQ tail, acquire on CQ tail), user_data round-trip, why head/tail are free-running u32 |
| 04 | Batching & pressure | submit N, wait for min_complete, handle SQ full / CQ overflow | io_uring_enter(to_submit, min_complete, GETEVENTS), batching = fewer syscalls, IORING_FEAT_NODROP, CQ overflow flag, counting syscalls |
| 05 | Real I/O: files & NVMe | READ/WRITE ops; O_DIRECT aligned read; per-op latency | IORING_OP_READ/WRITE, offsets, O_DIRECT alignment (4K, aligned buffers), page cache vs direct, queue depth vs latency (intro to NVMe queues) |
| 06 | Echo on the ring | TCP echo server: ACCEPT, RECV, SEND as a state machine | encoding connection state in user_data, short reads/writes, connection lifecycle, CLOSE op |
| 07 | The first reverse proxy | client ⇄ upstream forwarding: CONNECT + bidirectional pumping | two fds per session, half-close, backpressure, error paths; it's a real proxy now |
| 08 | X-Ray vision | instrument the ring: per-opcode latency histograms, in-flight count, SQ/CQ occupancy; live TUI | log-bucket histograms, sampling ring state without syscalls, ANSI TUI rendering, reading your own numbers |

Each lesson: **concept** → **goal** → **your task** (files/functions to implement) →
**tiered hints** (nudge / approach / near-solution, collapsed) → **checkpoint**
(`./quest test NN`) → **stretch goal** → **further reading** (man pages, kernel source).

## Zig Primers (side track)

Standalone deep-dives, linked from the stage where each concept first matters.
Pages: `lessons/primers/pN-*.html`.

| # | Primer | First used |
|---|--------|-----------|
| P1 | Interfaces: tagged unions, anytype, vtables, @fieldParentPtr, std.Io.Writer design | 00 |
| P2 | Errors in depth: error sets, errdefer, traces, -errno mapping, diagnostics | 01 |
| P3 | Pointers & memory layout: pointer kinds, alignment, extern/packed, @ptrCast | 02 |
| P4 | Atomics & the memory model: orderings, SPSC ring, TSO vs arm64 | 03 |
| P5 | comptime & generics: type functions, reflection, inline for | 04 |
| P6 | Allocators in depth: vtable, arena, FBA, aligned alloc for O_DIRECT | 05 |
| P7 | Async I/O in 0.16: std.Io, async/await/Future, backends (Threaded, Uring…) | 06–07 |
| P8 | Packed structs & bit tricks: user_data encoding, @bitCast, @clz buckets | 06 |
