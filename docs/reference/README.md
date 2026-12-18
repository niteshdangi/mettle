# Language reference

The nylon reference describes how source is parsed, checked and evaluated. For a guided introduction, start with [the book](../book/README.md). For the complete production rules, see the [language grammar](../../spec/language-grammar.md).

## Find a rule

| Question | Relevant rules |
| --- | --- |
| Can I use this spelling as a name? | [Identifiers](syntax.md#identifiers-and-comments) and [reserved words](syntax.md#reserved-words) |
| Why did a trailing semicolon change the result? | [Statement boundaries](syntax.md#statement-boundaries) and [block values](expressions.md) |
| Does a function copy or borrow an argument? | [Parameter modes](ownership.md#parameter-modes) and [generic constraints](generics.md) |
| How long can a returned view be used? | [Result sources](regions.md#result-sources) and [temporary scopes](cleanup.md#temporary-scopes) |
| What happens on failure? | [Typed failure](errors.md#typed-failure), [unwinding](cleanup.md#replacement-and-failure) and [cancellation](async.md#borrowed-scopes-and-cancellation) |
| When does overflow panic? | [Integer arithmetic](expressions.md#primitive-integer-arithmetic) and [constant evaluation](constants.md) |
| Can a value cross a thread or foreign boundary? | [Thread transfer](threads.md), [layout](memory.md#representation) and [foreign calls](ffi.md) |

Examples show either complete declarations or fragments in their enclosing context. A block marked `compile_fail` illustrates a rejected program. The [platform profiles](platforms.md) describe target contracts. Availability depends on the installed compiler and toolchain.

## Syntax and names

- [Tokens, literals and grammar](syntax.md)
- [Paths, imports and visibility](modules.md)
- [Packages, manifests and dependencies](packages.md)
- [Types, conversions and inference](types.md)
- [Bindings, initialization and scope](bindings.md)
- [Operators, expressions and control flow](expressions.md)
- [Functions, closures and return types](functions.md)

## Data and abstraction

- [Types, fields, methods and receivers](records.md)
- [Enums, patterns and matching](patterns.md)
- [Optionals, outcomes and propagation](errors.md)
- [Generics, constraints and interfaces](generics.md)
- [Iteration and ranges](iterators.md)
- [Moves, copies and parameter modes](ownership.md)
- [Borrows, regions and aliasing](regions.md)
- [Destruction, cleanup and panic](cleanup.md)

## Compile-time evaluation

- [Constants and evaluation](constants.md)
- [Attributes, macro expansion and hygiene](macros.md)

## Concurrency

- [Threads, sharing and atomics](threads.md)
- [Futures, polling and task scopes](async.md)
- [Pinning and address stability](pin.md)

## Systems programming

- [Allocation, layout and pointer provenance](memory.md)
- [Unsafe operations, foreign calls and ABI](ffi.md)
- [Targets, assembly and linking](platforms.md)

## Tools

- [Compiler commands and diagnostics](commands.md)
- [Build scripts and caching](build.md)
- [Tests, benchmarks and doctests](testing.md)
- [Editor support and debugging](editor.md)

[nylon documentation](../README.md)
