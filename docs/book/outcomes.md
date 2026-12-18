# Handling errors with outcomes

The [booking function](functions.md) returns zero for both a nonpositive request and a group that won’t fit. A customer who typed −1 needs to correct a mistake. A group of five might want to know how many seats remain.

```nylon
import std.io

enum BookingError {
    InvalidSize
    TooLarge(i32)
}

fn admit(free: i32, group: i32): i32 throws BookingError {
    if group <= 0 { throw BookingError.InvalidSize }
    if group > free { throw BookingError.TooLarge(free) }
    group
}

fn remaining(free: i32, group: i32): i32 throws BookingError {
    let sold = try admit(free, group)
    free - sold
}

fn request(group: i32): Unit {
    let result: Outcome<i32, BookingError> = capture remaining(4, group)
    match take result {
        success(n) => io.print(f"Seats left: {n}\n"),
        failure(BookingError.InvalidSize) => io.print("Enter a positive size.\n"),
        failure(BookingError.TooLarge(n)) => io.print(f"Only {n} seats available.\n")
    }
}

fn main(): i32 {
    request(4)
    request(-1)
    request(5)
    0
}
```

Each call starts with four free seats. Run the program and compare the three replies.

```text
Seats left: 0
Enter a positive size.
Only 4 seats available.
```

## Follow the request for five seats

1. `admit` exits at `throw`. The error carries the number of available seats.
2. The `try` in `remaining` passes that error to its caller. Execution skips the subtraction. Both functions declare `throws BookingError`.
3. `capture` gives `request` an ordinary value. The outer pattern selects `failure` and the inner pattern extracts the four from `TooLarge`.

Change the first request to zero. It follows the same path as −1. Compare that with a request for four. Zero seats *left* is a successful booking. Zero seats *requested* is an invalid group size.

---

[← Optional values](optionals.md) · [Contents](README.md) · [Strings and text →](text.md)
