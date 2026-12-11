// expect: got=5 hello
import std.io
import std.io.{ BufRead, Cursor }

fn main(): i32 {
    var reader = io.buf_reader(Cursor.new(b"hello"))
    match capture reader.fill_buf() {
        success(bytes) => io.print(f"got={bytes.len()} {core.text.from_utf8(bytes).or_panic()}\n"),
        failure(_) => io.print("failed\n")
    }
    0
}
