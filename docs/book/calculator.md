# Project · A command-line calculator

A ticket clerk needs to multiply a quantity by a unit price or add two subtotals. Use cents throughout. Accept two signed 16-bit inputs and widen both to 32 bits before calculating. Even the largest product, −32768 times −32768, fits.

Save the argument reader in `calc.ny`.

```nylon,group=calculator
import core.num
import std.io
import std.ffi.OsString

fn number(read arg: OsString): i32? {
    match take arg.to_str() {
        present(text) => {
            match capture num.parse<i16>(text) {
                success(n) => present(n as i32),
                failure(_) => none
            }
        },
        none => none
    }
}
```

An argument can fail twice. The operating system may supply bytes that aren’t valid text. Valid text like `ten` or `40000` can still fail to represent an `i16`. Both failures lead to the same correction, so the helper returns an optional.

Append the command dispatcher.

```nylon,group=calculator
fn main(): i32 {
    let args = std.env.args_os()
    if args.len() != 4usize {
        io.eprint("Usage: calc add|mul LEFT RIGHT\n")
        return 2
    }
    let a = match take number(args[2usize]) {
        present(n) => n,
        none => { io.eprint("Invalid left operand\n"); return 2 }
    }
    let b = match take number(args[3usize]) {
        present(n) => n,
        none => { io.eprint("Invalid right operand\n"); return 2 }
    }
    let op = match take args[1usize].to_str() {
        present(t) => t,
        none => { io.eprint("Invalid operation name\n"); return 2 }
    }
    if op == "add" {
        let total = a + b
        io.print(f"{total}\n")
    } else if op == "mul" {
        let total = a * b
        io.print(f"{total}\n")
    } else {
        io.eprint("Choose add or mul\n")
        return 2
    }
    0
}
```

Run `nylon run calc.ny -- mul 3 250`. The `--` passes the remaining arguments to the program. Index zero holds the program name. You should see `750`. Try `add 32767 1` and then `add 32768 0`. Both sums would be equal, but only the first pair passes input validation.

Add a `div` operation. Reject a zero divisor before dividing. What should the clerk see when a total can’t be split evenly?

Use `nylon run calc.ny -- add 2 ten > result.txt` in a scratch directory. The diagnostic stays on the terminal because `eprint` writes to standard error. Only a successful calculation writes a number to standard output.

---

[← Project · Guess a number](guess.md) · [Contents](README.md) · [Generic functions and types →](generics.md)
