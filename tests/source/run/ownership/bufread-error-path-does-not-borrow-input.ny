import std.io.Error

interface Buffer {
    mut fn fill(): read [u8] from self throws Error;
}

type EmptyBuffer {}
extend EmptyBuffer implements Buffer {
    mut fn fill(): read [u8] from self throws Error { "".as_bytes() }
}

fn read_from(mut input: any Buffer): Unit throws Error {
    let _ = try input.fill()
}

fn run(): i32 throws Error {
    var input = EmptyBuffer()
    try read_from(mut input)
    0
}

fn main(): i32 {
    match take capture run() {
        success(code) => code,
        failure(_) => 1
    }
}
