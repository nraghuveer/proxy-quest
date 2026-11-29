---
stage: 01-xray/06
title: "Echo on the ring"
slug: 06-echo-on-the-ring
estimated_time: ~90 min
lead: "Sockets join the party. You'll build a TCP echo server where every accept, recv, send and close is an SQE, and a 64-bit user_data is the only thing telling you which connection a completion belongs to."
chips:
  - ACCEPT / RECV / SEND / CLOSE
  - state machines in user_data
  - FAST_POLL (no worker threads)
  - short sends
  - MSG_NOSIGNAL
  - connection lifecycle
---

## Concept

In stage 05 every READ eventually *finished*: the data was in the cache or on
the disk, and the only question was how long it took. Sockets are different.
A RECV on an idle connection might wait for a second, an hour, or forever,
because it's waiting for *another program*. If a server parked a thread on
every one of those waits, you'd be back to thread-per-connection.

So how does io_uring wait on 10,000 idle sockets without 10,000 threads?

### FAST_POLL: waiting without a thread

```diagram
 io_uring_enter(...)   your thread
   │
   ▼
 io_issue_sqe(RECV, IO_URING_F_NONBLOCK)                   io_uring/io_uring.c
   │
   ▼
 io_recv(): sock_recvmsg(..., flags | MSG_DONTWAIT)         io_uring/net.c
   │
   ├── data already queued on the socket ─► res = n, CQE posted inline
   │
   └── -EAGAIN (nothing yet)
         │
         ▼
       io_arm_poll_handler()                                io_uring/poll.c
         hook a wait-queue entry onto the socket's wait queue
         (exactly what epoll does under the hood), then return:
         nothing is blocked, no thread is used
                     ⋮      time passes, the peer sends bytes
                     ▼
       TCP rx path ─► sk_data_ready ─► wake the socket's wait queue
         ─► io_poll_wake(): "this request can make progress"
         ─► queue task_work to the SUBMITTING task (your thread)
                     ▼
       next time your thread enters the kernel (e.g. waiting in
       io_uring_enter for GETEVENTS), the task_work runs: retry the
       recv, which now succeeds ─► CQE in your CQ ring
```

That's `IORING_FEAT_FAST_POLL` (kernel 5.7+). ACCEPT, RECV and SEND on
sockets all go this way. The kernel turns "would block" into "call me back",
and you never pay for a worker thread. You can see it. Here's the echo server
from this stage holding two open connections, each with a RECV parked in the
kernel:

```terminal
/work # xray echo --listen 127.0.0.1:9000 &
echo listening on 127.0.0.1:9000
/work # (printf "ping\n"; sleep 2) | nc 127.0.0.1 9000 &
/work # (printf "pong\n"; sleep 2) | nc 127.0.0.1 9000 &
ping
pong
/work # P=$(pidof xray); for t in /proc/$P/task/*; do echo "  $(basename $t) $(cat $t/comm)"; done
  56 xray
/work # ls -l /proc/$P/fd | awk '{print $9, $10, $11}' | tail -n +2
0 -> /dev/null
1 -> pipe:[103544]
2 -> pipe:[103545]
3 -> socket:[99959]
4 -> anon_inode:[io_uring]
5 -> socket:[97003]
6 -> socket:[97005]
```

One thread. One ring (fd 4), a listener (fd 3), two client sockets (5, 6).
(This was captured with output piped, hence the `pipe:` fds 1 and 2. In an
interactive `./quest shell` they show `/dev/pts/0`.) Compare that with stage
05, where the same thread listing showed 32 `iou-wrk` threads for reads on
overlayfs. Regular files can't be polled ("is this file readable?"
is always "yes"), so a file read that would block needs a thread. Sockets
*can* be polled, so they never do.

> [!NOTE]
> Our sockets are *blocking* sockets (no `O_NONBLOCK`). That doesn't matter:
> io_uring forces non-blocking for its first attempt (`MSG_DONTWAIT` for
> recv/send, `O_NONBLOCK` for accept), then uses poll to know when to retry.
> You get async behaviour without touching the socket's flags.

### One connection = one tiny state machine

Each connection is a slot in an array, and it has **exactly one operation in
flight at any moment**. Hold on to that invariant. It's what makes everything
else simple.

```diagram
                 ACCEPT CQE (res = new fd)
                           │  pop a free slot, post RECV
                           ▼
              ┌────────── reading ◄──────────────────────────┐
              │            │                                 │
   RECV res<=0│            │ RECV res = n > 0                │ SEND completes
   (EOF, -ECONNRESET,...)  │ len = n, sent = 0               │ sent == len
              │            ▼ post SEND buf[0..len]           │ bytes_echoed += len
              │         writing ─────────────────────────────┘ post RECV
              │          │   ▲
              │          │   └── SEND short (sent < len): short_sends += 1,
              │          │       post SEND buf[sent..len]
              │ SEND res<0 (-EPIPE, -ECONNRESET)
              ▼          ▼
               closing        post CLOSE(fd)
                  │
                  │ CLOSE CQE
                  ▼
                free          slot back on free_slots, active -= 1, closed += 1
```

The ACCEPT itself isn't per connection. It belongs to the server. There's
always exactly one ACCEPT armed on the listening socket, and every time it
completes, you **re-arm it first**, before you do anything else with the new
socket.

### Packing the state into user_data

When a CQE arrives, all you get is `res`, `flags` and the `user_data` you
chose. So `user_data` has to answer two questions: *what was this op?* and
*whose was it?*

```diagram
 user_data: u64
 63                    40 39                              8 7          0
 ┌───────────────────────┬─────────────────────────────────┬────────────┐
 │       unused (0)      │        conn slot (u32)          │  Op (u8)   │
 └───────────────────────┴─────────────────────────────────┴────────────┘
   encode(.send, 7)               == 0x0000_0000_0000_0703
   encode(.close, 0xFFFF_FFFF)    == 0x0000_00FF_FFFF_FF04
   encode(.accept, 0)             == 0x0000_0000_0000_0001

 Op: accept = 1, recv = 2, send = 3, close = 4   (0 is never a valid Op, so a
                                                   zeroed user_data can't pass for one)
```

Why not just store a pointer to the `Conn` in `user_data`? You could (and
many C programs do), but an index is smaller, can't dangle if `conns` is
reallocated, and leaves the top 24 bits free for a **generation counter**
later: see the stretch goal.

```memstrip
label: conns · max_conns = 8 · slots 2..5 have a connection, the rest are on free_slots
slots: 8
used: 2-5
head: 2
tail: 6
```

### Short sends: the case the tests can't force

`SEND(buf[0..len])` completing with `0 < res < len` is legal, and your code
must handle it: advance `sent` and SEND the rest. The tests *won't* make it
happen, though, and you should know why. TCP copies your bytes into the
socket's **send buffer** (`SO_SNDBUF`, which starts around 16 KiB and
autotunes up to MiBs via `net.ipv4.tcp_wmem`). The SEND completes as soon as
the copy is done. Not when the peer gets the bytes, just when the kernel has
taken them. A short send happens when there's less room in that buffer
than you asked for. On loopback, with a ≤16 KiB message and a client that
reads eagerly, there's always room.

On a real network that's not a safe bet:

- a slow client (a phone on 3G) stops draining, the send buffer fills, and
  your next 16 KiB SEND copies 3 KiB and returns `res = 3072`;
- a small `SO_SNDBUF` (people set these for latency) makes it routine;
- non-blocking sockets (and io_uring's own `MSG_DONTWAIT` attempts) return
  whatever fit rather than waiting for the rest;
- in stage 07 you'll forward 16 KiB chunks between two sockets at different
  speeds, which is exactly where this shows up.

The 256 KiB test still runs the `sent < len` code *path* if your RECVs and
SENDs interleave oddly. It just can't guarantee it. Write it as if it happens
every time.

> [!GOTCHA]
> **SIGPIPE kills the whole process.** If the peer has gone away (it closed,
> and its kernel answered your earlier data with a RST), a send to that
> socket fails with `EPIPE`, *and* the kernel sends the sending thread
> `SIGPIPE` (`sk_stream_error()` in `net/core/stream.c`). The default action
> for SIGPIPE is to terminate the process. One rude client takes down every
> other connection. Pass `MSG.NOSIGNAL` in the SEND's `rw_flags`, and you just
> get `res = -EPIPE` in the CQE, which your state machine turns into CLOSE.
> (Zig 0.16's start code doesn't ignore SIGPIPE for you: grep `start.zig`.)

> [!INSIGHT]
> **Why the tests check NOSIGNAL through an observer.** Triggering a real
> SIGPIPE needs a race: the client must reset *between* your RECV completing
> and your SEND running. A test that relies on winning that race is flaky. So
> every server test installs a `SendChecker` as `ring.observer`. Your
> `flushSq` calls `observer.on_submit` for every SQE it publishes (you built
> that hook in stage 03!), and the checker counts SEND SQEs without
> `MSG.NOSIGNAL`. That's deterministic: one missing flag fails the test every
> time, race or no race. (And as a safety net, the test runner installs a
> SIGPIPE handler that prints a friendly message instead of dying silently.)
> It's also a preview of stage 08: everything that goes through your ring
> can be watched.

### CLOSE through the ring, and the file reference

Why CLOSE via an SQE rather than just calling `close(fd)`? Partly for
uniformity: every lifecycle step is a completion, so the "slot is free" moment
is a CQE like any other. But there's a sharper reason. When io_uring issues a
request, it **takes its own reference to the file**. If you `close(fd)` while
a RECV is still parked on that socket, the fd number is gone, but the socket
isn't, and the RECV is *not* cancelled. It stays parked until data or an error
arrives, and its CQE will carry your old `user_data`. If you'd already handed
that slot to a new connection... chaos.

Our invariant (one op in flight per connection) sidesteps all of that: we
only CLOSE after the previous op completed, so nothing else references the
socket. In stage 07 you'll have two ops in flight per session and need
`shutdown()` to wake them up first.

> [!GOTCHA]
> **Copy the CQE before `cqeSeen`.** `cqeSeen` advances the CQ head, which
> tells the kernel "that slot is free". `handle` posts new SQEs, and
> `getSqeAuto` may *submit* them when the SQ is full, at which point the
> kernel can complete something and write a new CQE into the very slot you
> were still reading. So: `const cqe = cqe_ptr.*; ring.cqeSeen(cqe_ptr);
> try self.handle(cqe);`. That's also why `handle` takes a `Cqe`, not a `*Cqe`.

## Goal

A TCP echo server that runs entirely on your ring. One thread, one ring, many
connections. Every byte you receive goes back to the sender, every connection
is closed through the ring, and slots get reused. By the end,
`./quest run -- echo --listen :9000` works with `nc`.

## Your task

Implement, in this order:

1. **`ops.prepAccept`** in `src/ops.zig`
   ```zig
   // src/ops.zig
   pub fn prepAccept(sqe: *Sqe, listen_fd: linux.fd_t, addr: ?*linux.sockaddr, addrlen: ?*linux.socklen_t, flags: u32, user_data: u64) void
   ```
   Zero the SQE. `opcode = .ACCEPT`, `fd = listen_fd`, `addr` = the sockaddr
   pointer (or 0), `off` = **the address of** the `socklen_t` (or 0),
   `rw_flags = flags` (accept4 flags like `SOCK.CLOEXEC`), `len = 0`.
   *Tests:* `off == @intFromPtr(&alen)`, and nulls give `addr == 0`, `off == 0`.

2. **`ops.prepRecv`**, **`ops.prepSend`** in `src/ops.zig`
   ```zig
   // src/ops.zig
   pub fn prepRecv(sqe: *Sqe, fd: linux.fd_t, buf: []u8, flags: u32, user_data: u64) void
   pub fn prepSend(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, flags: u32, user_data: u64) void
   ```
   `addr = buf.ptr`, `len = buf.len`, `off = 0`, `rw_flags` = MSG flags.
   *Tests:* SEND with `MSG.NOSIGNAL` has `rw_flags == MSG.NOSIGNAL`.

3. **`ops.prepClose`** in `src/ops.zig`
   ```zig
   // src/ops.zig
   pub fn prepClose(sqe: *Sqe, fd: linux.fd_t, user_data: u64) void
   ```
   `opcode = .CLOSE`, `fd`, `user_data`. Everything else is 0.

4. **`echo.encode`** / **`echo.decode`** in `src/echo.zig`
   ```zig
   // src/echo.zig
   pub fn encode(op: Op, conn: u32) u64        // (conn << 8) | op
   pub fn decode(user_data: u64) Decoded       // Decoded = struct { op: Op, conn: u32 }
   ```
   *Tests:* `encode(.send, 7) == 0x0703`, `encode(.accept, 0) == 1`,
   `encode(.close, 0xFFFF_FFFF) == 0xFF_FFFF_FF04`, `decode(0x0702)` gives
   `.recv` / 7, round trip of `(.close, 123456)`.

5. **`EchoServer.init`** / **`EchoServer.deinit`** in `src/echo.zig`
   ```zig
   // src/echo.zig
   pub fn init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, opts: Options) Error!EchoServer
   pub fn deinit(self: *EchoServer) void
   ```
   `init`: allocate `conns` (`max_conns`), one `bufs` block of
   `max_conns * buf_size` bytes sliced into each `Conn.buf`, and `free_slots`
   holding every index. Submits nothing. `deinit`: synchronously
   close any fd still open in a non-free slot, then free everything.
   *Tests:* `std.testing.allocator` reports any leak, including after a
   failed test.

6. **`EchoServer.run`** in `src/echo.zig`
   ```zig
   // src/echo.zig
   pub fn run(self: *EchoServer, limits: RunLimits) Error!void
   ```
   Arm one ACCEPT (`user_data = encode(.accept, 0)`, flags `SOCK.CLOEXEC`).
   Then loop `submitAndWait(1)`, draining every ready CQE (copy, `cqeSeen`,
   `handle`), until `closed == limits.max_connections` (`null` = forever).

7. **`EchoServer.handle`** in `src/echo.zig`
   ```zig
   // src/echo.zig
   pub fn handle(self: *EchoServer, cqe: Cqe) Error!void
   ```
   The state machine from the Concept section:
   - **accept:** re-arm ACCEPT *first*. `res < 0`: ignore `ECONNABORTED`,
     `EINTR`, `EAGAIN`, `ENFILE`, `EMFILE`. Any other error is
     `error.AcceptFailed`. Otherwise pop a free slot. If there's none, close
     the fd synchronously and `rejected += 1`. Then `accepted += 1`,
     `active += 1`, post a RECV.
   - **recv:** `res <= 0` → CLOSE. Else `len = res`, `sent = 0`, SEND `buf[0..len]`.
   - **send:** `res < 0` → CLOSE. `sent += res`. If `sent < len`:
     `short_sends += 1` and SEND `buf[sent..len]`. Else `bytes_echoed += len`
     and RECV again.
   - **close:** slot back on `free_slots`, `state = .free`, `active -= 1`,
     `closed += 1`.
   - every SEND carries `MSG.NOSIGNAL`. Get SQEs with `ring.getSqeAuto()`.

   Edge cases the tests check:
   - `"hello, ring!"` gives accepted 1, closed 1, active 0, `bytes_echoed == 12`;
   - 200 messages of 1..97 bytes on one connection;
   - 8 concurrent clients × 50 messages (that needs ACCEPT re-armed);
   - 256 KiB through 4 KiB buffers, byte-exact, `bytes_echoed == 262144`;
   - a client that connects and closes silently (RECV `res = 0`), and one
     that resets (RECV `res = -ECONNRESET`): both get CLOSEd;
   - `max_conns = 2` with 6 sequential clients: 6 accepted, 0 rejected, 2
     free slots at the end;
   - every SEND SQE has `MSG.NOSIGNAL` (the observer).

> [!GOTCHA]
> **ACCEPT `off` is a pointer, CONNECT's is a value.** Both ops put an address
> length in `sqe.off` (the kernel calls it `addr2`), but ACCEPT needs a
> *pointer* to a `socklen_t` that the kernel writes back into (like
> `accept4(2)`'s `addrlen` in/out argument), while CONNECT (stage 07) takes
> the length itself. Mix them up, and ACCEPT dereferences "address 16" and
> completes with `-EFAULT`. The field test catches it first.

## Hints

### Hint 1 — Nudge: encode / decode

Shift `conn` left by 8 and OR in the op. Watch the types: `conn` is a `u32`,
and `conn << 8` in `u32` throws away its top 8 bits. That's what
`encode(.close, 0xFFFF_FFFF)` tests.

### Hint 2 — Approach: encode / decode

`encode`: `(@as(u64, conn) << 8) | @intFromEnum(op)`. `decode`: the low byte is
`@as(u8, @truncate(user_data))`, turned back into an `Op` with `@enumFromInt`.
`Op` is non-exhaustive (`_`), so any byte is a valid `Op`, and unknown ones fall
into `_` in a switch. The connection is `@truncate(user_data >> 8)` into a `u32`.

### Hint 3 — Near-solution: encode / decode

```zig
// src/echo.zig
pub fn encode(op: Op, conn: u32) u64 {
    return (@as(u64, conn) << 8) | @intFromEnum(op);
}

pub fn decode(user_data: u64) Decoded {
    return .{
        .op = @enumFromInt(@as(u8, @truncate(user_data))),
        .conn = // the next 32 bits
    };
}
```

### Hint 1 — Nudge: prepAccept / prepRecv / prepSend / prepClose

Reuse the `reset` helper from stage 05. Look at the cheat-sheet at the top of
`src/ops.zig`: the only twist is ACCEPT's `off`.

### Hint 2 — Approach: prepAccept / prepRecv / prepSend / prepClose

`@intFromPtr` works on optional pointers too, and `null` becomes 0. So
`sqe.addr = @intFromPtr(addr); sqe.off = @intFromPtr(addrlen);` covers both
the null and non-null cases of ACCEPT. RECV and SEND are READ and WRITE
without an offset, with the flags in `rw_flags`. CLOSE is just `reset`.

### Hint 3 — Near-solution: prepAccept / prepRecv / prepSend / prepClose

```zig
// src/ops.zig
pub fn prepAccept(sqe: *Sqe, listen_fd: linux.fd_t, addr: ?*linux.sockaddr, addrlen: ?*linux.socklen_t, flags: u32, user_data: u64) void {
    reset(sqe, .ACCEPT, listen_fd, user_data);
    sqe.addr = @intFromPtr(addr);
    sqe.off = @intFromPtr(addrlen); // a POINTER, the kernel writes the length back
    sqe.rw_flags = flags;
}

pub fn prepSend(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, flags: u32, user_data: u64) void {
    reset(sqe, .SEND, fd, user_data);
    // addr, len, rw_flags
}
```

### Hint 1 — Nudge: init / deinit

Three allocations, each paired with an `errdefer` free, so a failure halfway
through doesn't leak. `free_slots` is an *unmanaged* `std.ArrayList(u32)`: it
starts as `.empty`, and every method that can allocate takes `gpa`.

### Hint 2 — Approach: init / deinit

- `conns = try gpa.alloc(Conn, opts.max_conns)`, then `errdefer gpa.free(conns)`.
- `bufs = try gpa.alloc(u8, @as(usize, opts.max_conns) * opts.buf_size)`, then `errdefer`.
- `free_slots`: start from `.empty`, `try free_slots.ensureTotalCapacity(gpa, max_conns)`,
  then `errdefer free_slots.deinit(gpa)`.
- Initialise every `conns[i]` to `.{ .buf = bufs[i * buf_size ..][0..buf_size] }`
  (the other fields have defaults).
- Push the indices with `appendAssumeCapacity`. If you push them from high to
  low, `pop()` hands out slot 0 first, which makes logs easier to read.
  Because capacity is reserved up front, the `close` handler can push a slot
  back with `appendAssumeCapacity` and never fail.

`deinit`: loop over `conns`, `sys.close(c.fd)` where `c.state != .free and
c.fd >= 0`, then `free_slots.deinit(gpa)`, `gpa.free(bufs)`, `gpa.free(conns)`.

### Hint 3 — Near-solution: init / deinit

```zig
// src/echo.zig
    pub fn init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, opts: Options) Error!EchoServer {
        const conns = try gpa.alloc(Conn, opts.max_conns);
        errdefer gpa.free(conns);
        const bufs = try gpa.alloc(u8, @as(usize, opts.max_conns) * opts.buf_size);
        errdefer gpa.free(bufs);
        var free_slots: std.ArrayList(u32) = .empty;
        errdefer free_slots.deinit(gpa);
        try free_slots.ensureTotalCapacity(gpa, opts.max_conns);
        for (conns, 0..) |*c, i| c.* = .{ .buf = bufs[i * opts.buf_size ..][0..opts.buf_size] };
        // push max_conns-1 ... 0 with appendAssumeCapacity
        return .{ .gpa = gpa, .ring = ring, .listen_fd = listen_fd, .conns = conns, .bufs = bufs, .free_slots = free_slots };
    }
```

### Hint 1 — Nudge: run

`run` is short: arm, then "wait for at least one, drain them all" in a loop.
It's the same shape as `readBlocks` minus the refill step, because refilling
happens inside `handle`.

### Hint 2 — Approach: run

Write four small private helpers now, because `handle` needs them too:
`armAccept`, `startRecv(slot)`, `startSend(slot)`, `startClose(slot)`. Each one
sets `conn.state`, takes an SQE with `getSqeAuto`, and preps it with the
right `encode(...)`. Then `run` is: `try self.armAccept();` and
`while (limits.max_connections == null or self.closed < limits.max_connections.?)`
{ `submitAndWait(1)`; `while (peekCqe()) |p|` { copy, `cqeSeen`, `handle` } }.

### Hint 3 — Near-solution: run

```zig
// src/echo.zig
    pub fn run(self: *EchoServer, limits: RunLimits) Error!void {
        try self.armAccept();
        while (limits.max_connections == null or self.closed < limits.max_connections.?) {
            _ = try self.ring.submitAndWait(1);
            while (self.ring.peekCqe()) |cqe_ptr| {
                const cqe = cqe_ptr.*; // copy BEFORE releasing the slot
                self.ring.cqeSeen(cqe_ptr);
                try self.handle(cqe);
            }
        }
    }

    fn startSend(self: *EchoServer, slot: u32) Error!void {
        const c = &self.conns[slot];
        c.state = .writing;
        const sqe = try self.ring.getSqeAuto();
        ops.prepSend(sqe, c.fd, c.buf[c.sent..c.len], linux.MSG.NOSIGNAL, encode(.send, slot));
    }
```

### Hint 1 — Nudge: handle

`switch (decode(cqe.user_data).op)` with one arm per `Op`, plus `_ => {}` for
anything unknown. Inside each arm, `cqe.res` is an `i32` you read directly:
negative is `-errno`, non-negative is the result (a new fd for ACCEPT, a byte
count for RECV and SEND).

### Hint 2 — Approach: handle

- **accept:** `try self.armAccept()` before anything else. For `res < 0`, turn
  it into `linux.E` with `@enumFromInt(-cqe.res)` and switch:
  `.CONNABORTED, .INTR, .AGAIN, .NFILE, .MFILE => return`, else
  `error.AcceptFailed`. On success, `const fd: sys.fd_t = cqe.res;`, and
  `self.free_slots.pop() orelse { sys.close(fd); self.rejected += 1; return; }`.
  Fill in the conn (`fd`, `len = 0`, `sent = 0`), bump the counters, `startRecv`.
- **recv:** `if (cqe.res <= 0) return self.startClose(d.conn);` covers EOF and
  every error (ECONNRESET included). Don't special-case errors.
- **send:** `res < 0` → close. Otherwise `c.sent += @intCast(cqe.res)`, then
  either SEND the rest or count the echo and RECV again.
- **close:** ignore `res` (there's nothing useful to do if close fails).
  Reset the conn and `appendAssumeCapacity(d.conn)`.

### Hint 3 — Near-solution: handle

```zig
// src/echo.zig
    pub fn handle(self: *EchoServer, cqe: Cqe) Error!void {
        const d = decode(cqe.user_data);
        switch (d.op) {
            .accept => {
                try self.armAccept();
                if (cqe.res < 0) {
                    const e: linux.E = @enumFromInt(-cqe.res);
                    switch (e) {
                        .CONNABORTED, .INTR, .AGAIN, .NFILE, .MFILE => return,
                        else => return error.AcceptFailed,
                    }
                }
                const fd: sys.fd_t = cqe.res;
                const slot = self.free_slots.pop() orelse {
                    // no room: close synchronously, count it, return
                };
                // fill conns[slot], accepted += 1, active += 1, startRecv(slot)
            },
            .recv => {
                if (cqe.res <= 0) return self.startClose(d.conn);
                // len = res, sent = 0, startSend
            },
            .send => {
                if (cqe.res < 0) return self.startClose(d.conn);
                // sent += res; short? -> short_sends += 1, startSend; else bytes_echoed += len, startRecv
            },
            .close => {
                // state = .free, fd = -1, free_slots.appendAssumeCapacity(d.conn), active -= 1, closed += 1
            },
            _ => {},
        }
    }
```

> [!NOTE]
> `ENFILE`/`EMFILE` ("out of file descriptors") are on the ignore list so one
> bad moment doesn't kill the server. But since you re-arm immediately, a
> server that's truly out of fds will spin: ACCEPT fails at once, you re-arm,
> it fails again. Production servers back off (a TIMEOUT SQE, stage 08) or
> keep a spare fd to close-and-accept-and-close. Good enough for now. Just
> know the loop is there.

## Checkpoint

```terminal
$ ./quest test 06
Proxy Quest · 01-xray · stages 00..06 · docker (aarch64-linux-musl)

building test binaries...
  ...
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

Summary
  ✓ stage 00 — Zig 0.16 catch-up
  ✓ stage 01 — Hello, ring fd
  ✓ stage 02 — Mapping the rings
  ✓ stage 03 — First light: NOP
  ✓ stage 04 — Batching & pressure
  ✓ stage 05 — Real I/O: files & NVMe
  ✓ stage 06 — Echo on the ring

All stages up to 06 pass. Next: ./quest test 07
```

Before you start:

```terminal
── stage 06 — Echo on the ring ──
  ✗ user_data encoding
      TODO(stage 06): echo.encode: (conn << 8) | op
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.
```

Forget `MSG.NOSIGNAL` and the observer catches it in every server test:

```terminal
  ✗ echo one message
      1 of 1 SEND SQEs were published without MSG.NOSIGNAL in rw_flags. Writing to a socket whose peer is gone then raises SIGPIPE, which kills the whole process
  ✗ echo 200 messages on one connection
      200 of 200 SEND SQEs were published without MSG.NOSIGNAL in rw_flags. Writing to a socket whose peer is gone then raises SIGPIPE, which kills the whole process
```

Forget to re-arm ACCEPT, and the single-client tests still pass. Then the
8-client test hangs until the watchdog fires:

```terminal
  ✓ echo one message
  ✓ echo 200 messages on one connection
  ✗ 8 concurrent clients
      client: waiting for the echo of message 0 (100 bytes) failed: Timeout
      ...
      TIMEOUT: still running after 15s.
      8 concurrent clients hung: keep exactly one ACCEPT armed (re-arm it on every ACCEPT completion)
```

Now talk to it. In one terminal:

```terminal
$ ./quest run -- echo --listen :9000
echo listening on 0.0.0.0:9000
```

In another (`./quest run` publishes the `--listen` port to your Mac):

```terminal
$ (printf 'hello, ring!\n'; sleep 0.5) | nc 127.0.0.1 9000
hello, ring!
```

Or type interactively with `nc localhost 9000`: every line comes straight
back. We also pushed 1 MiB of random bytes through it from the Mac with a
small Python client (send on one thread, receive on another): `1048576 True
5.5 ms`, every byte intact, through Docker's port forwarder.

> [!NOTE]
> On macOS, `printf ... | nc -w 1 host port` can hang up before the echo
> arrives, so you see nothing. Keep stdin open a moment (`sleep`) or use `nc`
> interactively. Inside `./quest shell`, busybox `nc` behaves the same way.

## Stretch goal

1. **Generations in user_data.** Add a `gen: u24` to `Conn`, bump it on
   every CLOSE, and put it in bits 40..63. In `handle`, drop any CQE whose
   generation doesn't match the slot's. It's not needed while you keep one op
   per connection, but it's the standard defence against stale completions
   in stage 07 and beyond.
2. **Force a short send.** Set `SO_SNDBUF` to 4096 on each accepted socket
   (a plain `setsockopt` is fine), raise `buf_size` to 64 KiB, and have a
   client that sends 1 MiB but reads slowly. Print `short_sends` at the
   end. Does it move?
3. **Multishot ACCEPT.** `IORING_ACCEPT_MULTISHOT` (kernel 5.19+, in
   `sqe.ioprio`) arms one ACCEPT that posts a CQE per connection while
   `IORING_CQE_F_MORE` is set in `cqe.flags`. Re-arm only when `F_MORE`
   disappears. Count your SQEs before and after.
4. **Skip the doomed first try.** For a RECV you *know* will find no data,
   `IORING_RECVSEND_POLL_FIRST` (in `sqe.ioprio`) skips the non-blocking
   attempt and goes straight to arming poll. Measure with many idle
   connections.

## Further reading

- **Man pages:** `io_uring_enter(2)` (`IORING_OP_ACCEPT`, `_RECV`, `_SEND`,
  `_CLOSE`; the `IORING_FEAT_FAST_POLL` note is in `io_uring_setup(2)`),
  `io_uring_prep_accept(3)`, `io_uring_prep_recv(3)`, `io_uring_prep_send(3)`,
  `io_uring_prep_close(3)`, `accept4(2)`, `send(2)` (`MSG_NOSIGNAL`,
  `EPIPE`), `recv(2)`, `socket(7)` (`SO_SNDBUF`), `tcp(7)` (`tcp_wmem`),
  `signal(7)` (default action of SIGPIPE).
- **io_uring, sockets:** `io_uring/net.c` (`io_accept`, `io_recv`, `io_send`:
  look for `MSG_DONTWAIT` and `O_NONBLOCK` under `IO_URING_F_NONBLOCK`);
  `io_uring/poll.c` (`io_arm_poll_handler`, `io_poll_wake`: FAST_POLL);
  `io_uring/openclose.c` (`io_close`).
- **Networking:** `net/core/stream.c` (`sk_stream_error`, where SIGPIPE is
  sent); `net/ipv4/tcp.c` (`tcp_sendmsg_locked`, where short sends come from).
- **Background:** Jens Axboe, *Efficient IO with io_uring* (kernel.dk/io_uring.pdf);
  the liburing wiki, "io_uring and networking in 2023"
  (github.com/axboe/liburing/wiki), on multishot and the networking roadmap.
