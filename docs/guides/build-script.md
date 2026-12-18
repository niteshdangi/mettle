# Generate a module during a build

Use a build script when the source a package needs depends on an input available at build time. This example selects a module from a trusted local file. If the file never changes outside ordinary source edits, a regular [module](../reference/modules.md) is simpler.

A build script runs on your computer with your user permissions, including when the package targets another platform. Inspect scripts in dependencies before building them.

## Declare the input

Create an empty directory with a `src/` subdirectory. At the root, create `nylon.pkg`.

```text
name: "station"
version: "0.1.0"
build {
    script: "build.ny"
}
```

Save a single function in `station.txt`. This file becomes source code. Only use an input you trust.

```nylon
pub fn number(): i32 { 17 }
```

## Publish the generated module

Save this as `build.ny` beside the manifest.

```nylon
import std.io.Error
import std.path.path_from_text

fn generate(): Unit throws Error {
    let bytes = try std.fs.read_bytes(path_from_text("station.txt"))
    let output = path_from_text("build/nylon/out/station_data.ny")
    try std.fs.write(output, bytes.as_slice())
    std.io.print("nylon:module=station_data=station_data.ny\n")
    std.io.print("nylon:rerun-if-changed=station.txt\n")
    std.io.print("nylon:reproducible\n")
}

fn main(): i32 {
    match take capture generate() {
        success(_) => 0,
        failure(_) => { std.io.eprint("Could not generate station_data.\n"); 1 }
    }
}
```

The driver runs the script in the package directory and supplies the output directory. The module directive names a file relative to that output directory. Print it after the write succeeds. The other directives declare the input file and the promise that the same inputs reproduce the result.

## Consume the result

Create `src/main.ny`.

```nylon
fn main(): i32 {
    let number = station_data.number()
    std.io.print(f"Station {number}\n")
    0
}
```

Run `nylon run .`. Expect `Station 17`. Change 17 to 23 in `station.txt` and repeat the command. Expect `Station 23`.

If the result stays stale, run `nylon build . --explain` and compare the declared input path with the file you edited. Change the input or script, never the generated copy. If a script also reads an environment variable, declare it with `nylon:rerun-if-env-changed=NAME`. Remove the reproducibility promise if the output depends on untracked state.

[Build script reference](../reference/build.md) · [Repository example](../../tests/packages/build-script/app) · [Guides](README.md)
