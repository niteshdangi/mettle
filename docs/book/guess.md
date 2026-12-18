# Project · Guess a number

Think of a whole number from 1 through 100. Let the computer guess it. After each guess, type `higher` if your number is larger, `lower` if it’s smaller, or `yes` if the guess is right.

Save this as `guess.ny`.

```nylon
import std.io

fn main(): i32 {
    let input = io.stdin()
    var low = 1
    var high = 100
    var turns = 0
    while low <= high {
        let guess = low + (high - low) / 2
        io.print(f"Is it {guess}? (higher/lower/yes)\n")
        var line = alloc.string.new()
        let size = match take capture input.read_line(mut line) {
            success(n) => n,
            failure(_) => { io.eprint("Could not read your answer.\n"); return 1 }
        }
        if size == 0usize { return 0 }
        let answer = line.as_text().trim()
        if answer == "higher" {
            low = guess + 1
        } else if answer == "lower" {
            high = guess - 1
        } else if answer == "yes" {
            turns += 1
            io.print(f"Found {guess} in {turns} guesses.\n")
            return 0
        } else {
            io.eprint("Please type higher, lower or yes.\n")
            continue
        }
        turns += 1
    }
    io.eprint("No number fits those answers.\n")
    1
}
```

Run `nylon run guess.ny`. For a secret of 63, the first three answers are `higher`, `lower`, `higher`. The remaining interval shrinks from 1–100 to 51–100, 51–74 and finally 63–74.

## Read one answer at a time

`stdin` reads from standard input. Its `read_line` method appends to a string. Each turn starts with a fresh string. Pressing Enter supplies a newline. `trim` removes it before comparison. A blank line asks the question again, while a read of zero bytes means the input has ended.

To replay a whole round in Bash, pipe answers into the program.

```sh
printf 'higher\nlower\nhigher\nlower\nlower\nyes\n' | nylon run guess.ny
```

The guesses are 50, 75, 62, 68, 65 and 63. Try inserting `maybe` before `yes`. The program repeats 63 without counting an extra turn.

## Why seven guesses suffice

At most 50 candidates remain after the first miss, then 25, 12, 6, 3 and 1. The seventh guess must be right if the answers agree. Updating `low` to `guess + 1` matters. With only 99 and 100 left, keeping 99 as the lower bound after guessing it would repeat 99 forever.

---

[← Strings and text](text.md) · [Contents](README.md) · [Project · A command-line calculator →](calculator.md)
