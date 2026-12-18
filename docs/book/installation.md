# Installation

Open a terminal and check whether nylon is on your search path.

```sh
nylon --version
```

If the command prints the version you intend to use, continue to [Your first program](first-program.md). Running the program also checks that the compiler can find its libraries, runtime and linker.

## Set up a toolchain

Choose a nylon toolchain for the machine that will run the compiler. Verify the archive against the checksum published for that exact version and host before extracting it. Keep the compiler, libraries and runtime together.

On Linux, if you extracted the toolchain under `$HOME/nylon`, locate the executable and add its containing directory to your shell’s search path.

```sh
find "$HOME/nylon" -type f -name nylon
```

For example, if the result is `$HOME/nylon/bin/nylon`, run the following commands in the same shell.

```sh
export PATH="$HOME/nylon/bin:$PATH"
command -v nylon
nylon --version
```

To reuse this setting in new Bash sessions, add the `export` line to `$HOME/.bashrc`. If the wrong version runs, use `type -a nylon` to see which entry takes precedence.

For a shorter command, you can add `alias ny=nylon` to `$HOME/.bashrc`. In a new Bash session, `ny check hello.ny` then runs the same command as `nylon check hello.ny`.

## Check the installation

Save the [first program](first-program.md) as `hello.ny` in a new directory. Run `nylon check hello.ny` and then `nylon run hello.ny`. If checking succeeds but linking fails, inspect the first missing library or tool in the diagnostic. See [Isolate a failure](../reference/commands.md#isolate-a-failure).

To work on the compiler itself, see [Building the compiler](../contributing/build.md#building-the-compiler).

---

[Contents](README.md) · [Your first program →](first-program.md)
