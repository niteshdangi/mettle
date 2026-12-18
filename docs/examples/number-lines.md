# Number nonblank lines

Save as `number.ny`. A line containing only spaces still counts toward the input line number. The output omits that line.

```nylon
import std.io

fn main(): i32 {
    let input = io.stdin()
    var number = 0usize
    loop {
        var line = alloc.string.new()
        let bytes = match take capture input.read_line(mut line) {
            success(n) => n,
            failure(_) => {
                io.eprint(f"Read failed after {number} lines.\n")
                return 1
            }
        }
        if bytes == 0usize { break }
        number += 1
        let text = line.as_text().trim()
        if text.len() == 0usize { continue }
        io.print(f"{number}  {text}\n")
    }
    0
}
```

```sh
nylon build number.ny -o number
printf '  tea\n   \ncoffee' | ./number
```

```text
1  tea
3  coffee
```

The final line has no newline. The read that returns `coffee` still reports six bytes. Only the following read returns zero. The loop creates a fresh string each time because `read_line` appends to its destination.

To number only the lines you print, move `number += 1` below the empty-line check. The second output line will then start with 2.

[Process files safely](../guides/pipelines.md) · [Examples](README.md)
