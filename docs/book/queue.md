# Project · Manage a task list

As you set up a workshop, record what you’ll need to undo. After unlocking the room, enter `Lock the room`. After opening the windows, enter `Close the windows`. When it’s time to leave, the most recent job comes first.

Save this as `closing.ny` and run `nylon run closing.ny`. Enter one job per line. Type `/done` to complete the newest job or `/quit` to leave. The list lives in memory for this session.

```nylon
import std.io
import alloc.string.String
import alloc.vec.List

fn main(): i32 {
    let input = io.stdin()
    var pending = List<String>()
    loop {
        let count = pending.len()
        io.print(f"{count} pending. Enter a job, /done or /quit.\n")
        var line = alloc.string.new()
        let size = match take capture input.read_line(mut line) {
            success(n) => n,
            failure(_) => { io.eprint("Could not read a job.\n"); return 1 }
        }
        if size == 0usize { break }
        let command = line.as_text().trim()
        if command == "/quit" { break }
        if command == "/done" {
            match take pending.pop() {
                present(job) => {
                    let description = job.as_text().trim()
                    io.print(f"Completed: {description}\n")
                },
                none => io.print("Nothing left to do.\n")
            }
            continue
        }
        if command.len() == 0usize { continue }
        pending.push(take line)
    }
    let left = pending.len()
    io.print(f"Leaving {left} unfinished.\n")
    0
}
```

## Who owns the job?

`command` borrows the input string. Its last use is the empty-line check. By the time `push` takes ownership of `line`, the program has finished reading through that view. Try printing `command` after the push. That would keep the borrow alive across the move.

A successful `pop` transfers the string back to the caller. The `description` view stays valid while `job` owns the string. When that match arm ends, the completed job’s storage can be released.

## Replay a closing shift

```sh
printf 'Lock the room\nClose the windows\n/done\n/quit\n' | nylon run closing.ny
```

You should see `Completed: Close the windows` and `Leaving 1 unfinished.` Add two more `/done` lines before `/quit`. The first completes the lock-up job. The second reaches the empty-list arm.

To add `/undo`, keep a second list of completed jobs. Move each completed string there after printing it. Undoing a completion should move the newest completed string back into `pending`.

---

[← Closures and captures](closures.md) · [Contents](README.md) · [Modules and visibility →](modules.md)
