# Writing macros

A function receives a value. A macro receives syntax that it can place inside another expression. Start with an expansion small enough to work out by hand.

```nylon
macro twice {
    ($value:expr) => { $value + $value };
}

fn main(): i32 {
    let seats = 3
    twice!(seats) - 6
}
```

The exclamation mark selects a macro call. The pattern `$value:expr` matches one expression. Each occurrence of `$value` on the right inserts that expression into the expansion.

## Count evaluations

`twice!(seats)` reads the same integer twice. Suppose the argument were a call that issued a ticket. Repeating the expression could issue two tickets. To evaluate it once, bind the result before passing it to the macro. For ordinary arithmetic, a function with a single integer parameter also solves the problem.

## Importing a macro

```nylon
module original {
    pub fn helper(): i32 { 20 }
    pub fn first(): i32 { 20 }
    pub macro first { () => { helper() }; }
    pub macro second { () => { 22 }; }
}

import original.first
import original.{second as another}

fn main(): i32 { first() + first!() + another!() - 62 }
```

[Source](../../tests/source/run/macros/macro-explicit-imports.ny)

The first call uses a function. The second expands a macro with the same name. Its helper comes from the module where the macro was defined. The last call uses an imported alias. The three results are 20, 20 and 22, so the program returns zero.

Reference · [Attributes, macro expansion and hygiene](../reference/macros.md)

---

[← Constant evaluation](constants.md) · [Contents](README.md) · [Resource cleanup →](cleanup.md)
