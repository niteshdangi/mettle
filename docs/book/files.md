# Reading and writing files

The desk needs a record of the last booking after the process exits. Start with a round trip. Write a short receipt, read it back and check that the newline survived.

Run this example in a scratch directory. `std.fs.write` replaces the contents of `receipt.txt` if it already exists.

```nylon
import std.io
import std.io.Error
import std.path.path_from_text

fn receipt(): i32 throws Error {
    let file = path_from_text("receipt.txt")
    try std.fs.write(file, "Studio 4\n".as_bytes())
    let saved = try std.fs.read_to_string(file)
    let receipt_text = saved.as_text()
    io.print(f"Read back: {receipt_text}")
    if receipt_text != "Studio 4\n" {
        io.eprint("The saved receipt differs from the original.\n")
        return 1
    }
    0
}

fn main(): i32 {
    match take capture receipt() {
        success(status) => status,
        failure(_) => { io.eprint("Could not save or read receipt.txt.\n"); 2 }
    }
}
```

The relative path starts at the process’s working directory. The write takes a sequence of bytes. Reading as a string asks the library to interpret the contents as UTF-8. For a file that could contain arbitrary bytes, use ``try std.fs.`read`(file)`` instead.

## Separating a mismatch from an I/O failure

Change just the comparison to `"Studio 5\n"`. The program can still open and read the file. It returns 1 because the contents differ. If the write or read itself fails, `try` propagates the error and `main` returns 2.

A mismatch means the read completed. An I/O error means the comparison could never run. Here both I/O operations share one diagnostic. If callers need to retry only the failed operation, capture the write and read separately.

[File operations](../../library/std/fs.ny)

---

[← Checking and building a project](tools.md) · [Contents](README.md) · [Project · Count words in a file →](words.md)
