<img src="docs/assets/brand/nylon-app-icon.svg" width="72" height="72" alt="">

# nylon

nylon is a statically typed systems programming language. Its compiler checks
ownership and borrowing at compile time and uses LLVM to generate native code.

[Install nylon](docs/book/installation.md) · [Read the book](docs/book/README.md) · [Browse the documentation](docs/README.md)

## Your first program

Save this as `hello.ny`.

```nylon
import std.io

fn main(): i32 {
    io.print("Hello, world!\n")
    0
}
```

With `nylon` on your path, run the file directly.

```sh
nylon run hello.ny
```

The program prints `Hello, world!` and exits with status zero. The last
expression in `main` supplies its return value.

## Documentation

- [The first program](docs/book/first-program.md) explains imports, functions and exit codes.
- [Guides](docs/guides/README.md) and [examples](docs/examples/README.md) cover specific tasks.
- [Language reference](docs/reference/README.md) describes syntax, types and evaluation.
- [Library API](docs/api/README.md) covers `core`, `alloc` and `std`.
- [Commands](docs/reference/commands.md) and [packages](docs/reference/packages.md) explain how to build and manage projects.

## Contributing

The [bootstrap compiler](bootstrap/) builds the [compiler written in nylon](compiler/).
The [standard libraries](library/) and [test suites](tests/) live alongside both.

Start with the [contribution guide](CONTRIBUTING.md) and
[build and test instructions](docs/contributing/build.md). See the
[compiler architecture](docs/contributing/compiler-architecture.md) for how the
components fit together.
