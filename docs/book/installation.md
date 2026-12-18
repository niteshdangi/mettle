# Installation

The instructions below build the compiler from a source checkout on Linux x86-64. On Windows, use an x86-64 Ubuntu installation under WSL2. Keep the checkout in the Linux filesystem to avoid slow builds across the Windows mount.

## Do you need to build?

If someone has already set up the compiler on your machine, try `nylon --version`. If the command prints a version, continue to [Your first program](first-program.md). Compiling that program will also check that the compiler can find its runtime and linker.

To build your own copy, start with Git and a shell. If you already have a checkout, use it. Otherwise, with access to the repository, run

```sh
git clone https://github.com/niteshdangi/mettle.git nylon
cd nylon
```

The last argument names the local directory. The compiler command is `nylon` regardless of the directory name.

## Build from source

Open a terminal at the repository root, where `CMakeLists.txt` and `tools/` live. On Ubuntu, install the build prerequisites.

```sh
sudo apt update
sudo apt install build-essential python3 curl zlib1g-dev libzstd-dev libxml2-dev
```

Use Python 3.9 or later. The first command below downloads the pinned tools into `.tools/` and checks their hashes. The second builds the C++ seed compiler and runs the repository checks.

```sh
python3 tools/bootstrap.py
python3 tools/build.py --configuration Release
```

This is a development build. If the build stops, check the first failed command before changing your shell configuration. In particular, the pinned linker requires `libxml2.so.2`. On distributions that package it separately, install the matching runtime.

## Make the command available

From the same directory, add the release directory to the front of the current shell’s search path.

```sh
export PATH="$PWD/build/linux-x86_64/Release:$PATH"
command -v nylon
nylon --version
```

The path printed by `command -v` should end in `Release/nylon`. If another copy appears, check that you ran `export` from the checkout root. This setting lasts until you close the shell.

Leave the compiler alongside its runtime and keep the checkout in place. You can now change to an empty directory for the first program.

[Build instructions and incremental builds](../contributing/build.md#building-the-compiler)

---

[Contents](README.md) · [Your first program →](first-program.md)
