# Network connections

A receipt sent over TCP arrives as a stream of bytes. The receiver needs a rule for deciding where a message ends. For this first exchange, agree on exactly three bytes.

```nylon
import std.io
import std.io.{Error, Reader, Writer}
import std.net.{TcpListener, TcpStream}

fn exchange(): i32 throws Error {
    var listener = try TcpListener.bind(
        std.net.socket_addr(std.net.localhost(), 0u16)
    )
    let address = try listener.local_addr()
    var client = try TcpStream.connect(address)
    var accepted = try listener.accept()
    var server = accepted.0

    try client.write_all("net".as_bytes())
    var bytes = [0u8; 3]
    try server.read_exact(bytes)
    let first = bytes[0usize]
    let second = bytes[1usize]
    let third = bytes[2usize]
    io.print(f"Received bytes: {first}, {second}, {third}\n")
    0
}

fn main(): i32 {
    match take capture exchange() {
        success(status) => status,
        failure(_) => { io.eprint("Loopback exchange failed.\n"); 1 }
    }
}
```

The listener binds to the loopback address, keeping the exchange on this machine. Port zero lets the operating system choose an available port. Ask for `local_addr()` after binding to find the address the client should use.

The client connects before the call to `accept`. Reversing those calls would leave this single thread waiting for a connection it hasn’t made yet.

## Why read exactly three bytes?

TCP can split a write across reads. `read_exact` keeps reading until the buffer is full or an error occurs. The numbers 110, 101 and 116 are the byte values of `n`, `e` and `t`.

If the client writes only two bytes and keeps the connection open, the server can wait indefinitely for the third. A variable-length protocol needs a boundary such as a newline or a length field. Set a maximum length before allocating space for a peer’s message.

[Loopback tests](../../tests/library/std/i13_net_bind_connect.ny)

## Where does the next booking start?

The [booking desk](desk.md) reads one number per line. Keep that rule on a TCP connection. A client sends the two requests `12\n` and `3\n`. The table shows one possible sequence of reads.

| Bytes just received | Complete requests to process | Bytes to keep |
| --- | --- | --- |
| `1` | None | `1` |
| `2\n3` | `12` | `3` |
| `\n` | `3` | Empty |

Parsing each read as an integer would turn the first request into a booking for one. Clearing the buffer after the first newline would lose the beginning of the second request.

Keep the unconsumed suffix between reads. After each read, look for a newline, parse everything before it, consume the delimiter and repeat while another complete line remains. Work in bytes until you have a complete line. A read can end in the middle of a UTF-8 character.

## Decide when to give up

For a simple wire format, allow one to ten ASCII digits followed by a newline. Reject an eleventh digit immediately. Ten digits alone don’t guarantee that the value fits in `i32`, so keep the numeric range check too. A connection that closes halfway through a request has supplied an incomplete message. Discard that last fragment.

A size limit protects memory. A client can still send one digit and then wait forever. The [echo project](echo.md) places a time limit on the exchange. For a long-running server, start a deadline when the first byte of a request arrives. Resetting it for every byte lets a slow sender keep a request open.

---

[← Project · Process a booking list](desk.md) · [Contents](README.md) · [Threads and shared state →](threads.md)
