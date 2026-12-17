// expect: to_vec len=2 first=2 second=3 b=101
import std.io
import alloc.vec.List

fn main(): i32 {
    var nested = List<List<u8>>()
    nested.push(b"ab".to_vec())
    nested.push(b"cde".to_vec())
    let copied = nested.as_slice().to_vec()
    nested.clear()
    io.print(f"to_vec len={copied.len()} first={copied[0usize].len()} second={copied[1usize].len()} b={copied[1usize][2usize]}\n")
    0
}
