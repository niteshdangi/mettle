# Variables and mutability

A workshop has 12 seats. Eight people have signed up, and a group of three wants to join. The number of seats stays the same. The number of bookings changes.

Save this program as `seats.ny` and run it with `nylon run seats.ny`.

```nylon
import std.io

fn main(): i32 {
    let capacity = 12
    var booked = 8

    let before = capacity - booked
    booked += 3
    let after = capacity - booked

    io.print(f"Free seats before booking: {before}\n")
    io.print(f"Free seats after booking: {after}\n")
    0
}
```

The expected output is

```text
Free seats before booking: 4
Free seats after booking: 1
```

The `f` before each string lets you insert a value in braces. Both calls to `io.print` happen **after** the booking. Why does the first one still print 4?

## When a value is computed

The line `let before = capacity - booked` evaluates the subtraction once and gives the result a name. At that point, `booked` is 8, so `before` is 4.

`booked += 3` is shorthand here for `booked = booked + 3`. It changes `booked` to 11. The value of `before` stays at 4. To find the new number of free seats, the program does the subtraction again and names the result `after`.

## Choosing between `let` and `var`

Try changing `var booked = 8` to `let booked = 8`. Then check the file without running it.

```sh
nylon check seats.ny
```

The compiler rejects `booked += 3`. The declaration already gave `booked` a value, and `let` allows only one assignment. Restore `var` to allow the update.

You could also keep `booked` fixed and name the new total separately. Replace the lines from `var booked` through `let after` with these four lines.

```nylon,snippet
    let booked = 8
    let before = capacity - booked
    let new_total = booked + 3
    let after = capacity - new_total
```

This version keeps both booking counts available. If you were processing a long list of reservations and needed only the running total, a single `var booked` would be easier to follow.

## Assigning a value later

What happens if five people ask to join when only four seats are free? The original program would report −1 free seats. Instead, accept the whole group only if it fits.

Replace the contents of `seats.ny` with this version.

```nylon
import std.io

fn main(): i32 {
    let capacity = 12
    var booked = 8
    let group = 5
    let accepted: i32

    if group > 0 && group <= capacity - booked {
        accepted = group
    } else {
        accepted = 0
    }

    booked += accepted
    io.print(f"Accepted: {accepted}\n")
    io.print(f"Booked: {booked}\n")
    0
}
```

The condition uses `&&` to require both a positive group size and enough seats. The declaration `let accepted: i32` gives the name a type but leaves its value undecided. There are two assignments in the file, yet only one runs for any given group. With five people, the program accepts zero and keeps the booking count at eight.

Remove the `else` branch and run `nylon check seats.ny` again. If the group is too large, execution reaches `booked += accepted` without ever assigning a value to `accepted`. Changing `let` to `var` would still leave that problem. Restore the `else` branch to specify what happens when a group doesn’t fit.

When both branches simply choose a value, you can use `if` directly in the declaration. Replace everything from `let accepted: i32` through the end of the `else` block with one line.

```nylon,snippet
    let accepted = if group > 0 && group <= capacity - booked { group } else { 0 }
```

Try a group of four. The room should fill exactly. Change `<=` to `<` and the program turns the group away, even though everyone would fit.

## How long does a name last?

A pair of braces introduces a block. In this alternative to the last calculation, the block itself supplies the value of `accepted`.

```nylon,snippet
    let accepted = {
        let available = capacity - booked
        if group > 0 && group <= available { group } else { 0 }
    }
```

The name `available` ends at the closing brace. The integer computed by the block survives as `accepted`. A later attempt to print `available` would fail even though there’s still an integer of the same type nearby. The issue is which names are in scope.

A new name can also hide an existing one. For example, after `import std.io`, a local `let io = 3` can shadow the imported module. Now `io.print` starts a lookup on an integer. Rename the local to `attempts` and the module is visible again. Shadowing changes what a name refers to. Assignment changes the value stored in an existing variable.

---

[← Your first program](first-program.md) · [Contents](README.md) · [Data types →](types.md)
