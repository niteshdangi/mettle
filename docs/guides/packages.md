# Build a command and a library

Create a command that converts seconds into whole minutes and leftover seconds. Keep the calculation in a library so a second program can use it without parsing the command’s output.

## Create two packages

Start in a directory where `duration` does not yet exist. Run the remaining commands from inside `duration/`.

```sh
mkdir -p duration/clock/src duration/show/src
cd duration
```

Create `clock/nylon.pkg`.

```text
name: "clock"
version: "0.1.0"
kind: "library"
```

Create `clock/src/lib.ny`.

```nylon
pub fn minutes(seconds: u32): (u32, u32) {
    (seconds / 60u32, seconds % 60u32)
}
```

The first tuple field holds whole minutes. The second is always less than 60. Run `nylon check clock` before adding the caller. A library entry needs no `main`.

## Import the library

Create `show/nylon.pkg`.

```text
name: "show"
version: "0.1.0"
dependencies {
    clock: "../clock"
}
```

The resolver starts at `show/nylon.pkg`’s directory. The two packages are siblings, so `../clock` points to the library directory. The name on the left of the colon becomes the import name.

Create `show/src/main.ny`.

```nylon
import clock
import core.num
import std.io

fn main(): i32 {
    let args = std.env.args_os()
    if args.len() != 2usize {
        io.eprint("Usage: duration-show SECONDS\n")
        return 2
    }
    let text = match take args[1usize].to_str() {
        present(t) => t,
        none => { io.eprint("Expected text.\n"); return 2 }
    }
    let seconds = match capture num.parse<u32>(text) {
        success(n) => n,
        failure(_) => { io.eprint("Expected an unsigned 32-bit count.\n"); return 2 }
    }
    let (whole, rest) = clock.minutes(seconds)
    io.print(f"{whole} min {rest} s\n")
    0
}
```

## Check the package boundary

```sh
nylon run show -- 125
nylon check show --locked
nylon build show -o duration-show
./duration-show 60
```

Expect `2 min 5 s` from the first command and `1 min 0 s` from the last. The first run permits the resolver to write `show/nylon.lock`. The locked check then verifies the selection without updating it.

| Symptom | Check |
| --- | --- |
| The library is missing | Resolve `../clock` from `show/` and look for `nylon.pkg` there. |
| The compiler expects an executable | Check `kind` and the spelling of `src/lib.ny`. |
| The module resolves but `minutes` is inaccessible | Check the `pub` on the function. |
| A locked check fails after editing the library | Review the dependency changes, run `nylon check show` and inspect the lockfile changes. |

## Reproduce a build without changing the lock

Stay in `duration/`. After the successful run above, both packages are on disk and the application has a lockfile.

```sh
nylon check show --frozen
nylon build show --frozen -o duration-frozen
./duration-frozen 125
```

Expect `2 min 5 s`. To see which part the lock protects, copy the project to a new directory without the application lock. The following commands use a fresh temporary directory and leave your original project intact.

```sh
scratch=$(mktemp -d) &&
mkdir "$scratch/show" &&
mkdir "$scratch/clock" &&
cp -R clock/src clock/nylon.pkg "$scratch/clock/" &&
cp -R show/src show/nylon.pkg "$scratch/show/" &&
nylon check "$scratch/show" --locked
```

The final command should fail because the copy lacks `show/nylon.lock`. Both source packages are present. Restore the selection by copying `show/nylon.lock` into the scratch application's directory, or permit fresh resolution there with `nylon check "$scratch/show"`. Run the locked check again. A successful check now verifies that the selected dependencies match the copied manifests.

Next, [test and document the calculation](documentation.md).

[Guides](README.md) · [Package manifest reference](../reference/packages.md)
