# Find a value in a settings file

Save as `settings.ny`. This reader accepts one `key=value` per line, skips blank lines and prints the first `endpoint` value. It stops at the first match. It does not validate later lines.

```nylon
import core.iter.Iterator
import std.io
import std.path

fn main(): i32 {
    let args = std.env.args_os()
    if args.len() != 2usize {
        io.eprint("Usage: settings FILE\n")
        return 2
    }
    let file = path.path_from_os_str(args[1usize].as_os_str())
    let content = match take capture std.fs.read_to_string(file) {
        success(s) => s,
        failure(_) => { io.eprint("Cannot read settings as text.\n"); return 1 }
    }
    var lines = content.as_text().lines()
    var number = 0usize
    loop {
        let present(raw) = lines.next() else { break }
        let line = raw.trim()
        number += 1usize
        if line.len() == 0usize { continue }
        let present((key, rest)) = line.split_once("=") else {
            io.eprint(f"Missing = on line {number}.\n")
            return 2
        }
        if key.trim().len() == 0usize {
            io.eprint(f"Empty key on line {number}.\n")
            return 2
        }
        if key.trim() == "endpoint" {
            let value = rest.trim()
            io.print(f"{value}\n")
            return 0
        }
    }
    io.eprint("Missing endpoint.\n")
    1
}
```

In a scratch directory, create a file with an equals sign inside the value.

```sh
printf 'retries=3\nendpoint = /search?q=tea\n' > service.conf
nylon run settings.ny -- service.conf
```

Expect `/search?q=tea`. `split_once` preserves everything after the first equals sign. `endpoint=` produces a blank line and status zero. Removing the entry produces a diagnostic and status one.

The path stays in the operating system’s native representation. The contents must be valid UTF-8. The program keeps the file’s string alive until it has finished using the line and field views.

[Text and borrowing](../book/text.md) · [Examples](README.md)
