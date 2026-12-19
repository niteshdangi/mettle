# Checking and building a project

From `workshop/`, check the desk program after changing the booking library.

```sh
nylon check desk
nylon fmt desk/src/main.ny --check
nylon lint desk
nylon test booking
```

A private `admit` breaks the first command. Uneven indentation can fail the formatting check even when the program runs. Omit `--check` to let the formatter update the file. Read lint diagnostics alongside the code they identify. Only the tests here ask whether a group can take the last seat.

## Attributes and conditional compilation

An attribute attaches information to the declaration that follows it. You’ve used `@test` to mark functions for a runner. Try adding this declaration to the library.

```nylon,snippet
@cfg(false)
pub fn capacity(): i32 { 12 }
```

Call `booking.capacity()` from the desk. The check should fail because the declaration is absent. Change `false` to `true` and check again. A runtime `if` chooses what to execute in a compiled program. A configuration condition chooses which declarations exist for that build.

## Keep two executables

```sh
nylon build desk --profile debug -g -o desk-debug
nylon build desk --profile release -o desk-release
```

On Linux, run `./desk-debug` to reproduce a problem with debug information available to a debugger. Use `./desk-release` for timing measurements. Give both programs the same inputs, especially around [integer limits](types.md). Keep the output names distinct so the second build leaves the first executable available.

## Keep a reproducible example

Before changing the desk to read files, make a note of the smallest input that distinguishes the rule you want from a plausible mistake. A group of four and four remaining seats distinguishes `<=` from `<`. A group of three and four remaining seats does not.

The [booking desk project](desk.md) adds another boundary. It must accept an exact fit even if an earlier group was too large. Keep the library test for one call and use the complete command to check the sequence.

---

[← Writing tests](tests.md) · [Contents](README.md) · [Reading and writing files →](files.md)
