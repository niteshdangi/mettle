# Validate a port number

Save as `port.ny`. This command accepts one destination port in the range 1 through 65535. It rejects zero because this application needs a specific remote service.

```nylon
import core.num
import core.text.Text
import std.io

enum PortError {
    InvalidInteger
    OutsideRange
}

fn port(read text: Text): u16 throws PortError {
    let n = match capture num.parse<i64>(text) {
        success(value) => value,
        failure(_) => { throw PortError.InvalidInteger }
    }
    if n < 1i64 || n > 65535i64 {
        throw PortError.OutsideRange
    }
    n as u16
}

fn main(): i32 {
    let args = std.env.args_os()
    if args.len() != 2usize {
        io.eprint("Usage: port NUMBER\n")
        return 2
    }
    let text = match take args[1usize].to_str() {
        present(value) => value,
        none => { io.eprint("Expected text.\n"); return 2 }
    }
    match take capture port(text) {
        success(n) => { io.print(f"{n}\n"); 0 },
        failure(PortError.InvalidInteger) => {
            io.eprint("Expected a signed 64-bit integer.\n")
            2
        },
        failure(PortError.OutsideRange) => {
            io.eprint("Choose a port from 1 through 65535.\n")
            2
        }
    }
}
```

```sh
nylon build port.ny -o port
./port 443
./port 65536
echo "$?"
```

The first invocation prints `443`. The second reports the allowed range on standard error. The shell prints `2` for its status. Input too large for `i64` fails in the parser. A value that fits in `i64` but falls outside the port range reaches the second check.

Narrowing first would turn 65537 into 1. The range check must precede `as u16`.

[Conversions](../reference/types.md#inference-and-casts) · [Examples](README.md)
