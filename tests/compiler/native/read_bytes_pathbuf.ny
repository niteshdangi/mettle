// expect: path sum=1428 pathbuf sum=1428
import std.io
import std.fs
import std.path.{ Path, PathBuf, path_from_text }

fn sum_of(read bytes: [u8]): u64 {
    var sum = 0u64
    for b in bytes { sum += b as u64 }
    sum
}

fn main(): i32 {
    let _ = capture fs.write(path_from_text("/tmp/ng_rb.txt"), b"alpha contents")
    let path = path_from_text("/tmp/ng_rb.txt")
    match capture fs.read_bytes(path) {
        success(bytes) => io.print(f"path sum={sum_of(bytes.as_slice())} "),
        failure(_) => io.print("failed ")
    }
    let owned = path.to_path_buf()
    match capture fs.read_bytes(owned) {
        success(bytes) => io.print(f"pathbuf sum={sum_of(bytes.as_slice())}\n"),
        failure(_) => io.print("failed\n")
    }
    0
}
