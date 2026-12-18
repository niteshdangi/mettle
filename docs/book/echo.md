# Project · Serve four TCP clients

Build a local echo service and its clients in one program. Each client sends a different byte and checks that the same byte comes back. A server that replies to the wrong socket will fail this check even if it sends exactly four bytes.

## Define the exchange

Start `echo.ny` with the following functions. The listener belongs to the server. Each client needs only the address. The server handles one connection at a time while the clients can all make progress independently.

```nylon
import std.task
import std.net.{AsyncTcpListener, SocketAddr}
import std.io
import std.time.from_millis

async fn echo(take listener: AsyncTcpListener, count: i32): i32 {
    var served = 0
    while served < count {
        let accepted = await listener.accept()
        let pair = match take accepted {
            success(value) => value,
            failure(_) => { io.eprint("Accept failed.\n"); return 1 }
        }
        let stream = pair.0
        var buffer = [0u8; 32]
        let received = await stream.read_some(buffer)
        let size = match take received {
            success(value) => value,
            failure(_) => { io.eprint("Server read failed.\n"); return 1 }
        }
        if size == 0usize { io.eprint("Client disconnected.\n"); return 1 }
        let sent = await stream.write_all(buffer.split_at(size).0)
        match take sent {
            success(_) => {},
            failure(_) => { io.eprint("Server write failed.\n"); return 1 }
        }
        served += 1
    }
    0
}

async fn client(addr: SocketAddr, value: u8): i32 {
    let connected = await std.net.async_tcp_connect(addr)
    let stream = match take connected {
        success(value) => value,
        failure(_) => { io.eprint("Connect failed.\n"); return 1 }
    }
    var bytes = [value; 1]
    let sent = await stream.write_all(bytes)
    match take sent {
        success(_) => {},
        failure(_) => { io.eprint("Client write failed.\n"); return 1 }
    }
    var reply = [0u8; 1]
    let received = await stream.read_some(reply)
    let size = match take received {
        success(value) => value,
        failure(_) => { io.eprint("Client read failed.\n"); return 1 }
    }
    if size != 1usize || reply[0usize] != value { io.eprint("Incorrect reply.\n"); return 1 }
    0
}
```

`read_some` tells us how much of the buffer contains received data. Sending the entire array would append padding. The client checks the length before indexing. A zero-length read on this nonempty buffer means the peer closed its sending side.

## Schedule both ends

Append this entry point. Binding to port zero lets the operating system pick an available port. Ask for the resulting address before moving the listener into the server.

```nylon
fn completed(take handle: task.JoinHandle<i32>): bool {
    match take capture handle.join() {
        success(status) => status == 0,
        failure(_) => { io.eprint("Task failed to join.\n"); false }
    }
}

fn main(): i32 {
    let bound = capture std.net.async_tcp_listen(
        std.net.socket_addr(std.net.localhost(), 0u16)
    )
    var listener = match take bound {
        success(value) => value,
        failure(_) => { io.eprint("Could not bind listener.\n"); return 1 }
    }
    let address = match take capture listener.local_addr() {
        success(value) => value,
        failure(_) => { io.eprint("Could not read local address.\n"); return 1 }
    }
    let executor = task.executor()
    let server = executor.spawn(echo(take listener, 4))
    let first = executor.spawn(client(address, 31u8))
    let second = executor.spawn(client(address, 47u8))
    let third = executor.spawn(client(address, 83u8))
    let fourth = executor.spawn(client(address, 109u8))
    var ticks = 0
    while !(server.is_finished() && first.is_finished() && second.is_finished() &&
            third.is_finished() && fourth.is_finished()) {
        if ticks == 50 {
            server.abort()
            first.abort()
            second.abort()
            third.abort()
            fourth.abort()
            io.eprint("Timed out waiting for the exchange.\n")
            return 1
        }
        let tick = executor.spawn(task.sleep(from_millis(100u64)))
        match take capture tick.join() {
            success(_) => {},
            failure(_) => { io.eprint("Timer failed.\n"); return 1 }
        }
        ticks += 1
    }
    let served = completed(take server)
    let a = completed(take first)
    let b = completed(take second)
    let c = completed(take third)
    let d = completed(take fourth)
    if !(served && a && b && c && d) { return 1 }
    io.print("Four replies verified.\n")
    0
}
```

Run `nylon run echo.ny`. Expect `Four replies verified.` Each worker reports its own error to standard error and returns one on failure. Joining a task can also fail before it produces a result. `completed` checks both cases.

## Why join the timer?

Imagine one client fails to connect. Three clients finish, but the server is still waiting for a fourth connection. Waiting for every task to finish would leave the program stuck there.

Joining a timer drives the [same executor](../../library/std/task.ny) as the network tasks. After each 100 ms tick, the caller checks whether all five workers finished. After 50 ticks it cancels outstanding work. This gives the exchange roughly five seconds, plus scheduling overhead. It also adds up to one tick of delay to a successful run. A timer can interrupt a wait for socket readiness only if the tasks yield control.

## Try two failures

1. Change the client comparison from `!= value` to `== value`. A correct reply now produces `Incorrect reply.` Restore the comparison.
2. Change `echo(take listener, 4)` to `echo(take listener, 5)`. Leave the four clients alone. Expect the timeout message and a nonzero exit status.

The server accepts one connection at a time. A silent client can delay every later connection until the whole exchange times out. A service that stays up needs a separate deadline for each connection. The [timer example](../../tests/library/std/async_net_echo.ny) shows how to poll a timer alongside a socket operation.

---

[← Task scopes and cancellation](tasks.md) · [Contents](README.md) · [Constant evaluation →](constants.md)
