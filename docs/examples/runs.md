# Count consecutive events

Save as `runs.ny`. The input contains one integer event code per line. Each output row describes a consecutive run of the same code.

```nylon
import core.num
import std.io

fn main(): i32 {
    let input = io.stdin()
    var current = 0
    var count = 0usize
    loop {
        var line = alloc.string.new()
        let bytes = match take capture input.read_line(mut line) {
            success(n) => n,
            failure(_) => { io.eprint("Read failed.\n"); return 1 }
        }
        if bytes == 0usize { break }
        let code = match capture num.parse<i32>(line.as_text().trim()) {
            success(n) => n,
            failure(_) => { io.eprint("Expected an integer.\n"); return 2 }
        }
        if count > 0usize && code != current {
            io.print(f"{current} {count}\n")
            count = 0usize
        }
        current = code
        count += 1usize
    }
    if count > 0usize {
        io.print(f"{current} {count}\n")
    }
    0
}
```

```sh
nylon build runs.ny -o runs
printf '0\n0\n7\n0\n0\n0\n' | ./runs
```

```text
0 2
7 1
0 3
```

Zero is a valid event. A count of zero means there is no pending run. The final run needs its own print because there's no subsequent change of code to trigger it.

Memory use depends on the longest input line. A bad line stops processing with status 2. Earlier rows may already have been written. Use a [temporary output file](../guides/pipelines.md) if partial results are unacceptable.

[Examples](README.md)
