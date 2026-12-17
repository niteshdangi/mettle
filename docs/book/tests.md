# Writing tests

The desk program checks one booking. Put the rule’s boundary cases beside the function so you can check them even when the desk program changes.

Append these functions to `booking/src/lib.ny` from the [package example](packages.md).

```nylon
@test
fn last_seat(): Unit {
    assert(admit(1, 1) == 1, "the last seat is available")
}

@test
fn keep_groups_together(): Unit {
    assert(admit(3, 4) == 0, "a group must fit in full")
}

@test
fn reject_negative_size(): Unit {
    assert(admit(3, -1) == 0, "a negative request cannot free seats")
}
```

From `workshop/` run `nylon test booking`. Each `@test` marks a function for the test runner. A failed assertion reports the message you supplied.

## Check that the tests catch a mistake

Change `group <= free` to `group < free` in `admit`. The first test should fail. The other two requests should still be rejected. Restore the original comparison and rerun the suite.

The first test uses the smallest positive exact fit. That keeps the cause of a failure easy to see. A test with 100 seats and a request for 40 would pass under either rule.

`nylon test booking --doc` selects examples in documentation comments. It skips these three ordinary tests. See [Writing documentation](../contributing/writing.md) for the distinction.

Reference · [Tests, benchmarks and doctests](../reference/testing.md)

---

[← Packages and dependencies](packages.md) · [Contents](README.md) · [Reading and writing files →](files.md)
