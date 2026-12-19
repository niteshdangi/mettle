# Writing macros

A function receives a value. A macro receives syntax that it can place inside another expression. Start with an expansion small enough to work out by hand.

```nylon
import std.io

macro twice {
    ($value:expr) => { $value + $value };
}

fn main(): i32 {
    let seats = 3
    let copies = twice!(seats)
    io.print(f"Print {copies} stubs\n")
    0
}
```

The exclamation mark selects a macro call. The pattern `$value:expr` matches one expression. Each occurrence of `$value` on the right inserts that expression into the expansion.

## Count evaluations

`twice!(seats)` reads the same integer twice. Suppose the argument were a call that issued a ticket. Repeating the expression could issue two tickets. To evaluate it once, bind the result before passing it to the macro. For ordinary arithmetic, a function with a single integer parameter also solves the problem.


## Watch an expression run twice

Keep `twice` and the import. Replace `main` with these two functions.

```nylon,snippet
fn issue(mut last: i32): i32 {
    last += 1
    last
}

fn main(): i32 {
    var last = 100
    let total = twice!(issue(mut last))
    io.print(f"Last ticket: {last}, sum: {total}\n")
    0
}
```

Write out the expansion before running the program.

```nylon,snippet
    let total = issue(mut last) + issue(mut last)
```

The two calls issue tickets 101 and 102. Their sum is 203. Replace the original `let total` line with these two lines.

```nylon,snippet
    let ticket = issue(mut last)
    let total = twice!(ticket)
```

Now the last ticket is 101 and the sum is 202. The macro still substitutes the argument twice. The only thing it duplicates now is a read of an integer. When a macro accepts an expression, document how often it evaluates that expression. Callers may pass a file read or a booking operation.

## Importing a macro

```nylon
module original {
    pub fn helper(): i32 { 20 }
    pub fn first(): i32 { 20 }
    pub macro first { () => { helper() }; }
    pub macro second { () => { 22 }; }
}

import std.io
import original.first
import original.{second as another}

fn main(): i32 {
    let direct = first()
    let expanded = first!()
    let aliased = another!()
    io.print(f"Function: {direct}, macro: {expanded}, alias: {aliased}\n")
    0
}
```

[Macro import example](../../tests/source/run/macros/macro-explicit-imports.ny)

The first call uses a function. The second expands a macro with the same name. Its helper comes from the module where the macro was defined. The last call uses an imported alias. The three results are 20, 20 and 22. Change only the body of `helper` to return 25. Only the middle number changes.

---

[← Constant evaluation](constants.md) · [Contents](README.md) · [Resource cleanup →](cleanup.md)
