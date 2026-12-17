# The nylon Book

Start with [Installation](installation.md) if you need a compiler. If `nylon --version` already works, go straight to [Your first program](first-program.md).

The early chapters follow a workshop booking desk from a few seat counts to a library with its own tests. Later chapters cover files, sockets, concurrent tasks and calls into C.

## Running the examples

For a complete program, save the code in a file such as `example.ny` and run `nylon run example.ny`. Unless a chapter asks you to edit an earlier program, use a fresh file. Many examples check their own results and print nothing. In Bash, run `echo "$?"` immediately afterwards. Zero means the check passed.

## Getting started

1. [Installation](installation.md)
2. [Your first program](first-program.md)

## Fundamentals

3. [Variables and mutability](variables.md)
4. [Data types](types.md)
5. [Functions and return values](functions.md)
6. [Control flow](control-flow.md)
7. [User-defined types](user-types.md)

## Ownership

8. [Who owns the counter?](ownership.md)
9. [Borrowing and mutation](borrowing.md)
10. [Copying values](copy.md)
11. [Lifetimes and regions](regions.md)

## Working with data

12. [Methods and receivers](methods.md)
13. [Enums and pattern matching](matching.md)
14. [Optional values](optionals.md)
15. [Handling errors with outcomes](outcomes.md)
16. [Strings and text](text.md)
17. [Arrays, slices and collections](collections.md)

## Abstraction

18. [Generic functions and types](generics.md)
19. [Interfaces and implementations](interfaces.md)
20. [Closures and captures](closures.md)
21. [Iterators and ranges](iteration.md)

## Organizing a project

22. [Modules and visibility](modules.md)
23. [Packages and dependencies](packages.md)
24. [Writing tests](tests.md)

## Library essentials

25. [Reading and writing files](files.md)
26. [Network connections](networking.md)

## Concurrency

27. [Threads and shared state](threads.md)
28. [Async functions and futures](async.md)
29. [Task scopes and cancellation](tasks.md)

## Advanced topics

30. [Constant evaluation](constants.md)
31. [Writing macros](macros.md)
32. [Resource cleanup](cleanup.md)
33. [Pinning values](pin.md)
34. [Unsafe code and raw pointers](unsafe.md)
35. [Calling foreign functions](ffi.md)

[nylon documentation](../README.md)
