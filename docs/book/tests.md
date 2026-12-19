# Writing tests

The desk program checks one booking. Put the rule’s boundary cases beside the function so you can check them even when the desk program changes.

Append these functions to `booking/src/lib.ny` from the [package example](packages.md).

```nylon,snippet
@test
fn last_seat(): Unit {
    assert(admit(1, 1) == 1, "the last seat is available")
}

@test
fn keep_groups_together(): Unit {
    assert(admit(3, 4) == 0, "a group must fit in full")
}

@test
fn reject_nonpositive_size(): Unit {
    assert(admit(3, 0) == 0, "an empty group takes no seats")
    assert(admit(3, -1) == 0, "a negative request cannot free seats")
}
```

From `workshop/` run `nylon test booking`. Each `@test` marks a function for the test runner. A failed assertion reports the message you supplied.

## Check that the tests catch a mistake

Change `group <= free` to `group < free` in `admit`. The first test should fail. The other three requests should still be rejected. Restore the original comparison and rerun the suite.

The first test uses the smallest positive exact fit. That keeps the cause of a failure easy to see. A test with 100 seats and a request for 40 would pass under either rule.

`nylon test booking --doc` selects examples in documentation comments. It skips these three ordinary tests. See [Writing documentation](../contributing/writing.md) for the distinction.

## Document the public rule

Add a module comment at the top of `booking/src/lib.ny`. Put the item comment directly above `admit`, keeping the existing tests below it.

```nylon,snippet
//! Admission rules for the workshop.

/// Returns the whole group size if it is positive and fits, or zero otherwise.
/// A group that takes the last seat fits.
pub fn admit(free: i32, group: i32): i32 {
    if group > 0 && group <= free { group } else { 0 }
}
```

Run `nylon doc booking` from `workshop/`. The `//!` line describes the module. The `///` lines describe the function. These comments contain prose only, so there’s still no example for `--doc` to run.

---

[← Packages and dependencies](packages.md) · [Contents](README.md) · [Checking and building a project →](tools.md)
