# Proxy Quest: roadmap for projects 2–5

Project 1 (X-Ray) is fully built. This document is the plan for the rest: what
each project teaches, a draft stage list, and the hardware each one needs. Each
project is built the same way as X-Ray:
- a learner workspace in `projects/NN-name/` (stubs + tests + `STAGES.md`)
- a spoiler solution in `.reference/NN-name/`
- markdown lessons written by Opus in `lessons/_content/NN-name/`
- HTML pages converted by Haiku in `lessons/NN-name/`
- new Zig primers where a concept first appears

Every project **builds on the learner's own X-Ray ring**, not on
`std.os.linux.IoUring`. Each project extends the ring with the features it needs.

Stage lists are drafts. Refine them when generating each project.

---

## Project 2: Gremlin (chaos proxy)

A proxy that misbehaves on purpose. Example config:
`route /api -> gremlin(latency=200ms±50, drop=0.01, bw=56kbps)`.

**Teaches:** `IORING_OP_TIMEOUT` (relative/absolute, count-based), `IOSQE_IO_LINK`,
`IORING_OP_LINK_TIMEOUT`, `IORING_OP_ASYNC_CANCEL`, cancellation races (the
"CQE for a request you think is dead" problem), `-ECANCELED`/`-ETIME`/`-EALREADY`,
and timer wheels vs per-op timeouts.

| Stage | Title | Builds |
|-------|-------|--------|
| 00 | Time on the ring | TIMEOUT op, `__kernel_timespec`, timeout CQE semantics |
| 01 | Linked chains | IOSQE_IO_LINK / HARDLINK; chain failure propagation |
| 02 | Deadlines | LINK_TIMEOUT on connect/recv; idle-connection reaping |
| 03 | Cancel culture | ASYNC_CANCEL by user_data / fd / ANY; races and generation counters |
| 04 | Latency injection | delay queue: hold bytes, release on timer; jitter distributions |
| 05 | Packet loss & resets | drop / RST (SO_LINGER 0) / half-open; deterministic seeded RNG |
| 06 | Modem mode | token-bucket bandwidth shaping on the ring (56 kbps streaming) |
| 07 | Config & routes | tiny config parser (comptime-validated), per-route gremlins |
| 08 | Chaos report | per-route stats, "did your app survive?" scorecard |

**Possible primers:** P9 State machines & tagged unions at scale. P10 Testing
time: fake clocks, deterministic simulation.

**Hardware:** works in Docker on macOS.

---

## Project 3: Black Box (record & replay)

Each request/response pair goes into an append-only log on NVMe.
`blackbox replay --speed=10x` fires the recorded traffic back at a staging server.

**Teaches:** multishot ACCEPT/RECV, provided buffer rings
(`IORING_REGISTER_PBUF_RING`, buffer groups, `IORING_CQE_F_BUFFER`,
`IORING_CQE_F_MORE`), batched WRITE/WRITEV, linked FSYNC/`sync_file_range`,
group commit, on-disk log format design (framing, checksums, crash recovery),
and sequential write throughput vs batch size vs fsync cost.

| Stage | Title | Builds |
|-------|-------|--------|
| 00 | Multishot accept | one SQE, many CQEs; re-arming when MORE is clear |
| 01 | Buffer rings | register a PBUF ring; recv without pre-assigned buffers; recycle |
| 02 | Multishot recv | combine the two; handle ENOBUFS |
| 03 | Log format | record framing, CRC32C, segment files; a comptime-checked header struct |
| 04 | Writing the tape | batched writev to the log; linked fsync; group commit |
| 05 | Durability lab | measure fsync / fdatasync / O_DSYNC / no-sync; crash and recover |
| 06 | Index & seek | sparse index, find "that Tuesday" by timestamp |
| 07 | Replay | re-time recorded traffic at N× speed against an upstream |
| 08 | Diff mode | compare replayed responses with the recorded ones; report regressions |

**Possible primers:** P11 Binary formats & endianness. P12 Crash consistency.

**Hardware:** Docker is enough for correctness. Real throughput numbers need
Linux + NVMe.

---

## Project 4: Hoarder (O_DIRECT NVMe cache)

A caching reverse proxy that stores upstream responses directly on NVMe with
`O_DIRECT`, so the page cache isn't involved.

**Teaches:** registered buffers (`READ_FIXED`/`WRITE_FIXED`), fixed files /
direct descriptors, linked "read from disk → send to socket" chains,
`IORING_OP_SEND_ZC` and its notification CQEs, `IORING_SETUP_IOPOLL` (polled
completions), slab/extent allocation on disk, cache eviction (LRU / CLOCK /
S3-FIFO), and page cache vs O_DIRECT vs IOPOLL benchmarks.

| Stage | Title | Builds |
|-------|-------|--------|
| 00 | Registered buffers | one big aligned arena registered with the ring; READ/WRITE_FIXED |
| 01 | Fixed files | register files/sockets; direct descriptors from accept |
| 02 | Disk allocator | extent allocator over a raw file; free lists; alignment |
| 03 | Cache index | in-memory hash index key → extent; HTTP/1.1 cache keys (minimal parsing) |
| 04 | Fill path | upstream response → aligned buffer → O_DIRECT write |
| 05 | Hit path | linked disk read → socket send chain |
| 06 | Zero-copy send | SEND_ZC; buffer lifetime until the notification CQE |
| 07 | Eviction | S3-FIFO or CLOCK; admission policy |
| 08 | IOPOLL & stats | polled ring for disk; `/hoarder/stats`; benchmark vs page cache |

**Possible primers:** P13 Lifetimes without a borrow checker (buffer
ownership across async ops). P14 Hashing & hash maps in Zig.

**Hardware:** IOPOLL needs a real NVMe device with poll queues
(`nvme.poll_queues=N`). Docker on macOS can do everything except stage 08's numbers.

---

## Project 5: No-FS CDN (NVMe passthrough)

Static assets are written to a raw NVMe namespace in a tiny custom on-disk
format and served with NVMe commands sent through io_uring. There's no
filesystem.

**Teaches:** `IORING_OP_URING_CMD`, `IORING_SETUP_SQE128` / `CQE32`,
`struct nvme_uring_cmd` (opcode, nsid, cdw10–15, data addr/len), NVMe
fundamentals (namespaces, LBA formats, Identify, Read/Write commands, queue
pairs), `/dev/ngXnY` char devices, `IORING_SETUP_SQPOLL` (no syscalls on the
hot path), and benchmarking against fio (`ioengine=io_uring_cmd`).

| Stage | Title | Builds |
|-------|-------|--------|
| 00 | Big entries | SQE128/CQE32 ring setup; layout changes in your X-Ray ring |
| 01 | Identify | NVMe Identify Controller/Namespace via passthrough; parse LBA format |
| 02 | Raw read/write | build NVMe Read/Write commands by hand; LBA math |
| 03 | On-disk format | superblock + hash table path → LBA range; versioning |
| 04 | Packer | `nofs pack ./site` writes assets to the namespace |
| 05 | Serving | HTTP GET → hash lookup → passthrough read → send |
| 06 | SQPOLL | kernel-side submission thread; wakeups; CPU pinning |
| 07 | Queue depth lab | QD vs latency vs throughput; compare with fio |
| 08 | Victory lap | "my CDN doesn't use a filesystem": benchmark charts |

**Possible primers:** P15 extern structs for hardware ABIs. P16 Measuring
honestly: percentiles, coordinated omission.

**Hardware:** needs **real Linux + a real NVMe** exposing `/dev/ng*` (bare metal,
or a cloud instance with local NVMe such as AWS i4i/i7ie or GCP local SSD). Use
a spare namespace or a spare disk, because stage 04 overwrites raw LBAs.

---

## Endgame

The five projects can merge into one proxy with pluggable modes:
`xray` (observe), `gremlin` (chaos), `blackbox` (record/replay), `hoarder`
(cache) and `nofs` (raw NVMe origin).
