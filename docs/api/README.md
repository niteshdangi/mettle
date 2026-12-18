# Library API

The source indexes below link to declarations in this checkout. To browse rendered signatures and documentation comments for a particular version, generate the HTML from that checkout.

## Find a module

| Operation | Module | Example |
| --- | --- | --- |
| Parse an integer | [core.num](../../library/core/num.ny) | [Validate a port](../examples/port.md) |
| Split or trim UTF-8 text | [core.text](../../library/core/text.ny) | [Read settings](../examples/settings.md) |
| Advance an iterator | [core.iter](../../library/core/iter.ny) | [Pull one item](../book/iteration.md#pulling-one-item-at-a-time) |
| Build an owned string | [alloc.string](../../library/alloc/string.ny) | [Keep a snapshot](../examples/snapshot.md) |
| Store a growable list | [alloc.vec](../../library/alloc/vec.ny) | [Undo an edit](../examples/undo.md) |
| Read from standard input | [std.io](../../library/std/io.ny) | [Number lines](../examples/number-lines.md) |
| Open a path and read its contents | [std.path](../../library/std/path.ny) and [std.fs](../../library/std/fs.ny) | [Count words](../book/words.md) |
| Start and join workers | [std.thread](../../library/std/thread.ny) | [Combine results](../examples/workers.md) |
| Drive futures and sockets | [std.task](../../library/std/task.ny) and [std.net](../../library/std/net.ny) | [Serve TCP clients](../book/echo.md) |

Browse all source modules in [core](core.md), [alloc](alloc.md) and [std](std.md).

## Generate local HTML

From the repository root, generate a separate index for each library. Keeping the output directories separate lets modules with the same filename have distinct pages.

```sh
nylon doc library/core -o build/nylon/library-docs/core
nylon doc library/alloc -o build/nylon/library-docs/alloc
nylon doc library/std -o build/nylon/library-docs/std
```

Open `build/nylon/library-docs/std/index.html` for the standard library, or the corresponding index under `core/` or `alloc/`. Search for a declaration name, then check the module and receiver type to distinguish similarly named methods. Standalone directories do not supply a package dependency graph, so some references may remain unresolved. For a package with dependencies, give `nylon doc` its package directory instead.

The generator reads `//!` module comments and `///` item comments. A declaration without explanatory comments can appear with a signature alone. See [Test and document a public function](../guides/documentation.md) for an example with a checked contract.

[nylon documentation](../README.md)
