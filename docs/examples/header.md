# Decode a two-byte length

Save as `length.ny`. A packet starts with a two-byte unsigned length, most significant byte first. The transport delivers the two bytes separately.

```nylon
import std.io

fn length(high: u8, low: u8): u32 {
    let upper = high as u32
    let lower = low as u32
    upper * 256u32 + lower
}

fn main(): i32 {
    let bytes = length(1u8, 2u8)
    io.print(f"Payload: {bytes} bytes\n")
    if length(0u8, 0u8) != 0u32 { return 1 }
    if length(255u8, 255u8) != 65535u32 { return 1 }
    if bytes != 258u32 { return 1 }
    0
}
```

```sh
nylon run length.ny
```

```text
Payload: 258 bytes
```

The first byte counts groups of 256. Widening before multiplication keeps every intermediate result in range. Reversing the input bytes produces 513. The zero and maximum tests would both miss that mistake because their two bytes are identical.

The decoded number is a claim from the sender. Verify that the payload contains that many bytes before reading it. A valid header can still precede a truncated packet.

[Examples](README.md) · [Review a buffer boundary](../guides/unsafe.md)
