# The nylon Book

Start with [Installation](installation.md) if you need a compiler. If `nylon --version` already works, go straight to [Your first program](first-program.md).

A workshop has four seats left. Groups of three, two and one arrive in that order. Who gets in?

You’ll write the rule as a [function](functions.md), give the room [methods](methods.md) and learn how [borrowing](borrowing.md) keeps two callers from changing the count at once. Then you’ll turn the rule into a [library](packages.md) and build a [booking desk](desk.md) that reads requests and prints a door list.

The later chapters ask what changes when two workers share the last seat, when a request arrives in pieces over a network and when a library written in C needs access to your data.

## Running the examples

For a complete program, save the code in a file such as `example.ny` and run `nylon run example.ny`. Unless a chapter asks you to edit an earlier program, use a fresh file. Some examples report their result through the exit status alone. In Bash, run `echo "$?"` immediately afterwards. Zero means the check passed.

### Check a chapter from the repository

Run `python3 tools/check_markdown.py docs/book/ownership.md` with `nylon` on your path. Pass several chapters or select a compiler with `--compiler PATH`. The checker compiles complete `nylon` fences containing `fn main` and reports diagnostics on the chapter’s original lines.

- Mark a replacement fragment with `nylon,snippet`. Every unmarked nylon fence is checked as a program. A standalone program needs a `main` function.
- Use `nylon,compile_fail,error=10:N0003` to require a moved binding on line ten inside the fence. The checker matches the code and line even if the explanation changes. Extra errors fail the example. Use `nylon --explain N0003` to look up the code. For an error without a code, use `error=LINE:PHASE:MESSAGE` with the exact message.
- Give related fences the same `group` within one chapter. Set `file` to a relative path such as `desk/src/main.ny`. Repeated paths append in order. The default file and input are `main.ny`. Set `input=desk` on one fence to check the package directory. See [Packages](packages.md).
- To execute an example, mark it `nylon,run` and pass `--run`. `run=false` disables execution even with `--run`. Conflicting permissions in a group are errors. Each example runs in its own temporary directory and must exit successfully. This does not restrict network or filesystem access. Only check trusted chapters because package builds can also invoke host tools.

## Practice

Choose a question and predict the outcome before reading the explanation.

- [What happens when only one branch gives a value away?](ownership.md#what-if-only-one-branch-closes-the-batch)
- [How do you keep the original count through a mutation?](borrowing.md#keep-the-old-count)
- [Can a caller rely on which input a function returns?](regions.md#narrow-a-promise)
- [Can you unpack a receipt without copying its contents?](generics.md#unpack-a-delivery)
- [Can a retry refuse a booking that succeeded?](async.md#where-can-a-retry-go-wrong)

## Projects

Start with a [number game](guess.md) to practice loops. Then use command-line arguments in a [calculator](calculator.md), store data in a [cache](cache.md) and a [task list](queue.md), and build a [word counter](words.md). Use the [booking desk](desk.md) to turn a file of requests into a CSV report. The [TCP project](echo.md) brings four clients and a server together in one process.

## Getting started

1. [Installation](installation.md)
2. [Your first program](first-program.md)

## Fundamentals

3. [Variables and mutability](variables.md)
4. [Data types](types.md)
5. [Expressions, tuples and arrays](expressions.md)
6. [Functions and return values](functions.md)
7. [Control flow](control-flow.md)
8. [User-defined types](user-types.md)

## Ownership

9. [Who owns the counter?](ownership.md)
10. [Methods and receivers](methods.md)
11. [Borrowing and mutation](borrowing.md)
12. [Copying values](copy.md)
13. [Lifetimes and regions](regions.md)

## Working with data

14. [Enums and pattern matching](matching.md)
15. [Optional values](optionals.md)
16. [Handling errors with outcomes](outcomes.md)
17. [Strings and text](text.md)
18. [Project · Guess a number](guess.md)
19. [Project · A command-line calculator](calculator.md)

## Abstraction and storage

20. [Generic functions and types](generics.md)
21. [Project · A one-entry cache](cache.md)
22. [Interfaces and implementations](interfaces.md)
23. [Owning a heap allocation](heap.md)
24. [Arrays, slices and collections](collections.md)
25. [Iterators and ranges](iteration.md)
26. [Closures and captures](closures.md)
27. [Project · Manage a task list](queue.md)

## Organizing a project

28. [Modules and visibility](modules.md)
29. [Packages and dependencies](packages.md)
30. [Writing tests](tests.md)
31. [Checking and building a project](tools.md)

## Files and networking

32. [Reading and writing files](files.md)
33. [Project · Count words in a file](words.md)
34. [Project · Process a booking list](desk.md)
35. [Network connections](networking.md)

## Concurrency

36. [Threads and shared state](threads.md)
37. [Async functions and futures](async.md)
38. [Task scopes and cancellation](tasks.md)
39. [Project · Serve four TCP clients](echo.md)

## Advanced topics

40. [Constant evaluation](constants.md)
41. [Writing macros](macros.md)
42. [Resource cleanup](cleanup.md)
43. [Unsafe code and raw pointers](unsafe.md)
44. [Pinning values](pin.md)
45. [Calling foreign functions](ffi.md)

[nylon documentation](../README.md)
