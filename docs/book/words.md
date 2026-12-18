# Project · Count words in a file

Build a command that takes one path and prints a word count. Decide first what counts as a word. Here, any run of non-whitespace characters counts once, so `red,blue` is one word.

Save this as `words.ny`.

```nylon
import std.io
import std.io.Error
import std.path
import core.iter.Iterator

fn run(): i32 throws Error {
    let args = std.env.args_os()
    if args.len() != 2usize {
        io.eprint("Usage: words FILE\n")
        return 2
    }
    let file = path.path_from_os_str(args[1usize].as_os_str())
    let content = try std.fs.read_to_string(file)
    let words = content.as_text().split_whitespace().count()
    io.print(f"{words}\n")
    0
}

fn main(): i32 {
    match take capture run() {
        success(status) => status,
        failure(_) => {
            io.eprint("Could not read the file as text.\n")
            1
        }
    }
}
```

Create a fresh `notes.txt` with these two lines.

```text
red,blue   green
  green
```

Run `nylon run words.ny -- notes.txt`. The separator passes `notes.txt` to the program. Argument zero is the program name. The length check makes it safe to read argument one.

The answer is 3. The path stays in the operating system’s representation. Only the file contents need to be text. The string owns those contents while the iterator borrows them. Counting consumes the iterator without collecting a list of words.

## Check the boundaries

| Input | Expected result |
| --- | --- |
| Empty file | 0 |
| Spaces and tabs only | 0 |
| Two lines with the same word | 2 |
| No path | Usage message |
| Missing file | Read error |

Try accepting several paths. Keep a running total and print it only after every read succeeds. Put each read in a helper that returns a count so the previous file’s contents can be released before opening the next one.

Redirect standard output with `nylon run words.ny -- notes.txt > count.txt` in a scratch directory. The file receives just the number. A missing input sends a diagnostic to standard error and leaves the redirected file empty.

## From counting words to processing requests

Try counting the words in a file containing `3`, `2` and `1` on separate lines. The answer is three. Replace the middle line with a blank line. The answer becomes two. Whitespace splitting deliberately throws away the distinction between an empty line and extra spacing.

That’s a problem for a booking clerk who needs to correct a particular row. The [next project](desk.md) reads a line at a time and retains the original line numbers, including a blank line that needs fixing.

---

[← Reading and writing files](files.md) · [Contents](README.md) · [Project · Process a booking list →](desk.md)
