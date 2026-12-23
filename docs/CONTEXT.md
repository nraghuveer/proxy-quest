# Proxy Quest: project context

This file describes how the course was designed and built, so a future session
(human or AI) can pick up where things stand. The plan is in
[CURRICULUM.md](../CURRICULUM.md). The future projects are in
[ROADMAP.md](ROADMAP.md).

## Why this exists

Raghuveer wanted to build a **fun network reverse proxy in Zig** in order to learn:

1. Zig itself. He knew Zig 0.14-era basics but not the new 0.15/0.16 I/O.
2. io_uring internals: rings, memory ordering, the syscalls.
3. How io_uring is used with modern NVMe: O_DIRECT, IOPOLL, passthrough.

Five project ideas were proposed. He picked the order **X-Ray → Gremlin → Black
Box → Hoarder → No-FS CDN**, so the raw ring comes first and the raw NVMe comes last.

## Format decisions

- **Codecrafters-style and guided.** The learner writes all the meaningful
  code. The repo ships stubs (`@panic("TODO(stage N) …")`) and checkpoint tests.
  `./quest test NN` runs that stage plus every earlier stage as regression tests.
- **Each lesson has:** concept → goal → your task → tiered hints (nudge /
  approach / near-solution, collapsed) → checkpoint → stretch goal → further reading.
- **Lessons are HTML** in a Claude-style design: ivory `#FAF9F5`, clay `#D97757`,
  serif headings, warm dark mode, and a light/dark toggle saved in localStorage.
- **Content pipeline:** *Opus writes the lesson content* in markdown
  (`lessons/_content/**.md`), then *Haiku converts it to HTML* using an approved
  page as the pattern (`01-xray/00-zig-catchup.html`, `primers/p1-interfaces.html`)
  and the markup contract in `lessons/_template.html`.
- **Content agents ground lessons in reality.** They read the real stubs and tests,
  and they capture real terminal output from the reference solution running in Docker.
- **Zig Primers** (P1–P8) are standalone deep-dives on Zig topics. Each one is
  linked from the stage where its concept first matters.

## Repository layout

| Path | What |
|------|------|
| `CURRICULUM.md` | The 5 projects, the ground rules, the stage table, the primer table |
| `docs/ROADMAP.md` | Detailed plans for projects 2–5 (not built yet) |
| `quest` | Bash runner: `test NN`, `run [-O MODE] -- args`, `shell`, `doctor` |
| `projects/01-xray/` | The learner workspace: stubs in `src/`, tests in `tests/`, `STAGES.md` API contract |
| `.reference/01-xray/` | **Spoiler** full solution. It passes all 9 stages (95 tests) |
| `lessons/` | HTML lessons, `assets/` (style.css, lesson.js), `_content/` markdown sources, `primers/` |
| `lessons/_content/primers/examples/` | Verified runnable Zig examples used in the primers |
| `tools/` | Small helpers (`probe.zig`) |

The pre-supplied plumbing in `projects/01-xray/src` (`net.zig`, `tui.zig`,
`main.zig` CLI, `root.zig`) isn't a learning target. The learner fills in
`catchup`, `sys`, `ring`, `ops`, `fileio`, `echo`, `proxy` and `xray`.

## Environment and gotchas (learned the hard way)

- The host is macOS arm64. Code cross-compiles to `aarch64-linux-musl`, and tests
  run in Docker with:
  - `--security-opt seccomp=unconfined`: newer Docker seccomp profiles block io_uring.
  - `--init`: without it, PID 1 ignores SIGTERM and test timeouts never fire.
  - A named ext4 volume `proxy-quest-data` at `/data` for the O_DIRECT tests
    (overlayfs doesn't support O_DIRECT well).
- Binaries are copied to `.quest-cache/bin/<checksum>/`, because Docker Desktop's
  file sharing could otherwise serve a stale binary.
- `quest` gives a stage-aware exit-code hint. For example, 139 in stage 00 is
  usually an "Invalid free" from returning `list.items` instead of `toOwnedSlice`.
- Zig 0.16 facts the course relies on:
  - Juicy main `pub fn main(init: std.process.Init)`.
  - `std.Io.Writer` with an explicit buffer + `flush()`.
  - Unmanaged `ArrayList` (`.empty`, allocator passed per call).
  - `DebugAllocator` (formerly GPA).
  - `alignedAlloc(.fromByteUnits(4096))`.
  - `@Type` was replaced by `@Int`/`@Struct`, and `@fence` was removed.
  - Only `Io.Threaded` is a fully working `std.Io` backend. `Io.Evented`/Uring is experimental.
- Known and accepted wrinkles:
  - Stage 03's `submitAndWait` uses `cqOverflowFlag` (formally a stage 04 stub). The
    lesson tells the learner to implement that one-liner in stage 03.
  - `xray nop` needs `copyCqes` from stage 04.

## Progress log

| Date | Milestone |
|------|-----------|
| 2026-11-28 | Scaffold, harness, all 9 X-Ray lessons and 8 primers generated and verified |
| 2026-11-29 | Stage 00 done (9/9). Light/dark theme toggle added |
| 2026-11-29 | Stage 01 done (12/12). Stage 02 in progress |

## Working agreement

- When a stage is finished: run `./quest test NN`, review the code, then commit
  `Stage NN: <title>` (the learner's own work, so no AI co-author line).
- Commit only the finished stage's code. Work in progress on the next stage stays
  uncommitted unless it's explicitly pushed as a WIP snapshot.
- Don't write the learner's solutions into `projects/*/src` unless asked.
