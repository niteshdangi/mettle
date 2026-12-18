# Measure a function with a benchmark

Measure how long a calculation takes inside a running program. Shell timing of `nylon run` also includes compiler and process startup work.

## Define a workload and check its answer

Save as `checksum.ny`.

```nylon
fn checksum(limit: u32): u32 {
    var total = 0u32
    var n = 0u32
    while n < limit {
        total += n % 251u32
        n += 1u32
    }
    total
}

@test
fn one_cycle(): Unit {
    assert(checksum(251u32) == 31375u32, "sum of 0 through 250")
    assert(checksum(252u32) == 31375u32, "next cycle starts at zero")
}

@bench
fn ten_thousand(): u32 {
    checksum(core.hint.black_box(10000u32))
}
```

The input passes through `black_box` to discourage constant folding of the whole calculation. Returning the checksum makes the result available to the harness. Printing it on each iteration would measure formatting and terminal traffic as well.

## Collect a baseline

```sh
nylon test checksum.ny
nylon bench checksum.ny ten_thousand --profile release
```

The harness chooses an iteration count, samples repeated calls and reports time per iteration. One iteration here processes ten thousand integers. Divide the median nanoseconds per iteration by ten thousand to estimate nanoseconds per input for this workload.

## Compare a change

Replace the body of `checksum` with these lines.

```nylon
    let cycles = limit / 251u32
    let rest = limit % 251u32
    let tail = if rest == 0u32 { 0u32 } else { rest * (rest - 1u32) / 2u32 }
    cycles * 31375u32 + tail
```

Each complete cycle contributes 31,375. A partial cycle contains the integers from zero through `rest - 1`. The zero branch avoids unsigned subtraction below zero. Both versions assume the sum fits in `u32`. The benchmark input satisfies that assumption.

Add `assert(checksum(10000u32) == 1245780u32, "benchmark input")` inside `one_cycle` and run the same commands. Keep the compiler version, machine, input and profile fixed. Repeat both measurements if the difference is close to the variation between runs.

[Benchmark semantics](../reference/testing.md#benchmarks) · [Guides](README.md)
