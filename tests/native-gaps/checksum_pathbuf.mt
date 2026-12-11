// expect: len=14 sum=1428 len=36 sum=3438 sum=ok
import std.io
import std.fs
import std.path.{ Path, PathBuf, path_from_text }
import alloc.vec.List

fn wrap<T>(take result: Outcome<T, io.Error>, read path: Path): T throws io.Error {
    match take result {
        success(value) => take value,
        failure(issue) => { throw issue }
    }
}

fn digest(read root: Path, read files: List<PathBuf>): Unit throws io.Error {
    for relative in files.as_slice() {
        let input = root.join(relative)
        let bytes = try wrap(take capture fs.read_bytes(input), input.as_path())
        var sum = 0u64
        for b in bytes.as_slice() { sum += b as u64 }
        io.print(f"len={bytes.len()} sum={sum} ")
    }
}

fn main(): i32 {
    let _ = capture fs.write(path_from_text("/tmp/ng_a.txt"), b"alpha contents")
    let _ = capture fs.write(path_from_text("/tmp/ng_b.txt"), b"bravo, a little longer contents here")
    var files = List<PathBuf>()
    files.push(path_from_text("ng_a.txt").to_path_buf())
    files.push(path_from_text("ng_b.txt").to_path_buf())
    match capture digest(path_from_text("/tmp"), files) {
        success(_) => io.print("sum=ok\n"),
        failure(_) => io.print("failed\n")
    }
    0
}
