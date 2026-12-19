# Expressions, tuples and arrays

A printer fits four ticket stubs on each sheet. For eleven tickets, you need two full sheets and one partial sheet. Keep both parts of the calculation together.

```nylon
import std.io

fn main(): i32 {
    let tickets = 11
    let per_sheet = 4
    let layout = (tickets / per_sheet, tickets % per_sheet)
    let (full, extra) = layout
    let sheets = full + (if extra == 0 { 0 } else { 1 })
    io.print(f"{full} full sheets, {extra} extra tickets\n")
    io.print(f"Print {sheets} sheets\n")
    0
}
```

The comma makes `layout` a tuple. `layout.0` is the quotient and `layout.1` is the remainder. The pattern `(full, extra)` gives both positions names in one declaration. This is called destructuring. With twelve tickets, the remainder is zero and the printer still needs only three sheets.

## Which operation comes first?

Multiplication, division and remainder bind more tightly than addition and subtraction. `tickets + 3 / 4` gives eleven because the division produces zero. `(tickets + 3) / 4` gives three. That compact rounding trick assumes nonnegative input and enough room to add three. Computing the quotient and remainder separately avoids that extra addition to a potentially large input.

Use `==` to compare and `=` to assign. The condition `extra > 0 && extra < per_sheet` requires both comparisons to hold. `||` accepts either one. `!` reverses a Boolean.

## Several values of one type

For three print jobs, use an array. Replace the declaration of `tickets` in the program above with these lines.

```nylon,snippet
    let jobs: [i32; 3] = [11, 12, 5]
    let tickets = jobs[0usize]
```

The type records both the element type and the length. The first element has index zero. The last has index two. `jobs.len()` returns three, which is already outside the valid indices. Changing a single index selects a different job. [Control flow](control-flow.md) shows how to visit all three.

A tuple is convenient when positions have different meanings, as with quotient and remainder. An array is convenient when the same operation makes sense at every position.

---

[← Data types](types.md) · [Contents](README.md) · [Functions and return values →](functions.md)
