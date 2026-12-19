# Your first program

Save the following code in a file named `hello.ny`. You don’t need a package manifest for a single file.

```nylon
import std.io

fn main(): i32 {
    io.print("Hello, world!\n")
    0
}
```

Run the program from the directory where you saved it.

```sh
nylon run hello.ny
```

You should see one line of output.

```text
Hello, world!
```

## Where did the zero go?

The program sends two things to different places. It writes the greeting to standard output and returns a number to the shell.

`import std.io` makes the standard library’s input and output module available as `io`. When the program starts, nylon calls `main`. Its first line calls `io.print`, which writes the text between the quotes. The `\n` at the end moves the cursor to the next line. Without it, your shell prompt may appear right after the greeting.

The `: i32` in `fn main(): i32` says that `main` returns a signed 32-bit integer. The last expression in the function supplies that value. Here it’s `0`, the conventional exit status for success.

For a program that always succeeds on normal completion, you can omit both `: i32` and the final `0`. A `main` returning `Unit` exits with status zero whether the type is written or inferred. An inferred integer result still sets the status, so `fn main() { 7 }` exits with status 7.

In Bash, `$?` holds the exit status of the last command. Run these two commands together so nothing else changes it.

```sh
nylon run hello.ny
echo "$?"
```

```text
Hello, world!
0
```

Change the last expression in `main` from `0` to `1` and run both commands again. The greeting stays the same, but the shell now reports `1`. A script can use that status to decide whether to continue, even if it never reads the greeting.

## Reading a compiler error

Change `io.print` to `io.prnit`, save the file and run `nylon check hello.ny`. The import still identifies the right module. The problem is the spelling of the member after the dot. Look at the source location in the first diagnostic and compare the name there with `print`. Fix it and check again.

A successful check won’t print the greeting. Checking stops before execution. If the check succeeds but running fails while linking, the spelling is no longer the place to look. Check that the runtime and toolchain from [Installation](installation.md) are available.

A comment starts with `//` and runs to the end of the line. You can put `//` before the call to `io.print` to silence the greeting without changing the exit status. Inside quotation marks those same two characters are ordinary text.

## Keep the executable

`nylon run` builds the program in a temporary directory. To keep a copy, use `build` and give the executable a name with `-o`.

```sh
nylon build hello.ny -o hello
./hello
```

Now change the greeting in `hello.ny` and run `./hello` again. You’ll still see the old greeting. Run the build command again to update the executable.

---

[← Installation](installation.md) · [Contents](README.md) · [Variables and mutability →](variables.md)
