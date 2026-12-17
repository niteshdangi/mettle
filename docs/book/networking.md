# Network connections

A receipt sent over TCP arrives as a stream of bytes. The receiver needs a rule for deciding where a message ends. For this first exchange, agree on exactly three bytes.

```nylon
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
    if bytes[0usize] == 110u8 && bytes[1usize] == 101u8 &&
       bytes[2usize] == 116u8 { 0 } else { 1 }
}

fn main(): i32 {
    match take capture exchange() {
        success(status) => status,
        failure(_) => 2
    }
}
```

The listener binds to the loopback address, keeping the exchange on this machine. Port zero lets the operating system choose an available port. Ask for `local_addr()` after binding to find the address the client should use.

The client connects before the call to `accept`. Reversing those calls would leave this single thread waiting for a connection it hasn’t made yet.

## Why read exactly three bytes?

TCP can split a write across reads. `read_exact` keeps reading until the buffer is full or an error occurs. The numbers 110, 101 and 116 are the byte values of `n`, `e` and `t`.

If the client writes only two bytes and keeps the connection open, the server can wait indefinitely for the third. A variable-length protocol needs a boundary such as a newline or a length field. Set a maximum length before allocating space for a peer’s message.

[Loopback tests](../../tests/library/std/i13_net_bind_connect.ny)

Reference · [Optionals, outcomes and propagation](../reference/errors.md)

---

[← Reading and writing files](files.md) · [Contents](README.md) · [Threads and shared state →](threads.md)
