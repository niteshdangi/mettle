# Project · Process a booking list

Four seats remain. Three requests arrive in order, for three people, two people and one person. If you stop at the first group that won’t fit, you’ll leave a seat empty. If you add up the requests first, you lose the information needed to decide who gets in.

Build a command that reads one group size per line and produces a report you can give to the person at the door. Use the two packages from [Packages and dependencies](packages.md). Keep the library and both manifests. Replace `desk/src/main.ny` with the three pieces below, in order.

## Decide what a bad line means

A group of five is a valid request even if the room has four seats. The report should show that the group is waiting. An entry like `five` could be a typing mistake. Issuing tickets to later groups before someone corrects the mistake could change who gets in.

We’ll validate the whole list before printing any decisions. For a workshop, holding one integer per request is a small price for preserving the order.

```nylon,snippet
import booking
import alloc.vec.List
import core.num
import core.text.Text
import std.io

fn group_size(read line: Text): i32? {
    match capture num.parse<i32>(line.trim()) {
        success(n) => if n > 0 { present(n) } else { none },
        failure(_) => none
    }
}
```

The helper borrows a line and returns an owned integer on success. It treats a blank line, a negative number and a number outside the range of `i32` alike. The caller can give the reader the same repair instruction for all three.

## Walk the list once

```nylon,snippet
fn report(capacity: i32, read requests: [i32]): Unit {
    var free = capacity
    var i = 0usize
    io.print("request,group,decision,remaining\n")
    while i < requests.len() {
        let group = requests[i]
        let admitted = booking.admit(free, group)
        free -= admitted
        i += 1
        if admitted == 0 {
            io.print(f"{i},{group},waiting,{free}\n")
        } else {
            io.print(f"{i},{group},accepted,{free}\n")
        }
    }
}
```

Before each iteration, `free` equals the initial capacity minus the sum of all earlier admissions. The library returns either zero or a positive count no greater than `free`. Subtracting that result preserves the rule. Even a group of 2,147,483,647 can’t make the remaining count negative.

The index starts at zero for the slice. Incrementing it just before printing gives the first request the same number as its line in the input.

## Read until the end of the file

```nylon,snippet
fn main(): i32 {
    let input = io.stdin()
    var requests = List<i32>()
    loop {
        var line = alloc.string.new()
        let number = requests.len() + 1usize
        let size = match take capture input.read_line(mut line) {
            success(n) => n,
            failure(_) => {
                io.eprint(f"Could not read line {number}.\n")
                return 1
            }
        }
        if size == 0usize { break }
        match take group_size(line.as_text()) {
            present(n) => requests.push(n),
            none => {
                io.eprint(f"Line {number}: enter a positive 32-bit integer.\n")
                return 2
            }
        }
    }
    report(4, requests.as_slice())
    0
}
```

The input string goes out of scope at the end of each iteration. Keeping a list of borrowed lines would require those strings to stay alive. Parsing immediately lets us discard each string. Only the integers survive until `report` borrows the completed list.

## Run a shift

From `workshop/`, build the program once. Use fresh filenames for the input and output. Shell redirection replaces an existing file.

```sh
nylon build desk -o admit
printf '3\n2\n1\n' > requests.txt
./admit < requests.txt > door.csv
cat door.csv
```

```text
request,group,decision,remaining
1,3,accepted,1
2,2,waiting,1
3,1,accepted,0
```

The second group keeps its place on the waiting list. The third group takes the last seat. Every run starts with four seats. To add a request, append it to the original list and regenerate the report from the beginning.

## Protect yesterday’s report

Try `printf '3\ntwo\n1\n' | ./admit`. The message identifies line 2. Standard output stays empty. Even so, redirecting directly to `door.csv` would erase the previous report because the shell opens the destination before starting the program.

Write to a separate file in the same directory and replace the published report only after success. Use this in a directory you control with a single writer.

```sh
./admit < requests.txt > door.next.csv && mv door.next.csv door.csv
```

Put `two` in the second line of `requests.txt` and repeat the command. The old `door.csv` should still have all three rows. Correct the line to `1` and try again. Now the second group takes the last seat and the third waits.

## Test the part that changed

Append this test to `desk/src/main.ny`. Run `nylon test desk` from `workshop/`. Keep the tests for `admit` in the library.

```nylon,snippet
@test
fn submitted_sizes(): Unit {
    match take group_size(" 3\n") {
        present(n) => assert(n == 3, "preserve the requested size"),
        none => assert(false, "allow surrounding whitespace")
    }
    match take group_size("0") {
        present(_) => assert(false, "reject an empty group"),
        none => {}
    }
}
```

The two tests answer different questions. The desk decides whether a line is a request. The library decides whether a request fits. To check the whole command, compare the three rows above with its output, then try these cases.

| Input lines | Expected behavior |
| --- | --- |
| Empty file | Header only |
| `4`, `1` | Exact fit, then one waiting |
| `5`, `4` | One waiting, then an exact fit |
| `3`, blank line, `1` | Diagnostic on line 2, no report |
| `2147483648` | Diagnostic on line 1, no report |

## When two people run the desk

Two copies of this command can each produce a perfectly consistent report from different input files. Both could promise the last seat. Replacing a file protects readers from seeing half a report. It doesn’t coordinate two people making decisions.

The [threads chapter](threads.md) puts both desks in one process and gives them one shared seat count. The [networking chapter](networking.md) starts with a different problem. When a request arrives over a connection, how does the desk know it has received a whole message?

---

[← Project · Count words in a file](words.md) · [Contents](README.md) · [Network connections →](networking.md)
