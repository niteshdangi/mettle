# Modules and visibility

Move the booking rule into its own file so that the entry point can concentrate on handling the answer. Put these two files in the same directory.

**booking.ny**

```nylon
pub fn admit(free: i32, group: i32): i32 {
    if group > 0 && group <= free { group } else { 0 }
}
```

**main.ny**

```nylon
module booking

fn main(): i32 {
    if booking.admit(4, 4) == 4 { 0 } else { 1 }
}
```

Run `nylon run main.ny` from that directory. `module booking` declares a child module. The name before the dot in `booking.admit` tells you where to look for the function.

## Which names cross the boundary?

Remove `pub` from `admit` and check `main.ny`. The module is still there, but its parent can’t call the private function. Restore `pub`. If you later extract a helper that only `admit` uses, leave it private.

A directory module gives you room for more files. Move `booking.ny` to `booking/module.ny` and keep the same declaration in `main.ny`. Use one layout at a time so there’s only one source for `booking`.

The [next chapter](packages.md) makes the booking rule available to a second program with its own entry point.

Reference · [Paths, imports and visibility](../reference/modules.md)

---

[← Iterators and ranges](iteration.md) · [Contents](README.md) · [Packages and dependencies →](packages.md)
