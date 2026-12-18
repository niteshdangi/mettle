# Isolate a failing test and debug a program

Use the `clock` and `show` packages from [Build a command and a library](packages.md), including the [exact-minute test](documentation.md). Work in `duration/`.

## Reproduce one boundary failure

In `clock/src/lib.ny`, change the remainder expression from `seconds % 60u32` to `seconds % 61u32`. Keep the divisor for whole minutes at 60.

```sh
nylon check clock
nylon test clock exact_minute --jobs 1
nylon run show -- 60
```

The edited expression is well typed. The test should fail at the assertion about leftover seconds. The command should print `1 min 60 s`. That output violates the library’s promise that the second field stays below 60.

A positional filter selects names by substring. If it selects several tests, copy the fully qualified name from the runner and pass that name with `--exact`. Check the number selected before treating a successful exit as evidence.

## Inspect the executable

On Linux with GDB installed, request debug information explicitly.

```sh
nylon build show --profile debug -g -o duration-debug
gdb --args ./duration-debug 60
```

At the GDB prompt, list the source files.

```text
info sources
```

Find `clock/src/lib.ny` and its line containing the tuple expression. For example, if that expression is on line 12, set a breakpoint with the following commands. Substitute the displayed path and actual line number.

```text
break clock/src/lib.ny:12
run
info args
backtrace
continue
quit
```

If the argument is visible, expect `seconds` to equal 60. A correct argument and an incorrect component narrow the fault to the calculation. If GDB cannot find that source, check which binary was loaded and whether it was rebuilt with `-g`. A debug profile alone does not request source metadata.

## Verify the repair

Restore `seconds % 60u32`. Run the full library tests and check both sides of the boundary.

```sh
nylon test clock
nylon build show -o duration-show
./duration-show 59
./duration-show 60
./duration-show 61
```

Expect `0 min 59 s`, `1 min 0 s` and `1 min 1 s`. The old `duration-debug` executable still contains the bug until you rebuild it.

[Debug information](../reference/editor.md#debug-information) · [Guides](README.md)
