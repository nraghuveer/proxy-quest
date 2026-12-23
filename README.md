# Proxy Quest

A codecrafters-style path to **Zig 0.16**, **io_uring internals** and
**io_uring + modern NVMe**. You build a reverse proxy across five projects,
stage by stage, with checkpoint tests at every step.

| # | Project | Theme |
|---|---------|-------|
| 1 | **X-Ray** | io_uring from raw syscalls, a first TCP reverse proxy, a live ring visualizer |
| 2 | Gremlin | Chaos proxy: timeouts, linked timeouts, cancellation |
| 3 | Black Box | Record & replay traffic to NVMe |
| 4 | Hoarder | O_DIRECT NVMe cache, registered buffers, fixed files, SEND_ZC, IOPOLL |
| 5 | No-FS CDN | Raw NVMe via URING_CMD passthrough |

See [CURRICULUM.md](CURRICULUM.md) for the full plan, [docs/ROADMAP.md](docs/ROADMAP.md)
for projects 2–5, and [docs/CONTEXT.md](docs/CONTEXT.md) for the design decisions
and where things stand.

## Lessons

Open **[lessons/index.html](lessons/index.html)** in a browser. Each lesson
covers a concept, your task, tiered hints, and the `./quest test NN`
checkpoint for that stage.

## Setup

You need **Zig 0.16.0** and, on macOS, **Docker Desktop**. io_uring is a
Linux API, so on a Mac your code is cross-compiled to `aarch64-linux-musl`
and the tests run in a tiny Alpine container
(`--security-opt seccomp=unconfined`, because Docker's seccomp profile can
block io_uring). On a Linux machine everything runs natively.

```sh
./quest doctor      # checks zig, docker, io_uring and O_DIRECT support
./quest test 00     # run stage 00 (Zig 0.16 catch-up)
```

## The loop

Your workspace for Project 1 is [`projects/01-xray/`](projects/01-xray/).
Every function you implement is a stub that panics with
`TODO(stage NN): ...`. Implement the stage's functions, then run:

```sh
./quest test 03     # runs stages 00, 01, 02, 03 in order; stops at the first failure
```

```
Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✗ stage 03 — First light: NOP
```

Other commands:

```sh
./quest run -- params 8                  # run the xray CLI (in Docker on macOS)
./quest run -- nop --count 100000 --batch 32
./quest run -O ReleaseFast -- nop --count 100000 --batch 32   # optimized build for benchmarks
./quest shell                            # shell in the container, xray on $PATH, ports 8080/9000 published
                                         #   xray echo --listen :9000 &
                                         #   xray proxy --listen :8080 --upstream 127.0.0.1:9000 --xray
./quest shell -O ReleaseFast             # same, with an optimized xray
```

`run` and `shell` build `xray` in Debug unless you pass `-O MODE` (or set
`QUEST_OPTIMIZE`): `Debug`, `ReleaseSafe`, `ReleaseFast` or `ReleaseSmall`.
Debug overhead dominates per-op benchmark numbers, so use `-O ReleaseFast`
for those. Tests always build in Debug.

In Docker, `run` and `shell` also mount a named volume (`proxy-quest-data`,
override with `QUEST_VOLUME`) at **`/data`**. It is a plain ext4 directory on
the VM's disk, not the container's overlayfs, so O_DIRECT works there and
`readbench` measures the storage instead of io-wq worker threads. It also
keeps its files between runs:

```sh
./quest shell
/work # dd if=/dev/urandom of=/data/f bs=1M count=8 && sync
/work # xray readbench /data/f --qd 32 --direct
```

`projects/01-xray/STAGES.md` lists every function, signature and test per
stage.

## Spoilers

`.reference/01-xray/` is a complete solution that passes every stage. Don't
peek unless you're stuck. To verify the harness itself:

```sh
QUEST_DIR=.reference/01-xray ./quest test 08
```
