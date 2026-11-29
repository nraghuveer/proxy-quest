---
id: 01-xray/07
title: "The first reverse proxy"
slug: 07-first-reverse-proxy
project: "X-Ray"
stage: 7
estimated_time: "2.5–3.5 h"
chips:
  - CONNECT + SHUTDOWN ops
  - two fds, two pipes
  - half-close (FIN vs close)
  - backpressure by construction
  - teardown with ops in flight
  - ECONNRESET / EPIPE / MSG_NOSIGNAL
---

# Stage 07: The first reverse proxy

In stage 06 the ring talked to *one* peer per connection: whatever came in went straight
back out. That was a conversation with a mirror. Now we put the ring in the middle of a
real conversation between two strangers, a **client** and an **upstream**, and pass bytes
between them in both directions at once, without losing a byte, without blocking, and
without dropping the polite "I'm done talking" signal that TCP peers send each other.

When this stage passes, `xray proxy` is a working TCP reverse proxy. It's small, it's
honest, and it runs entirely on the ring you built from raw syscalls. Put `curl` in front
of it and it works.

Most of the stage is about *ending* connections. Moving bytes is the easy part.
Ending a session properly while the kernel still holds pointers into your buffers is
what separates a toy proxy from a working one.

---

## Concept

### From echo to proxy: one session, two sockets, two pipes

An echo connection had one fd and one buffer. A proxy **session** has two fds and two
independent one-way **pipes**:

```diagram
                          ┌──────────────────── Session (slot i) ─────────────────────┐
                          │                                                           │
   ┌────────┐  client_fd  │   recv_client     ┌──────────────┐    send_upstream        │  upstream_fd  ┌──────────┐
   │ client │─────────────┼──────────────────▶│  c2u.buf     │────────────────────────┼──────────────▶│ upstream │
   │        │             │                   │  len / sent  │                        │               │          │
   │        │◀────────────┼───────────────────│  u2c.buf     │◀───────────────────────┼───────────────│          │
   └────────┘             │   send_client     └──────────────┘    recv_upstream        │               └──────────┘
                          │                                                           │
                          │  state: free | connecting | streaming | closing           │
                          │  inflight: ops queued for this session (excl. CLOSEs)     │
                          │  closes_pending: 0..2      close_issued: bool             │
                          └───────────────────────────────────────────────────────────┘
```

The pre-supplied helpers on `Session` turn a direction into the right pieces, so your
state machine can be written once and run in both directions:

| `dir`  | `s.pipe(dir)` | `s.src(dir)` (RECV from) | `s.dst(dir)` (SEND to) |
|--------|---------------|--------------------------|------------------------|
| `.c2u` | `&s.c2u`      | `client_fd`              | `upstream_fd`          |
| `.u2c` | `&s.u2c`      | `upstream_fd`            | `client_fd`            |

Every completion has to say *which* session and *which* step it belongs to. We reuse the
stage 06 trick and pack both into the 64-bit `user_data`:

```diagram
 user_data (u64)
 ┌───────────────────────────┬──────────────────────────────────────┬──────────┐
 │ 63 ............... 40     │ 39 ...........................  8    │ 7 ..... 0│
 │ unused (0)                │ session index (u32)                  │ Op (u8)  │
 └───────────────────────────┴──────────────────────────────────────┴──────────┘
  encode(.send_client, 5) = (5 << 8) | 6 = 0x0506
```

There are 11 ops: `accept=1, connect, recv_client, send_upstream, recv_upstream,
send_client, shutdown_upstream, shutdown_client, close_client, close_upstream, tick`
(`tick` is stage 08's). Splitting `recv` into `recv_client` and `recv_upstream`, and so
on, means the op alone tells you the direction. You never need to compare fds.

The memory layout is boring on purpose. `Proxy.init` allocates everything up front, and
nothing in the hot path allocates:

```diagram
 sessions: []Session   (max_sessions entries)
 bufs:     []u8        (max_sessions * 2 * buf_size bytes, one allocation)

  bufs ┌──────────┬──────────┬──────────┬──────────┬─────┬──────────┬──────────┐
       │ s0.c2u   │ s0.u2c   │ s1.c2u   │ s1.u2c   │ ... │ sN.c2u   │ sN.u2c   │
       └──────────┴──────────┴──────────┴──────────┴─────┴──────────┴──────────┘
        [(2i)*bs ..][0..bs]   [(2i+1)*bs ..][0..bs]

 free_slots: ArrayList(u32) = [N-1, ..., 2, 1, 0]   ← pop() hands out slot 0 first
```

### The lifecycle of a session

```diagram
                    ACCEPT cqe (res = client fd)
                    pop free slot, socketTcp() for the upstream (plain syscall)
                               │
                               ▼
   ┌──────┐   CONNECT     ┌────────────┐  CONNECT res ≥ 0   ┌───────────┐
   │ free │──────────────▶│ connecting │───────────────────▶│ streaming │
   └──────┘   queued      └────────────┘  RECV on both      └───────────┘
      ▲                         │          pipes                 │
      │                         │ CONNECT res < 0                │ any error, or
      │                         │ (upstream_failures += 1)       │ both pipes .done
      │                         ▼                                ▼
      │                    ┌─────────────────────────────────────────┐
      │                    │ closing                                 │
      │                    │  1. shutdown(SHUT_RDWR) both fds (sync) │
      │                    │  2. wait for inflight == 0              │
      │                    │  3. CLOSE both through the ring         │
      │                    └─────────────────────────────────────────┘
      │                                         │
      └──────── both CLOSE cqes in (closes_pending == 0): completed += 1
```

Why create the upstream socket with a plain `socket(2)` call (`net.socketTcp()`)?
Project 1 doesn't use `IORING_OP_SOCKET` (5.19+), and `socket(2)` never blocks anyway.
It allocates an fd and a struct and returns. The slow part of reaching a server is the
TCP handshake, and that does go on the ring as **CONNECT**.

### CONNECT: same SQE field, different meaning

Here's the stage 06 cheat-sheet row next to the new one:

| op       | `fd`      | `addr`         | `len` | `off`                         |
|----------|-----------|----------------|-------|-------------------------------|
| ACCEPT   | listen fd | `*sockaddr`/0  | 0     | **pointer** to a `socklen_t`  |
| CONNECT  | socket    | `*sockaddr`    | 0     | the **length itself** (value) |
| SHUTDOWN | socket    | 0              | `how` | 0                             |

In the kernel, both ops read that 64-bit slot as `sqe->addr2` (Zig's `io_uring_sqe` calls
the union member `off`). `io_accept_prep` in `io_uring/net.c` does
`u64_to_user_ptr(READ_ONCE(sqe->addr2))`, because accept has to *write* the peer
address length back. `io_connect_prep` does `conn->addr_len = READ_ONCE(sqe->addr2)`,
because connect only needs to read it. It's the same bits with a different contract. If
you put a pointer there for CONNECT, the kernel truncates the pointer into an `int`
length, which is garbage, and `move_addr_to_kernel` rejects anything outside
`0..sizeof(struct sockaddr_storage)` with `-EINVAL`.

> [!INSIGHT]
> **Under the hood: CONNECT on a *blocking* socket doesn't block you.** `net.socketTcp()`
> makes an ordinary blocking socket, yet your event loop never stalls. When io_uring
> issues the request inline it forces non-blocking mode (`O_NONBLOCK` for that attempt).
> `__sys_connect_file` sends the SYN and comes back with `-EINPROGRESS`. io_uring then
> arms an internal poll on the socket. That's the `IORING_FEAT_FAST_POLL` bit you checked
> in stage 01. When the SYN-ACK arrives and the socket turns writable, the wake-up
> re-issues the request and it completes. RECV and SEND work the same way: try once
> without blocking, and on `EAGAIN` park on the socket's wait queue instead of
> occupying a thread. Keep this "parked on a wait queue" picture in mind. It matters a
> lot at teardown time.

### The pump: one op in flight per direction

Each pipe runs the same little loop:

```diagram
             ┌──────────────────────────────────────────────────────────┐
             │                                                          │
             ▼                                                          │
      ┌─────────────┐  RECV res > 0         ┌───────────┐  sent == len  │
 ────▶│  receiving  │──────────────────────▶│  sending  │───────────────┘
      │ RECV(src)   │  len = res, sent = 0  │ SEND(dst, │  bytes_* += len
      └─────────────┘                       │ buf[sent..│
             │                              │   len])   │◀──┐ short send:
             │ RECV res == 0 (EOF)          └───────────┘   │ sent += res,
             │ half_closes += 1                   │  └──────┘ SEND the rest
             ▼                                    │
      ┌───────────────┐  SHUTDOWN cqe   ┌──────┐  │ res < 0
      │ shutting_down │────────────────▶│ done │  │
      │ SHUTDOWN(dst, │                 └──────┘  ▼
      │   SHUT_WR)    │                  both  ─────▶ teardown
      └───────────────┘                  done
             RECV res < 0 ──────────────────────────▶ teardown
```

The rule "exactly one op in flight per pipe" isn't a simplification we'll fix later. It
falls out of **buffer ownership**. While a SEND is in flight, the kernel is reading
`c2u.buf`. While a RECV is in flight, the kernel is *writing* into `c2u.buf`. Run both at
once on one buffer and they overwrite each other. With one buffer per direction and one
op per buffer, the buffer always has exactly one owner, either you or the kernel.

That rule also gives you **backpressure for free**:

```diagram
  fast client                    proxy                              slow upstream
 ┌───────────┐   TCP window   ┌───────────────────────────────┐   ┌──────────────┐
 │ send()    │═══════════════▶│ client sock rcvbuf  [██████]  │   │              │
 │ blocks    │  shrinks to 0  │        ▲ (no RECV posted:     │   │ reads slowly │
 │ (or EAGAIN│◀── window = 0 ─│        │  pipe is .sending)   │   │              │
 └───────────┘                │ c2u.buf [8 KiB] ── SEND ─────▶│══▶│ rcvbuf full  │
                              │        (parked: upstream's    │   │              │
                              │         sndbuf is full)       │   │              │
                              └───────────────────────────────┘   └──────────────┘
```

When the upstream is slow, our SEND to it parks and our pipe stays `.sending`. We
don't post a RECV on the client, so the client's bytes pile up in the *kernel's* receive
buffer for that socket. TCP advertises a shrinking window, and eventually the client's
own `send()` blocks. The slowness travels back to the source over TCP's flow control,
and the proxy's memory stays at exactly `2 × buf_size` per session whatever the traffic
does. A proxy that "helpfully" kept reading into an ever-growing queue would let one
slow upstream eat all your RAM. The `1 MiB each way with backpressure` test pushes
1 MiB through 8 KiB buffers in both directions at once to check this.

> [!NOTE]
> **Short sends.** A SEND can complete with fewer bytes than you asked for. Loopback with
> blocking sockets almost never does this (see stage 06), but the state
> machine has to handle it anyway: `sent += res`, and if `sent < len`, SEND
> `buf[sent..len]` again. Only when the whole buffer has gone out do you count
> `bytes_c2u`/`bytes_u2c` and RECV again.

### Half-close: FIN is a message, not a hang-up

A TCP connection is two independent byte streams. `shutdown(fd, SHUT_WR)` closes *your*
sending direction. The kernel sends a **FIN**, and the peer's `recv` returns **0** (EOF)
once it has read everything before it. The peer can still send to you, and you can still
read. That's a **half-close**, and plenty of real protocols depend on it: `nc -N`,
HTTP/1.0-style "request then EOF" clients, `ssh host cmd < file`, rsync, and many RPC
protocols. The rule is "I've sent my whole request; now send me the answer."

A proxy has to *forward* the FIN, not act on it. If you treat the client's EOF as "the
session is over" and close everything, you hang up on the client before the answer comes
back. The test upstream `reverse_on_eof` makes this concrete: it reads until EOF and only
*then* replies with the reversed bytes.

```diagram
 client                         proxy                                 upstream (reverse_on_eof)
   │ 100 KiB ──────────────────▶ recv_client → send_upstream ────────▶ │ reading...
   │ shutdown(SHUT_WR)  ─FIN───▶ recv_client res = 0 (EOF)             │
   │                             c2u: .shutting_down                   │
   │                             SHUTDOWN(upstream_fd, SHUT_WR) ─FIN──▶│ recv() = 0, got it all
   │                             c2u: .done                            │
   │                                                                   │ reverse, send 100 KiB
   │ ◀──────────────────────────── send_client ← recv_upstream ◀───────│
   │                                                                   │ close()  ─FIN─▶
   │                             recv_upstream res = 0 (EOF)           │
   │ ◀─FIN── SHUTDOWN(client_fd, SHUT_WR)                              │
   │ recv() = 0                  u2c: .done → both done → teardown     │
   │ close()                     CLOSE client, CLOSE upstream          │
```

`half_closes` ends at 2, one per direction.

> [!GOTCHA]
> **EOF is `res == 0`, never an error.** A RECV that completes with `res = 0` means "the
> peer sent FIN and you've read everything before it". That's normal and expected, and
> it calls for a SHUTDOWN. A negative `res` is a real error (`-ECONNRESET` and friends)
> and calls for teardown. If you fold both into "teardown", the `half-close is forwarded`
> test fails: the client gets EOF instead of its reply. (The 5-second socket timeouts in
> the harness usually fire before the 10-second watchdog, so you'll most likely see
> `reply length: expected 102400, got 0` or `client: reading the reply failed: Timeout`,
> each followed by a `hint:` line about forwarding the half-close, rather than a TIMEOUT
> hint.)

### When things go wrong: the error zoo

Every error arrives the same way: `cqe.res = -errno`. Here are the ones a proxy meets:

| where       | `res`            | what happened                                               |
|-------------|------------------|-------------------------------------------------------------|
| CONNECT     | `-ECONNREFUSED`  | nothing listening on the upstream port; the peer replied RST to our SYN |
| RECV        | `-ECONNRESET`    | the peer sent RST (e.g. `close()` with `SO_LINGER {1, 0}`, or closed with unread data) |
| SEND        | `-EPIPE`         | our side can't send any more (we shut down writing, or the connection is already dead) |
| SEND        | `-ECONNRESET`    | the RST arrived and this is the first operation to hear about it |
| ACCEPT      | `-ECONNABORTED`  | a client connected and reset before we accepted it: ignore it and re-arm |

The policy is short: **CONNECT failure counts as `upstream_failures += 1`; any negative
RECV/SEND tears the session down.** The client of a refused session then sees EOF (or
RST), which is exactly what the `upstream refuses` test expects.

> [!GOTCHA]
> **`MSG_NOSIGNAL` on every SEND.** Writing to a stream socket that can no longer send
> makes the kernel raise **SIGPIPE** at the writer, as well as returning `EPIPE` (see
> `send(2)`). SIGPIPE's default action terminates the process, and that would take every
> session down with it. `MSG.NOSIGNAL` in `sqe.rw_flags` gives you the `-EPIPE` in the
> CQE and no signal. The tests attach a `SendChecker` observer that inspects every SEND
> SQE you publish, so forgetting the flag fails every test that sends, like this:
> `2 of 2 SEND SQEs were published without MSG.NOSIGNAL in rw_flags.`

### Teardown: the part everybody gets wrong

Your first instinct on error is "close both fds and free the slot". On a ring, each of
those three actions is a bug:

1. **`close(fd)` doesn't cancel anything.** When io_uring accepts a request on an fd, it
   takes its own reference to the underlying `struct file`. Closing the fd removes the
   *number* from your fd table, but the socket lives on, because the parked RECV still
   holds it. That RECV may never complete. Your session would wait forever for an
   `inflight` that never reaches zero.
2. **fd numbers get reused.** The next ACCEPT can hand back the same number. Any SQE you
   still had queued for the old session now points at somebody else's connection.
3. **Freeing the slot frees the buffer.** If a RECV is still parked on `c2u.buf` and you
   give that slot to a new session, the kernel will eventually write the *old* peer's
   bytes into the *new* session's buffer. It's a use-after-free, and the one doing the
   writing is the kernel.

So teardown is a little protocol of its own:

```diagram
 event                                   session state          inflight  closes_pending
 ───────────────────────────────────────────────────────────────────────────────────────
 SEND→client cqe: res = -ECONNRESET      streaming → closing        1         0
   teardown(slot):
     state = .closing
     shutdown(client_fd,   SHUT_RDWR)   ← plain syscall, returns immediately
     shutdown(upstream_fd, SHUT_RDWR)   ← wakes the RECV parked on upstream_fd
     finishTeardown(): inflight != 0 → not yet
 RECV←upstream cqe: res = 0 (woken)      closing (result ignored)   0         0
   finishTeardown(): inflight == 0, !close_issued
     CLOSE(client_fd), CLOSE(upstream_fd) via the ring             0         2
 close_client cqe                        closing                    0         1
 close_upstream cqe                      → free                     0         0
   freeSession(): slot back on free_slots, active -= 1, completed += 1
```

Three counters make this work:

- **`inflight`** counts every op you've queued for the session *except* the final two
  CLOSEs: CONNECT, RECV, SEND, SHUTDOWN. `+= 1` when you queue one, `-= 1` when its CQE
  arrives. It's a `u8`, so in a Debug build a missed `+= 1` shows up as
  `panic: integer overflow` the next time you decrement.
- **`close_issued`** makes sure the two CLOSEs go out exactly once. Several CQEs can
  trigger `finishTeardown` once the session is `.closing`.
- **`closes_pending`** goes from 2 to 0 as the CLOSE CQEs arrive. The slot is free only
  when *both* have completed, because until then the kernel may still be using those fd
  numbers.

Once the session is `.closing`, the CQEs that trickle in (woken RECVs returning 0,
SENDs returning `-EPIPE`) are **ignored**. You decrement `inflight`, try
`finishTeardown`, and do nothing else. Don't SEND a buffer you just RECV'd into a
session you're tearing down.

> [!INSIGHT]
> **Under the hood: why `shutdown(SHUT_RDWR)` wakes a parked RECV.** `shutdown(2)` acts
> on the *socket*, not the fd. In `net/ipv4/af_inet.c`, `inet_shutdown` ORs the
> requested bits into `sk->sk_shutdown` (`RCV_SHUTDOWN | SEND_SHUTDOWN` for `SHUT_RDWR`),
> lets TCP send its FIN via `tcp_shutdown`, and then calls `sk->sk_state_change(sk)`.
> That callback wakes everyone on the socket's wait queue, and io_uring's internal poll
> entry for your parked RECV is on that queue. io_uring re-issues the request,
> `tcp_recvmsg` sees `RCV_SHUTDOWN`, and the RECV completes with `0`. A parked SEND sees
> `SEND_SHUTDOWN` and completes with `-EPIPE` (no signal, thanks to `MSG_NOSIGNAL`). The
> kernel-side reference that was keeping the socket alive is dropped when the CQE is
> posted, and the CLOSEs then free it.
>
> This works, but it's a blunt tool. It's a synchronous syscall per fd, it only works on
> sockets, and it affects the *socket* rather than the specific *request*. Project 2
> (**Gremlin**) replaces it with `IORING_OP_ASYNC_CANCEL`, which cancels an in-flight
> request by its `user_data`, so you can cancel *exactly* the op you mean, on any kind of
> fd, and get a CQE telling you how it went.

> [!GOTCHA]
> **The Proxy must not move while `run` is active.** The CONNECT SQE's `addr` points at
> `self.upstream`, and in stage 08 the TIMEOUT SQE points at `self.tick_ts`. If the
> `Proxy` value gets copied (returned by value again, moved into another struct) after
> `run` starts, those SQEs point at stale stack memory. `init` returns by value, which is
> fine, because `init` submits nothing. Store the result where it will live, then call
> `run` on that copy.

### One `run` loop, many sessions

`run` is the same shape as the echo server's loop. One ACCEPT is always armed. Every
completion goes through `handle`, and `handle` queues whatever comes next:

```zig
// src/proxy.zig (shape of Proxy.run)
arm ACCEPT
while (max_sessions == null or completed < max_sessions) {
    _ = try ring.submitAndWait(1);      // one syscall: submit everything queued, wait for ≥ 1
    while (ring.peekCqe()) |ptr| {      // drain everything that's ready
        const cqe = ptr.*;              // copy first...
        ring.cqeSeen(ptr);              // ...then release the slot to the kernel
        try handle(cqe, limits);        // may queue new SQEs (flushed on the next turn)
    }
}
```

`handle` takes a **copy** of the CQE because `cqeSeen` hands the slot back to the kernel,
and the kernel may overwrite it as soon as you've advanced the head.

---

## Goal

Build `xray proxy`: a reverse proxy that accepts clients on a listening socket, connects
each one to a fixed upstream, and pumps bytes both ways until both sides are finished.
It forwards half-closes, applies backpressure, survives refused upstreams and
mid-stream resets, and never frees a session while the kernel still has an op in
flight for it. All socket I/O goes through your ring.

When you're done, `./quest test 07` passes all seven stage-07 tests (and everything
before), and this works in a container:

```terminal
/work # xray proxy --listen :8081 --upstream 127.0.0.1:9000 --sessions 2 &
proxy 0.0.0.0:8081 -> 127.0.0.1:9000
/work # printf "hello, proxy\n" | nc 127.0.0.1 8081
hello, proxy
/work # head -c 1048576 /dev/urandom | nc 127.0.0.1 8081 | wc -c
1048576
done: 2 sessions, 1048589 bytes c2u, 1048589 bytes u2c
```

(1048589 = 13 bytes of `hello, proxy\n` plus 1 MiB. Busybox `nc` half-closes when its
stdin ends, the echo server closes after EOF, and your proxy forwards both FINs. That
whole exchange is the half-close dance from the diagram above.)

---

## Your task

Files: `src/ops.zig` and `src/proxy.zig`. The types (`Op`, `Pipe`, `PipeState`, `Dir`,
`Session` with `pipe/src/dst`, `Options`, `RunLimits`, `TickFn`, `Error`, the `Proxy`
fields) are pre-supplied. You're free to add private helpers. The reference uses
`onAccept`, `startRecv`, `startSend`, `teardown`, `finishTeardown`, `freeSession`,
`armAccept` (and `armTick` in stage 08).

1. **`ops.prepConnect`** (`src/ops.zig`)
   ```zig
   // src/ops.zig
   pub fn prepConnect(sqe: *Sqe, fd: linux.fd_t, addr: *const linux.sockaddr, addrlen: linux.socklen_t, user_data: u64) void
   ```
   Zero the whole SQE, then: opcode `.CONNECT`, `fd`, `addr = @intFromPtr(addr)`,
   `off = addrlen` (**the value**), `user_data`. The test pre-fills the SQE with `0xAA`
   and checks `off == @sizeOf(sockaddr.in)` and `len == 0`.

2. **`ops.prepShutdown`** (`src/ops.zig`)
   ```zig
   // src/ops.zig
   pub fn prepShutdown(sqe: *Sqe, fd: linux.fd_t, how: u32, user_data: u64) void
   ```
   Zero, opcode `.SHUTDOWN`, `fd`, `len = how` (`linux.SHUT.RD/WR/RDWR` = 0/1/2),
   `addr = 0`, `user_data`.

3. **`proxy.encode` / `proxy.decode`** (`src/proxy.zig`)
   ```zig
   // src/proxy.zig
   pub fn encode(op: Op, session: u32) u64     // (session << 8) | op
   pub fn decode(user_data: u64) Decoded       // Decoded = struct { op: Op, session: u32 }
   ```
   `encode(.send_client, 5) == 0x0506`, and `decode(encode(.close_upstream, 42))` round-trips.

4. **`Proxy.init`**
   ```zig
   // src/proxy.zig
   pub fn init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, upstream: net.Address, opts: Options) Error!Proxy
   ```
   Allocate `opts.max_sessions` sessions and **one** buffer region of
   `max_sessions * buf_size * 2` bytes, and give each session its `c2u`/`u2c` slices. Fill
   `free_slots` with every slot index (reserve capacity up front, so that pushing a slot
   back later can't fail). Store `upstream.toSockaddr()`. Use `errdefer` on each
   allocation. Submit nothing.

5. **`Proxy.deinit`**
   ```zig
   // src/proxy.zig
   pub fn deinit(self: *Proxy) void
   ```
   For any session that isn't `.free`, `sys.close` whichever fds are still `>= 0` (this
   matters if `run` returned with an error). Then free `free_slots`, `bufs`, `sessions`.
   The test allocator flags leaks.

6. **`Proxy.run`**
   ```zig
   // src/proxy.zig
   pub fn run(self: *Proxy, limits: RunLimits) Error!void
   ```
   Arm one ACCEPT (`SOCK.CLOEXEC`, `user_data = encode(.accept, 0)`), then loop:
   `submitAndWait(1)`, then drain every ready CQE (copy, `cqeSeen`, `handle`). Return once
   `completed == limits.max_sessions` (`null` means forever). Leave a stage-08 hook for the
   tick TIMEOUT; you'll fill it in next stage.

7. **`Proxy.handle`**: the state machine
   ```zig
   // src/proxy.zig
   pub fn handle(self: *Proxy, cqe: Cqe, limits: RunLimits) Error!void
   ```
   The doc comment in the stub is the spec. In short:
   - **accept**: re-arm ACCEPT *first*. On `res < 0`, ignore `ECONNABORTED`, `EINTR`,
     `EAGAIN`, `ENFILE`, `EMFILE`, and return `error.AcceptFailed` for anything else.
     Otherwise pop a free slot (none left: close the fd, `rejected += 1`), create the
     upstream socket with `net.socketTcp()`, reset the session's fields,
     `state = .connecting`, `accepted += 1`, `active += 1`, and queue CONNECT to
     `&self.upstream` (`inflight += 1`).
   - **close_client / close_upstream**: `closes_pending -= 1`. At 0, free the slot
     (`state = .free`, fds = -1, back on `free_slots`, `active -= 1`, `completed += 1`).
   - **everything else** (connect, recv_*, send_*, shutdown_*): `inflight -= 1`. If the
     session is `.closing`, try to finish the teardown and stop there. Otherwise:
     - connect: `res < 0` gives `upstream_failures += 1` and teardown. Otherwise
       `state = .streaming` and RECV on both pipes.
     - recv: `< 0` means teardown. `== 0` means `half_closes += 1`, pipe
       `.shutting_down`, and SHUTDOWN(`dst`, `SHUT.WR`). `> 0` means `len = res`,
       `sent = 0`, and SEND.
     - send: `< 0` means teardown. Short means SEND the rest. Done means
       `bytes_c2u`/`bytes_u2c += len` and RECV again.
     - shutdown: that pipe is `.done`. When both are, teardown.
   - Every SEND carries `linux.MSG.NOSIGNAL`. Every queued session op does
     `inflight += 1`, except the two final CLOSEs.

Tests (`tests/stage07.zig`). Every server test ends with `expectClean`, which checks that
`completed` is right, `active == 0`, every session is `.free`, every slot is back on
`free_slots`, and that every SEND had `MSG.NOSIGNAL`.

| test | what it catches |
|---|---|
| user_data encoding and CONNECT / SHUTDOWN fields | CONNECT `off` as a pointer, `how` in the wrong field, a stale field from the `0xAA` fill |
| bytes flow client -> upstream -> client | the basic path: ACCEPT → socket → CONNECT → RECV both → SEND; `"hello proxy"` comes back `"HELLO PROXY"`, 11 bytes each way |
| half-close is forwarded in both directions | EOF handled as an error; FIN not forwarded; `half_closes == 2` |
| 1 MiB each way with backpressure | short sends, RECVing again before the buffer is drained, `buf_size = 8192` |
| 4 concurrent sessions | cross-talk between sessions (bad `user_data` decoding, shared buffers) |
| upstream refuses: the client gets EOF and the session is cleaned up | CONNECT error path, `upstream_failures == 1`, the client must not hang |
| a client reset mid-stream does not kill the proxy (no SIGPIPE) | teardown with a RECV parked on the other fd, SIGPIPE, freeing too early |

---

## Hints

Try each function on your own first. Each tier gives away more than the last.

### Hint 1 — Nudge: prepConnect

You've written five prep helpers already. This one differs from `prepAccept` in exactly
one way, and the test's hint message tells you which.

### Hint 2 — Approach: prepConnect

Reuse whatever zeroing helper your `ops.zig` already has (`sqe.* = std.mem.zeroes(Sqe)`
plus opcode, fd and user_data). Then set two fields: `addr` gets the pointer as an
integer, `off` gets `addrlen` widened to `u64`. `prepShutdown` is the same pattern with
`len = how` and nothing else.

### Hint 3 — Near-solution: prepConnect

```zig
// src/ops.zig
pub fn prepConnect(sqe: *Sqe, fd: linux.fd_t, addr: *const linux.sockaddr, addrlen: linux.socklen_t, user_data: u64) void {
    reset(sqe, .CONNECT, fd, user_data);   // your stage-03 zero+opcode+fd+user_data helper
    sqe.addr = /* pointer → integer */;
    sqe.off = /* the length VALUE, not &addrlen */;
}
```

### Hint 1 — Nudge: Proxy.init

Two allocations, one list, one loop. Slicing a big buffer into per-session pieces is the
same trick as the echo server's `bufs`, with twice as many pieces.

### Hint 2 — Approach: Proxy.init

1. `sessions = try gpa.alloc(Session, n)` with `errdefer gpa.free(sessions)`.
2. `bufs = try gpa.alloc(u8, n * buf_size * 2)` (widen to `usize` before multiplying)
   with `errdefer`.
3. `var free_slots: std.ArrayList(u32) = .empty;`, its `errdefer free_slots.deinit(gpa)`,
   and `try free_slots.ensureTotalCapacity(gpa, n)`. Reserving capacity now means
   `appendAssumeCapacity` can never fail later, in the middle of a teardown.
4. For each session `i`: `s.* = .{ .c2u = .{ .buf = ... }, .u2c = .{ .buf = ... } }`.
   Every other field has a default.
5. Push slot indices from `n-1` down to `0`, so `pop()` hands out slot 0 first. That's
   not required, but it makes debugging much nicer.

### Hint 3 — Near-solution: Proxy.init

```zig
// src/proxy.zig (inside Proxy)
for (sessions, 0..) |*s, i| {
    s.* = .{
        .c2u = .{ .buf = bufs[(2 * i) * bs ..][0..bs] },
        .u2c = .{ .buf = bufs[(2 * i + 1) * bs ..][0..bs] },
    };
}
var i: u32 = opts.max_sessions;
while (i > 0) { i -= 1; free_slots.appendAssumeCapacity(i); }
return .{
    .gpa = gpa, .ring = ring, .listen_fd = listen_fd,
    .upstream = /* net.Address has a helper for this */,
    .sessions = sessions, .bufs = bufs, .free_slots = free_slots,
};
```

### Hint 1 — Nudge: Proxy.run

It's your `EchoServer.run` with a different exit condition. Which counter means "a
session is completely gone"?

### Hint 2 — Approach: Proxy.run

Write a tiny `armAccept()` helper (`getSqeAuto`, `prepAccept(sqe, listen_fd, null,
null, linux.SOCK.CLOEXEC, encode(.accept, 0))`). You'll call it from `run` *and* from the
accept handler. The loop condition is
`limits.max_sessions == null or self.completed < limits.max_sessions.?`. Inside, call
`submitAndWait(1)` and then a `while (peekCqe())` drain. Copy the CQE *before*
`cqeSeen`.

### Hint 3 — Near-solution: Proxy.run

```zig
// src/proxy.zig (inside Proxy)
pub fn run(self: *Proxy, limits: RunLimits) Error!void {
    try self.armAccept();
    // stage 08: if (limits.tick_ns > 0) { set self.tick_ts; arm the tick }
    while (/* not enough sessions completed */) {
        _ = try self.ring.submitAndWait(1);
        while (self.ring.peekCqe()) |cqe_ptr| {
            const cqe = cqe_ptr.*;
            self.ring.cqeSeen(cqe_ptr);
            try self.handle(cqe, limits);
        }
    }
}
```

### Hint 1 — Nudge: Proxy.handle (accept & connect)

Re-arm first, decide later. If you return early on an error before re-arming, the proxy
quietly stops accepting, and the next test's watchdog fires. Then remember that the
upstream socket is created with a plain syscall, and only the CONNECT goes through the
ring.

### Hint 2 — Approach: Proxy.handle (accept & connect)

Split `handle` into a top-level `switch (d.op)`:

- `.accept` goes to `onAccept(cqe.res)`.
- `.close_client, .close_upstream` updates `closes_pending` and maybe frees the slot.
- `.tick` is stage 08. For now just `return`.
- `_` (unknown op) is ignored.
- Everything else falls through to the common "live session" code: `s.inflight -= 1;
  if (s.state == .closing) return self.finishTeardown(slot);` followed by a second switch.

In `onAccept`: turn `-res` into a `linux.E` with `@enumFromInt` to pick out the benign
errnos. Pop a slot with `free_slots.pop() orelse { close, rejected += 1, return }`. If
`net.socketTcp()` fails, close the client, push the slot back, and count an upstream
failure. Then **reset every per-session field** (state, inflight, closes_pending,
close_issued, both pipe states), because a reused slot still holds its last tenant's
values. Finally queue CONNECT with
`@ptrCast(&self.upstream), @sizeOf(linux.sockaddr.in)`.

On the CONNECT completion: `res < 0` means `upstream_failures += 1` and teardown.
Otherwise go to `.streaming` and call `startRecv(slot, .c2u)` and `startRecv(slot, .u2c)`.

### Hint 3 — Near-solution: Proxy.handle (accept & connect)

```zig
// src/proxy.zig (inside Proxy)
fn onAccept(self: *Proxy, res: i32) Error!void {
    try self.armAccept();
    if (res < 0) {
        const e: linux.E = @enumFromInt(-res);
        switch (e) {
            .CONNABORTED, .INTR, .AGAIN, .NFILE, .MFILE => return,
            else => return error.AcceptFailed,
        }
    }
    const client_fd: sys.fd_t = res;
    const slot = self.free_slots.pop() orelse { /* close, count, return */ };
    const upstream_fd = net.socketTcp() catch { /* close client, push slot back, count */ };
    const s = &self.sessions[slot];
    // fds, state = .connecting, inflight = 0, closes_pending = 0, close_issued = false,
    // both pipe states = .receiving; accepted += 1; active += 1
    const sqe = try self.ring.getSqeAuto();
    ops.prepConnect(sqe, upstream_fd, @ptrCast(&self.upstream), @sizeOf(linux.sockaddr.in), encode(.connect, slot));
    s.inflight += 1;
}
```

### Hint 1 — Nudge: Proxy.handle (pumping & half-close)

Write `startRecv(slot, dir)` and `startSend(slot, dir)` once, and use `s.pipe(dir)`,
`s.src(dir)`, `s.dst(dir)` inside them. Then every op case is three or four lines.
Map each op to its direction first: `recv_client` and `send_upstream` belong to `.c2u`.

### Hint 2 — Approach: Proxy.handle (pumping & half-close)

- `startRecv`: `p.state = .receiving`, `prepRecv(sqe, s.src(dir), p.buf, 0, encode(op, slot))`
  with `op = recv_client` or `recv_upstream`, `inflight += 1`.
- `startSend`: `p.state = .sending`,
  `prepSend(sqe, s.dst(dir), p.buf[p.sent..p.len], linux.MSG.NOSIGNAL, ...)`, `inflight += 1`.
- RECV CQE: `< 0` means teardown. `== 0` means `.shutting_down`, `half_closes += 1`,
  `prepShutdown(sqe, s.dst(dir), linux.SHUT.WR, encode(shutdown_op, slot))`,
  `inflight += 1`. `> 0` means `p.len = @intCast(res); p.sent = 0;` then `startSend`.
- SEND CQE: `< 0` means teardown. `p.sent += @intCast(res)`. If `p.sent < p.len`,
  `startSend` again (it sends `buf[sent..len]`). Otherwise add `p.len` to the right byte
  counter and `startRecv`.
- SHUTDOWN CQE: `pipe(dir).state = .done`. If both pipes are `.done`, teardown.

Note that the SHUTDOWN for the `.c2u` pipe targets the **upstream** fd (`dst`): the client
stopped talking, so you tell the upstream.

### Hint 3 — Near-solution: Proxy.handle (pumping & half-close)

```zig
// src/proxy.zig (inside handle, after the .closing check)
switch (d.op) {
    .recv_client, .recv_upstream => {
        const dir: Dir = if (d.op == .recv_client) .c2u else .u2c;
        const p = s.pipe(dir);
        if (cqe.res < 0) return self.teardown(slot);
        if (cqe.res == 0) {
            // .shutting_down, half_closes += 1, SHUTDOWN(s.dst(dir), SHUT.WR), inflight += 1
            return;
        }
        p.len = @intCast(cqe.res);
        p.sent = 0;
        try self.startSend(slot, dir);
    },
    .send_upstream, .send_client => {
        // teardown on error; sent += res; resend remainder or count bytes + startRecv
    },
    .shutdown_upstream, .shutdown_client => {
        // mark the pipe .done; if both done → teardown
    },
    // .connect handled above
    else => unreachable,
}
```

### Hint 1 — Nudge: teardown

You need two functions. One *starts* the teardown, exactly once. The other *tries to
finish* it, and gets called from every CQE that arrives while the session is
`.closing`. Which of them is allowed to issue the CLOSEs?

### Hint 2 — Approach: teardown

- `teardown(slot)`: if already `.closing`, return. Otherwise set `.closing`, call
  `linux.shutdown(fd, linux.SHUT.RDWR)` on both fds (ignore the return value: the socket
  may already be dead, or not connected yet), then call `finishTeardown(slot)`.
- `finishTeardown(slot)`: return if `inflight != 0` or `close_issued`. Otherwise set
  `close_issued = true`, `closes_pending = 2`, and queue `prepClose` for both fds with
  `.close_client` / `.close_upstream`. Do **not** bump `inflight` for these.
- CLOSE CQE: set that fd to -1, `closes_pending -= 1`, and at 0 call
  `freeSession(slot)`.

Teardown can also start with `inflight == 0`. For example, a CONNECT fails and that was
the only op in flight. That's why `teardown` calls `finishTeardown` directly, instead of
waiting for a CQE that will never come.

### Hint 3 — Near-solution: teardown

```zig
// src/proxy.zig (inside Proxy)
fn teardown(self: *Proxy, slot: u32) Error!void {
    const s = &self.sessions[slot];
    if (s.state == .closing) return;
    s.state = .closing;
    _ = linux.shutdown(s.client_fd, linux.SHUT.RDWR);
    _ = linux.shutdown(s.upstream_fd, linux.SHUT.RDWR);
    try self.finishTeardown(slot);
}

fn finishTeardown(self: *Proxy, slot: u32) Error!void {
    const s = &self.sessions[slot];
    if (/* ops still in flight, or CLOSEs already issued */) return;
    s.close_issued = true;
    s.closes_pending = 2;
    // two getSqeAuto + prepClose: client_fd → .close_client, upstream_fd → .close_upstream
}

fn freeSession(self: *Proxy, slot: u32) void {
    // state = .free, fds = -1, free_slots.appendAssumeCapacity(slot), active -= 1, completed += 1
}
```

---

## Checkpoint

Run the stage. Here's a real passing run (Docker Desktop, LinuxKit 6.5.11, aarch64; stages
00–05 trimmed for space):

```terminal
$ ./quest test 07
Proxy Quest · 01-xray · stages 00..07 · docker (aarch64-linux-musl)

building test binaries...

   ⋮  (stages 00–05)

── stage 06 — Echo on the ring ──
  ✓ user_data encoding
  ✓ prepAccept / prepRecv / prepSend / prepClose fields
  ✓ echo one message
  ✓ echo 200 messages on one connection
  ✓ 8 concurrent clients
  ✓ 256 KiB payload survives short reads and writes
  ✓ clients that leave without a word, or with a reset
  ✓ connection slots are reused

  8 passed, 0 skipped, 0 failed

── stage 07 — The first reverse proxy ──
  ✓ user_data encoding and CONNECT / SHUTDOWN fields
  ✓ bytes flow client -> upstream -> client
  ✓ half-close is forwarded in both directions
  ✓ 1 MiB each way with backpressure
  ✓ 4 concurrent sessions
  ✓ upstream refuses: the client gets EOF and the session is cleaned up
  ✓ a client reset mid-stream does not kill the proxy (no SIGPIPE)

  7 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✓ stage 04 — Batching & pressure
  ✓ stage 05 — Real I/O: files & NVMe
  ✓ stage 06 — Echo on the ring
  ✓ stage 07 — The first reverse proxy

All stages up to 07 pass. Next: ./quest test 08
```

Before you start, the stubs stop you at the first unimplemented function:

```terminal
$ ./quest test 07
   ⋮
── stage 07 — The first reverse proxy ──
  ✗ user_data encoding and CONNECT / SHUTDOWN fields
      TODO(stage 07): proxy.encode: (session << 8) | op
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.
   ⋮
Stage 07 needs work. Fix it and run ./quest test 07 again.
```

Here are two real failures you might meet on the way. The first comes from treating
EOF as an error and tearing down instead of forwarding the FIN:

```terminal
  ✗ half-close is forwarded in both directions
      reply length: expected 102400, got 0
      hint: the upstream replies only after it sees EOF, so a short or empty reply usually means the half-close was not forwarded. When RECV from the client returns 0, do not end the session: SHUTDOWN(SHUT_WR) the upstream fd (half_closes += 1) and keep the upstream -> client pipe running until the upstream's own EOF, then forward that one the same way
```

If you never forward the client's EOF at all, the upstream never answers, and the
client gives up first:

```terminal
  ✗ half-close is forwarded in both directions
      client: reading the reply failed: Timeout
      hint: the upstream answers only after it sees EOF, and the client gives up after 5 s. When RECV from the client returns 0, do not end the session: SHUTDOWN(SHUT_WR) the upstream fd (half_closes += 1) and keep the upstream -> client pipe running until the upstream's own EOF, then forward that one the same way
      TIMEOUT: still running after 10s.
      half-close hung: when RECV from the client returns 0, SHUTDOWN(SHUT_WR) the upstream (and vice versa); the upstream only answers after it sees EOF
```

The second comes from forgetting `MSG.NOSIGNAL` on SEND:

```terminal
  ✗ bytes flow client -> upstream -> client
      2 of 2 SEND SQEs were published without MSG.NOSIGNAL in rw_flags. Writing to a socket whose peer is gone then raises SIGPIPE, which kills the whole process
```

### Try it for real

Open a shell in the container (ports 8080 and 9000 are published to your Mac), start
the stage 06 echo server as the upstream, and put your proxy in front of it:

```terminal
$ ./quest shell
/work # xray echo --listen :9000 &
echo listening on 0.0.0.0:9000
/work # xray proxy --listen :8080 --upstream 127.0.0.1:9000 &
proxy 0.0.0.0:8080 -> 127.0.0.1:9000
/work # printf "hello through the ring\n" | nc 127.0.0.1 8080
hello through the ring
```

From your Mac, in another terminal, `curl` goes through two of your rings (proxy, then
echo) and gets its own request echoed back. Add `--http0.9`, because the "response"
isn't HTTP:

```terminal
$ curl -s --http0.9 -m 2 http://localhost:8080/
GET / HTTP/1.1
Host: localhost:8080
User-Agent: curl/8.7.1
Accept: */*

$ echo $?
28
```

Exit code 28 is curl's *timeout*, and it's a good half-close lesson in miniature. curl
sent its request and kept its writing side open, waiting for a response that would end
with EOF. The echo upstream waits for the client's EOF before it closes. Nobody sends a
FIN, so nobody finishes, and both are behaving correctly. Your proxy forwards exactly
what it's given, including that silence.

> [!NOTE]
> **macOS `nc` and stdin EOF.** From the Mac side, `printf ... | nc localhost 8080` can
> exit before the reply arrives, depending on the flags (`-w` in particular). Keep stdin
> open briefly, e.g. `(printf 'hi\n'; sleep 1) | nc 127.0.0.1 8080`, or use the busybox
> `nc` inside the container, which half-closes on stdin EOF and waits for the reply.

---

## Stretch goal

1. **Watch the FINs.** In the container, `apk add tcpdump`, then
   `tcpdump -i lo -n '(tcp port 8080 or tcp port 9000) and (tcp[tcpflags] & (tcp-fin|tcp-rst) != 0)'` while
   you run the busybox `nc` example. You should see the client's FIN arrive on :8080, your
   SHUTDOWN's FIN leave toward :9000, the echo server's FIN come back, and the final FIN to
   the client, in the order of the half-close diagram.
2. **Prove the use-after-free is real.** Temporarily make `teardown` free the slot right
   away (skip the `inflight == 0` wait) and run `./quest test 07` a few times. Watch for
   a `panic: integer overflow` on `inflight` (a late CQE landing on a recycled slot),
   cross-talk in `4 concurrent sessions`, or a hang. Then put it back. Some bugs are worth
   seeing once.
3. **Connection stats line.** Add a `--stats` flag to `cmdProxy` in `src/main.zig` that
   prints `accepted / completed / rejected / upstream_failures / half_closes` on exit.
   Add a `--slots N` flag that sets `Options.max_sessions` (not to be confused with
   `--sessions`, which is `RunLimits.max_sessions`). Run with `--slots 1`, hold one `nc`
   open, connect a second, and confirm that `rejected` counts it.
4. **Think ahead to Project 2.** Replace the synchronous `linux.shutdown(SHUT_RDWR)` in
   `teardown` with a SHUTDOWN SQE (through the ring). What changes in the `inflight`
   bookkeeping? Why is this still a socket-level hammer rather than a request-level
   scalpel? `IORING_OP_ASYNC_CANCEL` answers that question in Gremlin.

---

## Further reading

- **Man pages**
  - `io_uring_enter(2)`: the `IORING_OP_CONNECT` and `IORING_OP_SHUTDOWN` entries
    (CONNECT: "`addr` … `off` holds the length"; SHUTDOWN since 5.11, `how` in `len`)
  - `io_uring_prep_connect(3)`, `io_uring_prep_shutdown(3)`: liburing's version of the
    same field mapping
  - `shutdown(2)`: `SHUT_RD`, `SHUT_WR`, `SHUT_RDWR`
  - `send(2)`: `EPIPE`, SIGPIPE and `MSG_NOSIGNAL`; `recv(2)`: "a return value of 0 …
    the peer has performed an orderly shutdown"
  - `connect(2)`: `ECONNREFUSED`, `EINPROGRESS` for non-blocking sockets
  - `tcp(7)`: `SO_LINGER` and reset behaviour; `socket(7)`: `SO_LINGER`, `SO_RCVTIMEO`
    (what the harness uses for its 5 s client timeouts)
  - `accept(2)`: why `ECONNABORTED`, `EMFILE` and `ENFILE` are "log and carry on" errors
- **Kernel source** (any recent tree, e.g. https://elixir.bootlin.com/linux/v6.5/source)
  - `io_uring/net.c`: `io_connect_prep` (`addr_len = READ_ONCE(sqe->addr2)`) vs
    `io_accept_prep` (`addr_len` is a *user pointer*); `io_connect` (non-blocking attempt,
    `EINPROGRESS`, poll re-arm); `io_shutdown_prep` (`how = READ_ONCE(sqe->len)`, and
    `REQ_F_FORCE_ASYNC`, so it always runs on an io-wq worker); `io_send`/`io_recv`
  - `io_uring/poll.c`: `io_arm_poll_handler` / `io_poll_wake`, the "parked on the wait
    queue" mechanism behind FAST_POLL
  - `net/ipv4/af_inet.c`: `inet_shutdown`, where `sk_shutdown` is set and
    `sk->sk_state_change(sk)` wakes the waiters
  - `net/ipv4/tcp.c`: `tcp_shutdown` (sends the FIN), `tcp_recvmsg_locked` (returns 0
    on `RCV_SHUTDOWN`)
  - `net/core/stream.c`: `sk_stream_error`, where `EPIPE` becomes a SIGPIPE unless
    `MSG_NOSIGNAL` is set
  - `net/ipv4/tcp_input.c`: `tcp_reset`, where an incoming RST becomes `ECONNRESET`
- **Background**
  - W. Richard Stevens, *UNIX Network Programming, Vol. 1*, §6.6 "shutdown Function":
    the classic half-close explanation
  - RFC 9293 (TCP), §3.6 "Closing a Connection"
  - Jens Axboe, *Efficient IO with io_uring*, https://kernel.dk/io_uring.pdf
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 07 contract),
  `projects/01-xray/tests/harness.zig` (`Upstream` modes `echo`, `upper`,
  `reverse_on_eof`, `flood`; `closeReset` uses `SO_LINGER {1, 0}` to send a RST),
  `projects/01-xray/tests/runner.zig` (the SIGPIPE handler), `src/net.zig`
  (`socketTcp`, `Address.toSockaddr`).
